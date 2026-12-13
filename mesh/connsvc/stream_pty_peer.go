package connsvc

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

const (
	peerPTYResumeWindow = 2 * time.Minute
	peerPTYResumeDelay  = 500 * time.Millisecond
)

// peerPTYLeg holds one PEER_PTY attachment. writes tracks frames selected for
// this leg before a handoff so they can drain before opening the replacement.
type peerPTYLeg struct {
	stream         io.ReadWriteCloser
	response       proto.StreamOpenResponse
	writer         *frame.Writer
	writes         sync.WaitGroup
	closeRequested atomic.Bool
}

type peerPTYBridge struct {
	st     *activeStream
	ctx    context.Context
	cancel context.CancelCauseFunc
	writer *frame.Writer
	peerID string
	req    proto.StreamOpenRequest
	cursor frame.OutputCursor // owned by the goroutine running runPeerPTY

	size     atomic.Uint32
	terminal atomic.Bool
	mu       sync.Mutex
	leg      *peerPTYLeg
	changed  chan struct{}
}

func (s *Service) streamPeerPTY(st *activeStream) (*int, error) {
	t := st.ticket
	peerID := t.session.target.PeerNodeID
	opts := ptyOptions(t.request.PTY)
	cols, rows := uint16(opts.Cols), uint16(opts.Rows)
	sessionID, resume := t.session.id, opts.Resume != nil
	var offset uint64
	if resume {
		sessionID, offset = ptyhost.SanitizeSessionID(opts.Resume.PTYSessionID), opts.Resume.ResumeOffset
		if sessionID == "" {
			return nil, invalidRequest("invalid peer PTY session ID")
		}
	}
	ctx, cancel := context.WithCancelCause(st.ctx)
	b := &peerPTYBridge{
		st: st, ctx: ctx, cancel: cancel, writer: frame.NewWriter(st.wire), peerID: peerID,
		req: proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, Cols: cols, Rows: rows, Term: opts.Term,
			Name: opts.Name, Labels: opts.Labels, SessionID: sessionID, ClientInstanceID: t.session.id,
			Env: map[string]string{"COLORTERM": "truecolor"},
		},
		cursor: frame.NewOutputCursor(offset), changed: make(chan struct{}, 1),
	}
	b.size.Store(ptySize(opts.Cols, opts.Rows))
	return s.runPeerPTY(b, resume, peerPTYResumeWindow)
}

func (s *Service) runPeerPTY(b *peerPTYBridge, resume bool, resumeWindow time.Duration) (*int, error) {
	inputDone := make(chan struct{})
	stopIO := context.AfterFunc(b.ctx, b.st.interruptPTYIO)
	defer stopIO()
	go b.readInput(inputDone)
	defer func() {
		b.cancel(nil)
		b.st.interruptPTYIO()
		<-inputDone
	}()

	peer, resp, err := s.openPTYPeer(b.ctx, b.peerID, b.openRequest(resume))
	if err != nil {
		if b.ctx.Err() != nil {
			return nil, peerPTYContextError(b.ctx)
		}
		return nil, err
	}
	route := s.peerRoute(b.peerID, peer, resp)
	b.cursor = frame.NewOutputCursor(max(b.cursor.Offset(), resp.BaseOffset))
	if err := writePTYStart(b.writer, b.req.SessionID, resp.Resumed, b.cursor.Offset(), resp.ShellGeneration, route); err != nil {
		if !resp.Resumed || b.st.adminClosed() {
			writePeerPTYClose(frame.NewWriter(peer), peer)
		}
		_ = peer.Close()
		return nil, err
	}
	b.st.connected(nil, route, conn.SessionHooks{Probe: func(context.Context) (int, error) {
		b.mu.Lock()
		leg := b.leg
		b.mu.Unlock()
		if leg == nil {
			return -1, nil
		}
		return s.peerRoute(b.peerID, leg.stream, leg.response).RTTms, nil
	}})

	for {
		code, err := s.runPeerPTYLeg(b, peer, resp)
		switch {
		case code != nil:
			_ = b.st.writePTYExit(b.writer, *code)
			return code, nil
		case b.ctx.Err() != nil:
			return nil, peerPTYContextError(b.ctx)
		case !conn.ShouldRetry(err):
			return nil, err
		case b.terminal.Load():
			return nil, nil
		}

		peer, resp, err = s.resumePeerPTY(b, resumeWindow)
		if err != nil {
			if b.ctx.Err() != nil {
				return nil, peerPTYContextError(b.ctx)
			}
			return nil, err
		}
		if resp.BaseOffset > b.cursor.Offset() {
			reset := struct {
				proto.PTYControlPayload
				RecoveryBytes int `json:"recoveryBytes"`
			}{PTYControlPayload: proto.PTYControlPayload{Type: proto.PTYControlOverflowReset, BaseOffset: resp.BaseOffset, CurrentOffset: resp.CurrentOffset}}
			if err := b.writer.WriteControlJSON(reset); err != nil {
				peer.Close()
				return nil, err
			}
			b.cursor = frame.NewOutputCursor(resp.BaseOffset)
		}
		route = s.peerRoute(b.peerID, peer, resp)
		if err := writePTYRoute(b.writer, route); err != nil {
			_ = peer.Close()
			return nil, err
		}
		b.st.updateRoute(route)
	}
}

