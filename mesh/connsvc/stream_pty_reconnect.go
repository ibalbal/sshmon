package connsvc

import (
	"context"
	"errors"
	"io"
	"sync"
	"sync/atomic"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

// sshCorePTY owns the SSH channel, independently of every upgraded HTTP stream.
// Its pipe only merges stdout/stderr. The host alone stores bytes and offsets.
type sshCorePTY struct {
	service *Service
	id      string
	plan    conn.RoutePlan
	term    string
	ctx     context.Context
	cancel  context.CancelFunc
	output  *io.PipeReader
	send    *io.PipeWriter
	done    chan struct{}
	started chan struct{}
	size    atomic.Uint32
	leg     atomic.Pointer[sshPTYLeg]
	session *ptyhost.Session
	code    int
	failure error

	// Service.mu serializes binding with replay of the current route and state.
	attached map[*session]bool
	changed  chan struct{}
	current  proto.RouteInfo
	state    conn.StateEvent
}

var _ ptyhost.Handle = (*sshCorePTY)(nil)

func (h *sshCorePTY) matches(entry *session) bool {
	return entry.plan.Candidates[0].Engine == proto.EngineSSHCore && sameHostedTarget(entry.target, h.plan.Target)
}

func (h *sshCorePTY) client() *sshcore.PooledClient {
	if leg := h.leg.Load(); leg != nil {
		return leg.pc
	}
	return nil
}

func (h *sshCorePTY) Read(p []byte) (int, error) {
	n, err := h.output.Read(p)
	if n > 0 {
		h.service.ptyLifecycle.RecordOutput(h.id)
	}
	return n, err
}
func (h *sshCorePTY) Write(p []byte) (int, error) {
	if leg := h.leg.Load(); leg != nil {
		return leg.input.Write(p)
	}
	// Q40: never carry input across an SSH shell boundary.
	return 0, io.ErrClosedPipe
}
func (h *sshCorePTY) Resize(cols, rows uint16) error {
	if cols == 0 || rows == 0 {
		return nil
	}
	if h.size.Swap(ptySize(int(cols), int(rows))) == ptySize(int(cols), int(rows)) {
		return nil
	}
	return h.RefreshSize(cols, rows)
}
func (h *sshCorePTY) RefreshSize(cols, rows uint16) error {
	if cols > 0 && rows > 0 {
		h.size.Store(ptySize(int(cols), int(rows)))
	}
	if leg := h.leg.Load(); leg != nil {
		size := h.size.Load()
		return leg.session.WindowChange(int(uint16(size)), int(size>>16))
	}
	return nil
}
func (h *sshCorePTY) Wait() int           { <-h.done; return h.code }
func (h *sshCorePTY) Terminate()          { h.cancel(); h.output.Close() }
func (h *sshCorePTY) Close() error        { h.cancel(); return h.output.Close() }
func (h *sshCorePTY) exitError(int) error { <-h.done; return h.failure }

func (h *sshCorePTY) bind(entry *session) {
	s := h.service
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] != entry {
		return
	}
	entry.hosted = h
	h.attached[entry] = true
	close(h.changed)
	h.changed = make(chan struct{})
	s.lifecycle.PublishRoute(entry.id, h.current)
	state := h.state
	state.SessionID = entry.id
	s.lifecycle.PublishState(state)
}
func (h *sshCorePTY) unbind(entry *session) {
	h.service.mu.Lock()
	defer h.service.mu.Unlock()
	delete(h.attached, entry)
	close(h.changed)
	h.changed = make(chan struct{})
}
func (h *sshCorePTY) route(context.Context, <-chan struct{}) (proto.RouteInfo, bool, error) {
	return h.currentRoute(), false, nil // bind already replayed the current state.
}
func (h *sshCorePTY) currentRoute() proto.RouteInfo {
	h.service.mu.Lock()
	defer h.service.mu.Unlock()
	return h.current
}
func (h *sshCorePTY) onRoute(ev conn.RouteEvent) {
	if ev.SessionID != h.id {
		return
	}
	s := h.service
	s.mu.Lock()
	defer s.mu.Unlock()
	h.current = ev.Route
	for entry := range h.attached {
		if s.sessions[entry.id] == entry {
			s.lifecycle.PublishRoute(entry.id, ev.Route)
		}
	}
}
func (h *sshCorePTY) onState(ev conn.StateEvent) {
	if ev.SessionID != h.id {
		return
	}
	s := h.service
	s.mu.Lock()
	defer s.mu.Unlock()
	h.state = ev
	for entry := range h.attached {
		if s.sessions[entry.id] == entry {
			ev.SessionID = entry.id
			s.lifecycle.PublishState(ev)
		}
	}
}

