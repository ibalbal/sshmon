package connsvc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

// sshGenPipe is a synchronous single-reader pipe that preserves the producing
// shell generation for every write across ordered leg handoffs.
type sshGenPipe struct {
	writeMu sync.Mutex
	reqCh   chan sshGenWrite
	doneCh  chan struct{}
	once    sync.Once
}

type sshGenWrite struct {
	gen  uint64
	data []byte
	ack  chan int
}

func newSSHGenPipe() *sshGenPipe {
	return &sshGenPipe{
		reqCh:  make(chan sshGenWrite),
		doneCh: make(chan struct{}),
	}
}

func (p *sshGenPipe) close() {
	p.once.Do(func() { close(p.doneCh) })
}

func (p *sshGenPipe) readGeneration(dst []byte) (int, uint64, error) {
	select {
	case <-p.doneCh:
		return 0, 0, io.EOF
	default:
	}
	if len(dst) == 0 {
		return 0, 0, nil
	}
	select {
	case <-p.doneCh:
		return 0, 0, io.EOF
	case req := <-p.reqCh:
		n := copy(dst, req.data)
		req.ack <- n
		return n, req.gen, nil
	}
}

func (p *sshGenPipe) writeGeneration(gen uint64, src []byte) (int, error) {
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	written := 0
	for len(src) > 0 {
		select {
		case <-p.doneCh:
			return written, io.ErrClosedPipe
		default:
		}
		req := sshGenWrite{gen: gen, data: src, ack: make(chan int, 1)}
		select {
		case <-p.doneCh:
			return written, io.ErrClosedPipe
		case p.reqCh <- req:
			n := <-req.ack
			written += n
			src = src[n:]
		}
	}
	return written, nil
}

type sshGenWriter struct {
	pipe *sshGenPipe
	gen  uint64
}

func (w sshGenWriter) Write(p []byte) (int, error) {
	return w.pipe.writeGeneration(w.gen, p)
}

// sshCorePTY owns the SSH channel, independently of every upgraded HTTP stream.
// Its pipe only merges stdout/stderr while tagging producing generations. The host alone stores bytes and offsets.
type sshCorePTY struct {
	service *Service
	id      string
	plan    conn.RoutePlan
	term    string
	ctx     context.Context
	cancel  context.CancelCauseFunc
	pipe    *sshGenPipe
	done    chan struct{}
	started chan struct{}
	// legMu is a leaf lock protecting desired, lastApplied, and the active leg.
	// Never perform network/SSH I/O or acquire Session locks while holding legMu.
	legMu       sync.Mutex
	desired     uint32
	lastApplied uint32
	leg         *sshPTYLeg
	session     *ptyhost.Session
	code        int
	failure     error

	// Service.mu serializes binding with replay of the current route and state.
	attached map[*session]bool
	changed  chan struct{}
	current  proto.RouteInfo
	state    conn.StateEvent
	// The hosted PTY owns the original business across stream attachments.
	business *sshBusiness
}

var (
	_ ptyhost.Handle              = (*sshCorePTY)(nil)
	_ ptyhost.AppliedSizeReporter = (*sshCorePTY)(nil)
	_ ptyhost.GenerationReader    = (*sshCorePTY)(nil)
	_ ptyhost.GenerationWriter    = (*sshCorePTY)(nil)
)

func (h *sshCorePTY) storeDesiredSize(cols, rows uint16) {
	if cols < 2 || rows < 1 {
		return
	}
	h.legMu.Lock()
	h.desired = ptySize(int(cols), int(rows))
	h.legMu.Unlock()
}

func (h *sshCorePTY) desiredSize() uint32 {
	h.legMu.Lock()
	defer h.legMu.Unlock()
	return h.desired
}

func (h *sshCorePTY) currentLeg() *sshPTYLeg {
	h.legMu.Lock()
	defer h.legMu.Unlock()
	return h.leg
}

func (h *sshCorePTY) installLeg(leg *sshPTYLeg) {
	h.legMu.Lock()
	h.leg = leg
	if leg != nil && leg.applied != 0 {
		h.lastApplied = leg.applied
	}
	h.legMu.Unlock()
}

func (h *sshCorePTY) clearLeg(expect *sshPTYLeg) *sshPTYLeg {
	h.legMu.Lock()
	defer h.legMu.Unlock()
	if expect != nil && h.leg != expect {
		return nil
	}
	prev := h.leg
	h.leg = nil
	return prev
}

func (h *sshCorePTY) matches(entry *session) bool {
	return entry.plan.Candidates[0].Engine == proto.EngineSSHCore && sameHostedTarget(entry.target, h.plan.Target)
}

func (h *sshCorePTY) client() *sshcore.PooledClient {
	if leg := h.currentLeg(); leg != nil {
		return leg.pc
	}
	return nil
}