func (s *Service) runPeerPTYLeg(b *peerPTYBridge, peer io.ReadWriteCloser, response proto.StreamOpenResponse) (*int, error) {
	leg := &peerPTYLeg{stream: peer, response: response, writer: frame.NewWriter(peer)}
	b.setLeg(leg)
	var upgrade <-chan struct{}
	if s.hooks.WatchPeerStreamUpgrade != nil {
		var unsubscribe func()
		upgrade, unsubscribe = s.hooks.WatchPeerStreamUpgrade(b.peerID, peer)
		if unsubscribe != nil {
			defer unsubscribe()
		}
	}
	stopWatch := watchPeerPTYUpgrade(peer, upgrade)
	cancelDone := make(chan struct{})
	stopCancel := context.AfterFunc(b.ctx, func() {
		defer close(cancelDone)
		if b.st.adminClosed() {
			writePeerPTYClose(leg.writer, peer)
		}
		interruptPeerPTYRead(peer)
	})
	code, err := relayPeerPTYOutput(b.writer, peer, func(kind byte, payload []byte) {
		b.cursor.Observe(kind, payload)
		switch kind {
		case proto.PTYFrameData:
			b.st.output()
		case proto.PTYFrameControl:
			var control proto.PTYControlPayload
			if json.Unmarshal(payload, &control) == nil && control.Type == proto.PTYControlDenied {
				leg.closeRequested.Store(false)
			}
		}
	}, b.cancel)
	stopWatch()
	if !stopCancel() {
		<-cancelDone
	} else if b.st.adminClosed() {
		writePeerPTYClose(leg.writer, peer)
	}

	b.setLeg(nil)
	setPTYWriteDeadline(peer, time.Now().Add(peerPTYMigrationDrain))
	// An input write can report a terminal failure before it releases the leg.
	leg.writes.Wait()
	_ = peer.Close()
	if errors.Is(err, frame.ErrPayloadTooLarge) {
		return nil, invalidRequest(err.Error())
	}
	if leg.closeRequested.Load() {
		b.terminal.Store(true)
	}
	return code, err
}

func (b *peerPTYBridge) openRequest(resume bool) proto.StreamOpenRequest {
	req := b.req
	size := b.size.Load()
	req.Cols, req.Rows = uint16(size>>16), uint16(size)
	req.AttachMode = proto.PTYAttachCreate
	if resume {
		req.AttachMode = proto.PTYAttachAttach
		req.Labels, req.Name = nil, ""
	}
	req.ResumeOffset = b.cursor.Offset()
	return req
}

func (s *Service) openPTYPeer(ctx context.Context, peerID string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	peer, resp, err := s.openPeerControl(ctx, peerID, req)
	if resp.ErrorCode == proto.StreamOpenMaxSessions {
		return nil, resp, conn.APIError{Code: conn.ErrCodeMaxSessions, Message: "peer PTY session limit reached"}
	}
	if err != nil {
		return nil, resp, err
	}
	if resp.ShellGeneration == 0 {
		peer.Close()
		return nil, resp, invalidRequest("missing peer PTY shellGeneration")
	}
	if resp.Resumed != (req.AttachMode != proto.PTYAttachCreate) {
		_ = peer.Close()
		return nil, resp, conn.APIError{Code: conn.ErrCodeInternal, Stage: conn.StageChannel, Message: "unexpected peer PTY attachment response"}
	}
	if req.ResumeOffset > resp.CurrentOffset {
		if !resp.Resumed {
			writePeerPTYClose(frame.NewWriter(peer), peer)
		}
		_ = peer.Close()
		return nil, resp, conn.APIError{Code: conn.ErrCodeSessionNotFound, Stage: conn.StageChannel, Message: "peer PTY output is no longer available at the requested offset"}
	}
	return peer, resp, nil
}

func (s *Service) resumePeerPTY(b *peerPTYBridge, window time.Duration) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	ctx, cancel := context.WithTimeout(b.ctx, window)
	defer cancel()

	type result struct {
		peer     io.ReadWriteCloser
		response proto.StreamOpenResponse
		err      error
	}
	resultCh := make(chan result)
	go func() {
		peer, response, err := s.tryResumePeerPTY(ctx, b)
		select {
		case resultCh <- result{peer, response, err}:
		case <-ctx.Done():
			if peer != nil {
				_ = peer.Close()
			}
		}
	}()

	// The host may be waiting on Mesh's per-peer dial queue. End the local
	// recovery window on time, even if a queued dial is still unwinding.
	select {
	case result := <-resultCh:
		if ctx.Err() == nil {
			return result.peer, result.response, result.err
		}
		if result.peer != nil {
			_ = result.peer.Close()
		}
	case <-ctx.Done():
	}
	if b.ctx.Err() != nil {
		return nil, proto.StreamOpenResponse{}, context.Cause(b.ctx)
	}
	return nil, proto.StreamOpenResponse{}, conn.APIError{Code: conn.ErrCodeTimedOut, Stage: conn.StageChannel, Message: "peer PTY did not resume within the recovery window"}
}

