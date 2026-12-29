package connsvc

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

// Do not call sshCorePTY.Close from owner teardown: it releases that owner.
type stopHostedPTY struct{ h *sshCorePTY }

func (s stopHostedPTY) Close() error {
	s.h.cancel(sshcore.ErrScopeInvalidated)
	s.h.pipe.close()
	return nil
}

func (h *sshCorePTY) InitialRoute() proto.RouteInfo { return h.current }

func (st *activeStream) startHostedSSHCore(host *ptyhost.Host, caller ptyhost.Caller, opts ptyhost.CreateOptions) (*ptyhost.Session, error) {
	s := st.service
	ctx, cancel := context.WithCancelCause(s.ctx)
	h := &sshCorePTY{service: s, plan: st.ticket.session.plan, term: opts.Spec.Term,
		id: st.ticket.session.id, ctx: ctx, cancel: cancel, pipe: newSSHGenPipe(),
		attached: make(map[*session]bool), changed: make(chan struct{}), done: make(chan struct{}), started: make(chan struct{})}
	ready := make(chan *ptyhost.Session, 1)
	opts.AttachmentMetadata = h
	opts.Starter = func(cols, rows uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		h.storeDesiredSize(cols, rows)
		entry := st.ticket.session
		s.mu.Lock()
		if s.sessions[entry.id] != entry || entry.business == nil {
			s.mu.Unlock()
			return nil, sshcore.ErrScopeInvalidated
		}
		h.business, entry.business = entry.business, nil
		s.mu.Unlock()
		leg, route, err := h.initialLeg(st)
		if err != nil {
			return nil, err
		}
		// Commit the hosted handle before making it visible to ptyhost.
		if err := leg.pc.Register(stopHostedPTY{h}); err != nil {
			leg.close()
			return nil, err
		}
		leg.gen = 1
		h.current = route
		h.installLeg(leg)
		go h.run(ready)
		return h, nil
	}
	pty, err := createHostedPTY(host, caller, opts)
	if err != nil {
		// A failed initial shell has no hosted handle to release its owner.
		cancel(nil)
		h.business.Close()
		return nil, err
	}
	ready <- pty
	select {
	case <-h.done:
	case <-h.started:
	}
	return pty, nil
}

// The HTTP client can resize or cancel while the first SSH handshake is
// negotiating. Hand off at a frame boundary, preserving even a partial header.
func (h *sshCorePTY) initialLeg(st *activeStream) (*sshPTYLeg, proto.RouteInfo, error) {
	ctx, cancel := context.WithCancelCause(st.ctx)
	defer cancel(nil)
	var partial bytes.Buffer
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			partial.Reset()
			kind, payload, err := frame.Read(io.TeeReader(st.wire, &partial))
			if err != nil {
				if !errors.Is(err, os.ErrDeadlineExceeded) {
					cancel(err)
				}
				return
			}
			switch kind {
			case proto.PTYFrameResize:
				var size proto.PTYResizePayload
				if json.Unmarshal(payload, &size) == nil && size.Cols >= 2 && size.Rows >= 1 {
					h.storeDesiredSize(size.Cols, size.Rows)
				}
			case proto.PTYFrameClose, proto.PTYFrameDetach:
				cancel(context.Canceled)
				return
			}
		}
	}()
	leg, route, err := h.open(ctx, st.ticket.session, h.business)
	deadlineErr := st.wire.SetReadDeadline(time.Now())
	if deadlineErr != nil {
		st.interruptPTYIO()
	}
	<-done
	resetErr := st.wire.SetReadDeadline(time.Time{})
	if err != nil {
		return nil, route, err
	}
	if err := errors.Join(deadlineErr, resetErr, context.Cause(ctx)); err != nil {
		leg.close()
		return nil, route, err
	}
	if partial.Len() > 0 {
		wire := st.wire.(*ptyAppWire)
		wire.partial = &partial
	}
	return leg, route, nil
}

func (h *sshCorePTY) open(ctx context.Context, entry *session, b *sshBusiness) (*sshPTYLeg, proto.RouteInfo, error) {
	pc, route, err := h.service.acquireSSHFor(ctx, entry, b, entry.interactive)
	if err != nil {
		return nil, route, err
	}
	size := h.desiredSize()
	leg, err := openSSHPTYLeg(ctx, pc, conn.PTYTicketOptions{Cols: int(size >> 16), Rows: int(uint16(size)), Term: h.term})
	if err != nil {
		return nil, route, streamAPIError(entry, err)
	}
	return leg, route, nil
}