// One lifecycle registration and one probe loop per shell, even with no clients.
func (h *sshCorePTY) run(ready <-chan *ptyhost.Session) {
	defer close(h.done)
	defer h.send.Close()
	defer h.cancel()
	stop := context.AfterFunc(h.ctx, func() { h.output.Close() })
	defer stop()
	select {
	case <-h.ctx.Done():
		h.leg.Swap(nil).close()
		return
	case h.session = <-ready:
	}
	life := h.service.ptyLifecycle
	unsubscribe := life.ObserveSessionEvents(h.onRoute, h.onState, func(string) {})
	defer unsubscribe()
	defer life.UnregisterSession(h.id)
	life.RegisterSession(h.id, conn.SessionHooks{
		Reconnect: h.reconnect, OnNeedReconnect: invalidateProbedSSH,
		Probe: func(ctx context.Context) (int, error) {
			pc := h.client()
			if pc == nil {
				return -1, nil
			}
			rtt, err := pc.ProbeRTT(ctx, conn.DefaultProbeTimeout)
			if err != nil {
				return -1, sshProbeError{error: err, pc: pc}
			}
			return rtt, nil
		},
	})
	route := h.currentRoute()
	life.MarkConnected(h.id, route)
	close(h.started)
	go life.RunRTTRefresh(h.ctx, h.id)
	for {
		leg := h.leg.Load()
		code, err := h.runLeg(leg)
		h.leg.Store(nil)
		if shouldInvalidateSSHPoolOnSessionError(leg.pc, err) {
			leg.pc.Invalidate()
		}
		leg.close()
		if err == nil || h.ctx.Err() != nil {
			h.code = code
			return
		}
		if err = life.RunReconnect(h.ctx, h.id, conn.ToAPIError(err, "", targetSecrets(h.plan.Target)...), nil); err != nil {
			if pending := h.leg.Swap(nil); pending != nil {
				pending.close()
			}
			h.code, h.failure = 1, err
			return
		}
	}
}

func (h *sshCorePTY) runLeg(leg *sshPTYLeg) (int, error) {
	stop := context.AfterFunc(h.ctx, func() { leg.session.Close() })
	defer stop()
	route := h.currentRoute()
	stopRoute := watchSSHPath(h.ctx, h.service, &session{plan: h.plan}, leg.pc, route, func(next proto.RouteInfo) error {
		h.service.ptyLifecycle.PublishRoute(h.id, next)
		return h.session.SetRoute(next)
	})
	defer stopRoute()
	var pumps sync.WaitGroup
	var copyErr error
	var once sync.Once
	for _, src := range []io.Reader{leg.stdout, leg.stderr} {
		pumps.Add(1)
		go func() {
			defer pumps.Done()
			if _, err := io.Copy(h.send, src); err != nil {
				once.Do(func() { copyErr = err; leg.session.Close() })
			}
		}()
	}
	pumps.Wait()
	err := leg.session.Wait()
	var exited *ssh.ExitError
	switch {
	case errors.As(err, &exited):
		return exited.ExitStatus(), nil
	case err != nil:
		return 1, err
	default:
		return 0, copyErr
	}
}