func (s *Service) tryResumePeerPTY(ctx context.Context, b *peerPTYBridge) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	for ctx.Err() == nil {
		peer, resp, err := s.openPTYPeer(ctx, b.peerID, b.openRequest(true))
		if err == nil || !conn.ShouldRetry(err) {
			return peer, resp, err
		}
		timer := time.NewTimer(peerPTYResumeDelay)
		select {
		case <-ctx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}
	// Let the owner publish the canonical recovery-window error.
	return nil, proto.StreamOpenResponse{}, ctx.Err()
}

func (b *peerPTYBridge) setLeg(leg *peerPTYLeg) {
	b.mu.Lock()
	b.leg = leg
	b.mu.Unlock()
	select {
	case b.changed <- struct{}{}:
	default:
	}
}

func (b *peerPTYBridge) acquireLeg() *peerPTYLeg {
	for b.ctx.Err() == nil {
		if leg := b.tryAcquireLeg(); leg != nil {
			return leg
		}
		select {
		case <-b.ctx.Done():
			return nil
		case <-b.changed:
		}
	}
	return nil
}

func (b *peerPTYBridge) tryAcquireLeg() *peerPTYLeg {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.leg != nil {
		b.leg.writes.Add(1)
	}
	return b.leg
}

func (b *peerPTYBridge) readInput(done chan<- struct{}) {
	defer close(done)
	err := readPeerPTYInput(b.st.wire, b.sendInput)
	if err != nil {
		b.cancel(err)
	}
}

func (b *peerPTYBridge) sendInput(kind byte, payload []byte) (bool, error) {
	if kind == proto.PTYFrameDetach {
		if leg := b.tryAcquireLeg(); leg != nil {
			defer leg.writes.Done()
			err := writePeerPTYDetach(leg)
			if errors.Is(err, ErrPeerPTYInputStopped) {
				// Drain the output for a final denial. A normal FIN still
				// completes this detach without opening another leg.
				b.terminal.Store(true)
				return false, nil
			}
			if err != nil && !conn.ShouldRetry(err) {
				b.cancel(err)
				return false, err
			}
		}
		b.terminal.Store(true)
		b.cancel(nil)
		return false, nil
	}
	if kind == proto.PTYFrameResize {
		var size proto.PTYResizePayload
		if json.Unmarshal(payload, &size) == nil && size.Cols > 0 && size.Rows > 0 {
			b.size.Store(uint32(size.Cols)<<16 | uint32(size.Rows))
		}
	}
	leg := b.acquireLeg()
	if leg == nil {
		return false, nil
	}
	defer leg.writes.Done()
	if kind == proto.PTYFrameClose {
		leg.closeRequested.Store(true)
	}
	if err := leg.writer.WriteFrame(kind, payload); err != nil {
		if kind == proto.PTYFrameClose {
			leg.closeRequested.Store(false)
		}
		if errors.Is(err, ErrPeerPTYInputStopped) {
			return false, nil
		}
		if !conn.ShouldRetry(err) {
			b.cancel(err)
			return false, err
		}
		interruptPeerPTYRead(leg.stream)
		return true, nil // The write outcome is unknown, so never replay stdin across legs.
	}

	return true, nil
}

func writePeerPTYClose(fw *frame.Writer, peer io.Writer) {
	setPTYWriteDeadline(peer, time.Now().Add(peerPTYMigrationDrain))
	_ = fw.WriteClose()
}

func peerPTYContextError(ctx context.Context) error {
	err := context.Cause(ctx)
	if errors.Is(err, frame.ErrPayloadTooLarge) {
		return invalidRequest(err.Error())
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, context.Canceled) || errors.Is(err, net.ErrClosed) {
		return nil
	}
	return err
}

func (s *Service) peerRoute(peerID string, stream io.ReadWriteCloser, response proto.StreamOpenResponse) proto.RouteInfo {
	if s.hooks.PeerStreamRoute != nil {
		return s.hooks.PeerStreamRoute(peerID, stream, response)
	}
	route := proto.RouteInfo{
		Kind: proto.RouteMeshDirect, Engine: proto.EngineNetd, PeerService: proto.PeerServicePeer,
		Via: []string{peerID}, RTTms: -1, ObservedAt: s.now().UTC(),
	}
	switch response.RouteKind {
	case proto.RouteLAN:
		route.Kind = proto.RouteLAN
	case proto.RouteMeshRelay:
		route.Kind = proto.RouteMeshRelay
		if s.hooks.PeerLookup != nil {
			if state, ok := s.hooks.PeerLookup(peerID); ok && state.RelayVia != "" {
				route.Via = []string{state.RelayVia, peerID}
			}
		}
	}
	return route
}
