package netd

import (
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// A denial shares the PTY writer with ordinary frames and the initial response.
// Limit the wait for a peer that has stopped reading.
const inboundDenialWriteTimeout = 250 * time.Millisecond

type inboundPeerWire struct {
	*BufferedStream
	kind      proto.StreamKind
	routeKind proto.RouteKind
	mu        sync.Mutex
	denying   atomic.Bool
	denyOnce  sync.Once
	opened    bool
	closed    bool
	partial   bool
}

func newInboundPeerStream(raw quic.Stream, kind proto.StreamKind, routeKind proto.RouteKind) *inboundPeerWire {
	return &inboundPeerWire{BufferedStream: NewBufferedStream(raw), kind: kind, routeKind: routeKind}
}

func (b *inboundPeerWire) Write(p []byte) (int, error) {
	if b.kind != proto.StreamPeerPTY {
		return b.Stream.Write(p)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.denying.Load() {
		return 0, net.ErrClosed
	}
	n, err := b.Stream.Write(p)
	if err != nil && n > 0 {
		b.partial = true
	}
	return n, err
}

func (b *inboundPeerWire) Close() error {
	// Let the denial writer close the send half after the typed message.
	if b.denying.Load() {
		return nil
	}
	if b.kind == proto.StreamPeerPTY {
		// quic-go Close requires that no Write is in progress.
		_ = b.SetWriteDeadline(time.Now())
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || b.denying.Load() {
		return nil
	}
	b.closed = true
	return b.Stream.Close()
}

func (b *inboundPeerWire) respond(resp proto.StreamOpenResponse) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || b.denying.Load() {
		return net.ErrClosed
	}
	err := frame.WriteJSONLine(b.Stream, resp)
	b.opened = err == nil && resp.OK
	b.partial = err != nil
	return err
}

func (b *inboundPeerWire) rejectOpen(err error, routeKind proto.RouteKind) {
	var denial proto.PeerDenial
	if errors.As(err, &denial) {
		b.deny(denial)
		return
	}
	resp := proto.StreamOpenResponse{Error: err.Error(), RouteKind: routeKind}
	var protocolErr peerStreamProtocolError
	if errors.As(err, &protocolErr) {
		resp.ErrorCode = protocolErr.code
	}
	_ = b.respond(resp)
	_ = b.Close()
}

func (b *inboundPeerWire) deny(denial proto.PeerDenial) {
	b.denyOnce.Do(func() {
		b.denying.Store(true)
		deadline := time.Now().Add(inboundDenialWriteTimeout)
		_ = b.Stream.SetWriteDeadline(deadline)
		b.deliverDenial(denial, deadline)
	})
}

func (b *inboundPeerWire) deliverDenial(denial proto.PeerDenial, deadline time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	code := quic.StreamErrorCode(denial.DenyReason.StreamErrorCode())
	if b.closed {
		// A tunnel can finish sending before it finishes receiving.
		b.CancelRead(code)
		if b.kind != proto.StreamPeerPTY {
			b.CancelWrite(code)
		}
		return
	}
	b.closed = true
	_ = b.Stream.SetWriteDeadline(deadline)
	if !b.partial && b.writeDenial(denial) {
		_ = b.Stream.Close()
		b.CancelRead(0)
		return
	}
	b.CancelWrite(code)
	b.CancelRead(code)
}

// SetWriteDeadline preserves a pending denial when an attachment is also
// shutting down and tries to interrupt its normal output pump.
func (b *inboundPeerWire) SetWriteDeadline(deadline time.Time) error {
	if b.denying.Load() {
		return nil
	}
	return b.Stream.SetWriteDeadline(deadline)
}

func (b *inboundPeerWire) writeDenial(denial proto.PeerDenial) bool {
	if !b.opened {
		return frame.WriteJSONLine(b.Stream, proto.StreamOpenResponse{
			RouteKind: b.routeKind, DenyReason: denial.DenyReason, DenyDetail: denial.DenyDetail,
		}) == nil
	}
	if b.kind == proto.StreamPeerPTY {
		return frame.NewWriter(b.Stream).WriteControlJSON(proto.PTYDenialControl{
			Type: proto.PTYControlTypeDenied, PeerDenial: denial,
		}) == nil
	}
	return false
}

func (b *inboundPeerWire) AbortRead(code uint64) {
	if !b.denying.Load() {
		b.BufferedStream.AbortRead(code)
	}
}

func (b *inboundPeerWire) abort() {
	if !b.denying.Load() {
		b.CancelWrite(0)
		b.CancelRead(0)
	}
}
