package netd

import (
	"context"
	"crypto/ed25519"
	"encoding/binary"
	"fmt"
	"io"
	"net"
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
	wakeCh        chan struct{}
	attachGen     uint64
	activeCancel  context.CancelFunc
	activeStream  *BufferedStream
	activeDone    chan struct{}
	detachTimer   *time.Timer

	writeBackendMu sync.Mutex
}

func (s *resumableSession) wakeLocked() {
	close(s.wakeCh)
	s.wakeCh = make(chan struct{})
}

func (s *resumableSession) terminate() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	cancel := s.activeCancel
	s.activeCancel = nil
	bs := s.activeStream
	s.activeStream = nil
	s.activeDone = nil
	s.wakeLocked()
	s.mu.Unlock()

	if s.manager != nil {
		s.manager.remove(s.id, s)
	}
	if cancel != nil {
		cancel()
	}
	if bs != nil {
		bs.CancelRead(0)
		_ = bs.Close()
	}
	_ = s.backend.Close()
}

func closeWriteBackend(w io.ReadWriteCloser) {
	if tc, ok := w.(*net.TCPConn); ok {
		_ = tc.CloseWrite()
		return
	}
	if cw, ok := w.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	}
}

func (s *resumableSession) readBackendLoop() {
	buf := make([]byte, resumableMaxFrameChunk)
	for {
		s.mu.Lock()
		for !s.closed && s.txRing.freeSpace() == 0 {
			w := s.wakeCh
			s.mu.Unlock()
			<-w
			s.mu.Lock()
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		maxRead := min(len(buf), s.txRing.freeSpace())
		s.mu.Unlock()

		n, err := s.backend.Read(buf[:maxRead])
		if n > 0 {
			s.mu.Lock()
			if !s.closed {
				s.txRing.append(buf[:n])
				s.wakeLocked()
			}
			s.mu.Unlock()
		}
		if err != nil {
			s.mu.Lock()
			if !s.closed {
				s.backendEOF = true
				s.wakeLocked()
			}
			s.mu.Unlock()
			return
		}
	}
}

func (s *resumableSession) serveAttachment(
	streamCtx context.Context,
	bs *BufferedStream,
	resumeOffset uint64,
	resumed bool,
	linkType proto.LinkType,
) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: "session closed", LinkType: linkType})
		_ = bs.Close()
		return
	}
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	prevCancel := s.activeCancel
	prevStream := s.activeStream
	prevDone := s.activeDone
	legCtx, legCancel := context.WithCancel(streamCtx)
	myDone := make(chan struct{})
	s.attachGen++
	myGen := s.attachGen
	s.activeCancel = legCancel
	s.activeStream = bs
	s.activeDone = myDone
	s.mu.Unlock()

	defer close(myDone)

	// Terminate previous leg and wait for its RX loop to exit completely BEFORE snapshotting
	// ServerReadOffset (s.rxTotal), guaranteeing zero duplicate writes to s.backend across migration.
	if prevCancel != nil {
		prevCancel()
	}
	if prevStream != nil {
		prevStream.CancelRead(0)
		_ = prevStream.Close()
	}
	if prevDone != nil {
		select {
		case <-prevDone:
		case <-legCtx.Done():
			legCancel()
			_ = bs.Close()
			s.onDetach(myGen)
			return
		}
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		legCancel()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: "session closed", LinkType: linkType})
		_ = bs.Close()
		return
	}
	if s.attachGen != myGen || legCtx.Err() != nil {
		s.mu.Unlock()
		legCancel()
		_ = bs.Close()
		return
	}
	if resumeOffset < s.txRing.base || resumeOffset > s.txRing.total {
		txBase, txTotal := s.txRing.base, s.txRing.total
		s.mu.Unlock()
		legCancel()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("resume offset %d outside server window [%d, %d]", resumeOffset, txBase, txTotal),
			LinkType: linkType,
		})
		_ = bs.Close()
		s.onDetach(myGen)
		return
	}
	resp := proto.StreamOpenResponse{
		OK:               true,
		LinkType:         linkType,
		Resumable:        true,
		Resumed:          resumed,
		BaseOffset:       s.txRing.base,
		CurrentOffset:    s.txRing.total,
		ServerReadOffset: s.rxTotal,
	}
	s.mu.Unlock()

	if err := WriteJSONLine(bs, resp); err != nil {
		legCancel()
		_ = bs.Close()
		s.onDetach(myGen)
		return
	}

	fw := NewPTYFrameWriter(bs)
	legDone := make(chan struct{})

	go func() {
		select {
		case <-legCtx.Done():
			bs.CancelRead(0)
			_ = bs.Close()
		case <-legDone:
		}
	}()

	rxDone := make(chan struct{})
	go func() {
		defer close(rxDone)
		s.runAttachmentRX(legCtx, legCancel, bs, fw)
	}()

	cursor := resumeOffset
	sentHalfClose := false
	chunk := make([]byte, resumableMaxFrameChunk)
	for {
		s.mu.Lock()
		for !s.closed && legCtx.Err() == nil && cursor >= s.txRing.total && (!s.backendEOF || sentHalfClose) {
			w := s.wakeCh
			s.mu.Unlock()
			select {
			case <-w:
			case <-legCtx.Done():
			}
			s.mu.Lock()
		}
		if s.closed || legCtx.Err() != nil {
			s.mu.Unlock()
			break
		}
		if cursor < s.txRing.total {
			n, cerr := s.txRing.copyAt(cursor, chunk)
			s.mu.Unlock()
			if cerr != nil {
				s.terminate()
				break
			}
			if werr := fw.WriteFrame(proto.ResumableFrameData, chunk[:n]); werr != nil {
				break
			}
			cursor += uint64(n)
			continue
		}
		if s.backendEOF && !sentHalfClose {
			finalTX := s.txRing.total
			s.mu.Unlock()
			var eofBuf [8]byte
			binary.BigEndian.PutUint64(eofBuf[:], finalTX)
			if werr := fw.WriteFrame(proto.ResumableFrameHalfClose, eofBuf[:]); werr != nil {
				break
			}
			sentHalfClose = true
			continue
		}
		s.mu.Unlock()
	}

	legCancel()
	close(legDone)
	bs.CancelRead(0)
	_ = bs.Close()
	<-rxDone
	s.onDetach(myGen)
}