func (h *sshCorePTY) promptOwner() (*session, <-chan struct{}) {
	h.service.mu.Lock()
	defer h.service.mu.Unlock()
	var owner *session
	for entry, eligible := range h.attached {
		if eligible && h.service.sessions[entry.id] == entry {
			owner = entry
			if entry.interactive {
				break
			}
		}
	}
	return owner, h.changed
}

// Reuse the original owner and identity, never a previous request's authority
// to prompt. An unattached PTY has no provider participant.
func (h *sshCorePTY) recoveryBusiness(entry *session) *sshBusiness {
	b := h.business
	recovery := &sshBusiness{
		owner: b.owner, pool: b.pool, req: b.req, identity: b.identity, original: b.original,
		egressHostKey: b.egressHostKey, egressIsMesh: b.egressIsMesh, egressOverride: b.egressOverride,
	}
	key := entry.provider
	if key.Instance != "" && h.service.reuseDomain(key.Instance) == b.identity.ReuseDomain && key.Epoch == b.provider.Epoch && key.Account == b.provider.Account && key.Generation == b.provider.Generation {
		recovery.provider, recovery.requestID = key, entry.requestID
		recovery.recoveryState = func(state conn.SessionState, api *conn.APIError) {
			h.service.ptyLifecycle.PublishState(conn.StateEvent{SessionID: h.id, State: state, Error: api})
		}
	}
	return recovery
}

// An unattended attempt has no provider. Leave the lifecycle
// callback pending until a new stream can own the broker prompt. This consumes
// neither retry attempts nor the broker's answer timeout while detached.
func (h *sshCorePTY) reconnect(ctx context.Context) (proto.RouteInfo, error) {
	life := h.service.ptyLifecycle
	var waiting *conn.APIError
	for {
		// A client can return during sleep, long after Lifecycle's initial
		// backoff completed. Do not start another handshake until wake.
		if sleeping, _, env := life.EnvState(); sleeping {
			select {
			case <-ctx.Done():
				return proto.RouteInfo{}, ctx.Err()
			case <-env:
				continue
			}
		}
		owner, changed := h.promptOwner()
		if waiting != nil && owner == nil {
			select {
			case <-ctx.Done():
				return proto.RouteInfo{}, ctx.Err()
			case <-changed:
				continue
			}
		}
		if waiting != nil {
			life.PublishState(conn.StateEvent{SessionID: h.id, State: conn.SessionStateConnecting})
		}
		entry := &session{plan: h.plan, target: h.plan.Target}
		if owner != nil {
			entry = owner
		}
		// Cancel a pending handshake with its prompt owner. CancelSession
		// alone cannot catch a prompt created *after* the stream detached.
		attempt, cancel := context.WithCancel(ctx)
		var stop func() bool
		if owner != nil {
			stop = context.AfterFunc(owner.ctx, cancel)
		}
		leg, route, err := h.open(attempt, entry, h.recoveryBusiness(entry))
		if stop != nil {
			stop()
		}
		cancel()
		if err != nil {
			api := streamAPIError(entry, err)
			if owner != nil && owner.ctx.Err() == nil {
				return route, api
			}
			switch api.Code {
			case conn.ErrCodeAuthRequired, conn.ErrCodeHostKeyUnknown, conn.ErrCodeHostKeyChanged:
			case conn.ErrCodeCancelled:
				if owner == nil || ctx.Err() != nil {
					return route, api
				}
				if waiting == nil {
					// The owner left before the first challenge was classified.
					// Re-evaluate with the remaining clients.
					continue
				}
				api = *waiting
			default:
				return route, api
			}
			waiting = &api
			life.PublishState(conn.StateEvent{SessionID: h.id, State: conn.SessionStateReconnecting, Error: waiting})
			continue
		}
		// Serialize latest size sync, shell replacement, leg activation, and
		// outputSize publication under sizeMu before runLeg pumps any bytes from
		// this new shell. If WindowChange fails, ReplaceShell never fires.
		err = h.session.CommitReplacedShell(func() (uint16, uint16, error) {
			if err := ctx.Err(); err != nil {
				return 0, 0, err
			}
			desired := h.desiredSize()
			applied := leg.applied
			if desired != 0 && desired != applied {
				stopWC := context.AfterFunc(ctx, func() { _ = leg.session.Close() })
				wcErr := leg.session.WindowChange(int(uint16(desired)), int(desired>>16))
				stopWC()
				if wcErr != nil {
					return 0, 0, streamAPIError(entry, wcErr)
				}
				applied = desired
			}
			nextGen, repErr := h.session.ReplaceShell(route)
			if repErr != nil {
				return 0, 0, repErr
			}
			leg.gen = nextGen
			leg.applied = applied
			h.installLeg(leg)
			return uint16(applied >> 16), uint16(applied), nil
		})
		if err != nil {
			leg.close()
			return route, err
		}
		return route, nil
	}
}
