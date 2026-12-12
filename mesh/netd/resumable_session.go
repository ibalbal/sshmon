package netd

import (
	"context"
	"crypto/ed25519"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"sshmon/mesh/frame"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

type resumableSession struct {
	id        string
	kind      proto.StreamKind
	localPort int
	ownerPub  ed25519.PublicKey
	grantID   string
	shareID   string
	manager   *resumableSessionManager
	backend   io.ReadWriteCloser

	mu            sync.Mutex
	txRing        slidingByteRing
	rxTotal       uint64
	rxFinalOffset uint64
	rxHasFinal    bool
	rxHalfClosed  bool
	backendEOF    bool
	closed        bool
	txWakeCh      chan struct{} // cap-1 signal for single active serveAttachment TX loop
	spaceWakeCh   chan struct{} // cap-1 signal for single readBackendLoop
	attachGen     uint64
	activeCancel  context.CancelFunc
	activeStream  *inboundPeerWire
	activeDone    chan struct{}
	detachTimer   *time.Timer

	writeBackendMu sync.Mutex
}

func (s *resumableSession) signalTXWake() {
	signalWakeChan(s.txWakeCh)
}

func (s *resumableSession) signalSpaceWake() {
	signalWakeChan(s.spaceWakeCh)
}

type resumableAttachment struct {
	stream *inboundPeerWire
	cancel context.CancelFunc
	done   chan struct{}
}

func (a resumableAttachment) interrupt() {
	if a.cancel != nil {
		a.cancel()
	}
	if a.stream != nil {
		a.stream.CancelRead(0)
		_ = a.stream.Close()
	}
}

func (s *resumableSession) serveAttachment(
	streamCtx context.Context,
	bs *inboundPeerWire,
	resumeOffset uint64,
	resumed bool,
	routeKind proto.RouteKind,
) {
	ctx, cancel := context.WithCancel(streamCtx)
	leg := resumableAttachment{stream: bs, cancel: cancel, done: make(chan struct{})}
	previous, gen, err := s.installAttachment(leg)
	if err != nil {
		cancel()
		bs.rejectOpen(err, routeKind)
		return
	}
	defer close(leg.done)
	defer s.onDetach(gen)
	defer leg.interrupt()

	// Wait for the previous RX loop before taking a snapshot of ServerReadOffset.
	// Otherwise both legs could write the same bytes to the backend.
	previous.interrupt()
	if previous.done != nil {
		select {
		case <-previous.done:
		case <-ctx.Done():
			return
		}
	}
	resp, ackThreshold, err := s.attachmentResponse(ctx, gen, resumeOffset, resumed, routeKind)
	if err != nil {
		if err != context.Canceled {
			bs.rejectOpen(err, routeKind)
		}
		return
	}
	if err := bs.respond(resp); err != nil {
		return
	}

	stop := context.AfterFunc(ctx, leg.interrupt)
	defer stop()
	rxDone := make(chan struct{})
	go func() {
		defer close(rxDone)
		s.runAttachmentRX(ctx, cancel, bs)
	}()
	s.runAttachmentTX(ctx, bs, resumeOffset, resp.ServerReadOffset, ackThreshold)
	leg.interrupt()
	<-rxDone
}

func (s *resumableSession) installAttachment(leg resumableAttachment) (resumableAttachment, uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return resumableAttachment{}, 0, net.ErrClosed
	}
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	prev := resumableAttachment{stream: s.activeStream, cancel: s.activeCancel, done: s.activeDone}
	s.attachGen++
	s.activeCancel = leg.cancel
	s.activeStream = leg.stream
	s.activeDone = leg.done
	return prev, s.attachGen, nil
}