func (s *resumableSession) runAttachmentRX(legCtx context.Context, legCancel context.CancelFunc, bs *BufferedStream, fw *PTYFrameWriter) {
	var scratch []byte
	s.mu.Lock()
	lastAckSent := s.rxTotal
	s.mu.Unlock()

	for {
		if legCtx.Err() != nil {
			return
		}
		var ft byte
		var payload []byte
		var err error
		ft, payload, scratch, err = ReadPTYFrameInto(bs, scratch)
		if err != nil {
			legCancel()
			return
		}
		if legCtx.Err() != nil {
			return
		}
		switch ft {
		case proto.ResumableFrameData:
			if len(payload) == 0 {
				continue
			}
			if legCtx.Err() != nil {
				return
			}
			s.writeBackendMu.Lock()
			if legCtx.Err() != nil {
				s.writeBackendMu.Unlock()
				return
			}
			werr := writeAll(s.backend, payload)
			s.writeBackendMu.Unlock()
			if werr != nil {
				s.terminate()
				return
			}
			s.mu.Lock()
			s.rxTotal += uint64(len(payload))
			curRX := s.rxTotal
			doHalfClose := s.rxHasFinal && !s.rxHalfClosed && curRX >= s.rxFinalOffset
			if doHalfClose {
				s.rxHalfClosed = true
			}
			s.wakeLocked()
			s.mu.Unlock()
			if doHalfClose {
				closeWriteBackend(s.backend)
			}
			if curRX-lastAckSent >= resumableAckThreshold || bs.br.Buffered() == 0 {
				var ackBuf [8]byte
				binary.BigEndian.PutUint64(ackBuf[:], curRX)
				if fw.WriteFrame(proto.ResumableFrameAck, ackBuf[:]) == nil {
					lastAckSent = curRX
				}
			}

		case proto.ResumableFrameAck:
			if len(payload) >= 8 {
				ackOff := binary.BigEndian.Uint64(payload[:8])
				s.mu.Lock()
				s.txRing.ack(ackOff)
				bothDone := s.backendEOF && s.rxHalfClosed && s.txRing.base == s.txRing.total
				s.wakeLocked()
				s.mu.Unlock()
				if bothDone {
					_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
					s.terminate()
					return
				}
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
				bothDone := s.backendEOF && s.rxHalfClosed && s.txRing.base == s.txRing.total
				s.wakeLocked()
				s.mu.Unlock()
				if doHalfClose {
					closeWriteBackend(s.backend)
				}
				if bothDone {
					_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
					s.terminate()
					return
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