func (h *sshCorePTY) ReadGeneration(p []byte) (int, uint64, error) {
	n, gen, err := h.pipe.readGeneration(p)
	if n > 0 {
		h.service.ptyLifecycle.RecordOutput(h.id)
	}
	return n, gen, err
}

func (h *sshCorePTY) Read(p []byte) (int, error) {
	n, _, err := h.ReadGeneration(p)
	return n, err
}

func (h *sshCorePTY) Write(p []byte) (int, error) {
	if leg := h.currentLeg(); leg != nil {
		return leg.input.Write(p)
	}
	// Q40: never carry input across an SSH shell boundary.
	return 0, io.ErrClosedPipe
}

func (h *sshCorePTY) WriteGeneration(p []byte, gen uint64) (int, error) {
	leg := h.currentLeg()
	if leg == nil || leg.gen != gen {
		return 0, io.ErrClosedPipe
	}
	return leg.input.Write(p)
}
func (h *sshCorePTY) Resize(cols, rows uint16) error {
	return h.applySize(cols, rows, false)
}
func (h *sshCorePTY) RefreshSize(cols, rows uint16) error {
	return h.applySize(cols, rows, true)
}

// applySize stores the intent, then sends window-change when a leg is live.
// A matching applied size on the current leg skips window-change unless refresh
// is set. No live leg returns ErrPTYSizeDeferred after storing the intent so
// the session never publishes an unapplied size.
func (h *sshCorePTY) applySize(cols, rows uint16, refresh bool) error {
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	desired := ptySize(int(cols), int(rows))
	h.legMu.Lock()
	h.desired = desired
	leg := h.leg
	alreadyApplied := leg != nil && leg.applied == desired
	h.legMu.Unlock()
	if leg == nil {
		return ptyhost.ErrPTYSizeDeferred
	}
	if !refresh && alreadyApplied {
		return nil
	}
	if err := leg.session.WindowChange(int(rows), int(cols)); err != nil {
		return err
	}
	h.legMu.Lock()
	if h.leg == leg {
		leg.applied = desired
		h.lastApplied = desired
	}
	h.legMu.Unlock()
	return nil
}

func (h *sshCorePTY) AppliedPTYSize() (uint16, uint16) {
	h.legMu.Lock()
	defer h.legMu.Unlock()
	size := h.lastApplied
	if h.leg != nil && h.leg.applied != 0 {
		size = h.leg.applied
	} else if size == 0 {
		size = h.desired
	}
	return uint16(size >> 16), uint16(size)
}
func (h *sshCorePTY) Wait() int  { <-h.done; return h.code }
func (h *sshCorePTY) Terminate() { h.cancel(nil); h.pipe.close() }
func (h *sshCorePTY) Close() error {
	h.cancel(nil)
	h.business.Close()
	h.pipe.close()
	return nil
}
func (h *sshCorePTY) exitError(int) error { <-h.done; return h.failure }

func (h *sshCorePTY) bind(entry *session) { h.bindAttachment(entry, false) }

func (h *sshCorePTY) bindAttachment(entry *session, owner bool) {
	s := h.service
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] != entry {
		return
	}
	entry.hosted = h
	h.attached[entry] = owner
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
	defer h.business.Close()
	defer h.pipe.close()
	defer h.cancel(nil)
	stop := context.AfterFunc(h.ctx, func() { h.pipe.close() })
	defer stop()
	select {
	case <-h.ctx.Done():
		if leg := h.clearLeg(nil); leg != nil {
			leg.close()
		}
		return
	case h.session = <-ready:
	}
	life := h.service.ptyLifecycle
	unsubscribe := life.ObserveSessionEvents(h.onRoute, h.onState, func(string) {})
	defer unsubscribe()
	defer life.UnregisterSession(h.id)
	// Owner invalidation cancels even a detached PTY waiting for a provider.
	// Preserve its policy error when RunReconnect observes that cancellation.
	defer func() {
		if errors.Is(context.Cause(h.ctx), sshcore.ErrScopeInvalidated) {
			api := streamAPIError(nil, sshcore.ErrScopeInvalidated)
			h.code, h.failure = 1, api
			life.FailSession(h.id, api)
		}
	}()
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
		leg := h.currentLeg()
		code, err := h.runLeg(leg)
		h.clearLeg(leg)
		if shouldInvalidateSSHPoolOnSessionError(leg.pc, err) {
			leg.pc.Invalidate()
		}
		leg.close()
		if err == nil || h.ctx.Err() != nil {
			h.code, h.failure = code, err
			return
		}
		if err = life.RunReconnect(h.ctx, h.id, conn.ToAPIError(err, ""), nil); err != nil {
			if pending := h.clearLeg(nil); pending != nil {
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
	dst := sshGenWriter{pipe: h.pipe, gen: leg.gen}
	for _, src := range []io.Reader{leg.stdout, leg.stderr} {
		pumps.Add(1)
		go func() {
			defer pumps.Done()
			if _, err := io.Copy(dst, src); err != nil {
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