func (s *resumableSession) attachmentResponse(
	ctx context.Context, gen, offset uint64, resumed bool, routeKind proto.RouteKind,
) (proto.StreamOpenResponse, uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return proto.StreamOpenResponse{}, 0, net.ErrClosed
	}
	if s.attachGen != gen || ctx.Err() != nil {
		return proto.StreamOpenResponse{}, 0, context.Canceled
	}
	if offset < s.txRing.base || offset > s.txRing.total {
		return proto.StreamOpenResponse{}, 0,
			fmt.Errorf("resume offset %d outside server window [%d, %d]", offset, s.txRing.base, s.txRing.total)
	}
	return proto.StreamOpenResponse{
		OK: true, RouteKind: routeKind, Resumable: true, Resumed: resumed,
		BaseOffset: s.txRing.base, CurrentOffset: s.txRing.total, ServerReadOffset: s.rxTotal,
	}, resumableAckWindowThreshold(len(s.txRing.buf)), nil
}

func (s *resumableSession) runAttachmentRX(legCtx context.Context, legCancel context.CancelFunc, bs *inboundPeerWire) {
	var scratch []byte

	for {
		if legCtx.Err() != nil {
			return
		}
		var ft byte
		var payload []byte
		var err error
		ft, payload, scratch, err = frame.ReadInto(bs, scratch)
		if err != nil {
			legCancel()
			return
		}
		if legCtx.Err() != nil {
			return
		}
		switch ft {
		case proto.ResumableFrameData:
			if len(payload) > 0 && !s.receiveAttachmentData(legCtx, payload) {
				return
			}

		case proto.ResumableFrameAck:
			if len(payload) >= 8 {
				ackOff := binary.BigEndian.Uint64(payload[:8])
				s.mu.Lock()
				if s.txRing.ack(ackOff) {
					s.signalSpaceWake()
				}
				if s.backendEOF && s.rxHalfClosed && s.txRing.base == s.txRing.total {
					s.signalTXWake()
				}
				s.mu.Unlock()
			}

		case proto.ResumableFrameHalfClose:
			if len(payload) >= 8 {
				finalOff := binary.BigEndian.Uint64(payload[:8])
				s.mu.Lock()
				s.rxHasFinal = true
				s.rxFinalOffset = finalOff
				doHalfClose := !s.rxHalfClosed && s.rxTotal >= finalOff
				if doHalfClose {
					s.rxHalfClosed = true
				}
				s.signalTXWake()
				s.mu.Unlock()
				if doHalfClose {
					closeWriteBackend(s.backend)
				}
			}

		case proto.ResumableFrameClose:
			s.terminate()
			return

		case proto.ResumableFrameMigrate:
			legCancel()
			return
		}
	}
}

func (s *resumableSession) receiveAttachmentData(ctx context.Context, payload []byte) bool {
	s.writeBackendMu.Lock()
	if ctx.Err() != nil {
		s.writeBackendMu.Unlock()
		return false
	}
	err := frame.WriteAll(s.backend, payload)
	s.writeBackendMu.Unlock()
	if err != nil {
		s.terminate()
		return false
	}
	s.mu.Lock()
	s.rxTotal += uint64(len(payload))
	doHalfClose := s.rxHasFinal && !s.rxHalfClosed && s.rxTotal >= s.rxFinalOffset
	if doHalfClose {
		s.rxHalfClosed = true
	}
	s.signalTXWake()
	s.mu.Unlock()
	if doHalfClose {
		closeWriteBackend(s.backend)
	}
	return true
}

func (s *resumableSession) onDetach(gen uint64) {
	ttl := defaultResumableTTL
	if s.manager != nil {
		s.manager.mu.Lock()
		if s.manager.detachedTTL > 0 {
			ttl = s.manager.detachedTTL
		}
		s.manager.mu.Unlock()
	}
	s.mu.Lock()
	if s.closed || s.attachGen != gen {
		s.mu.Unlock()
		return
	}
	s.activeCancel = nil
	s.activeStream = nil
	s.activeDone = nil
	if s.detachTimer != nil {
		s.detachTimer.Stop()
	}
	s.detachTimer = time.AfterFunc(ttl, func() {
		s.terminate()
	})
	s.mu.Unlock()
}
