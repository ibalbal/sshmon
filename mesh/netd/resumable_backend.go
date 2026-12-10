package netd

import (
	"io"
	"net"
)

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
	s.signalTXWake()
	s.signalSpaceWake()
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
			s.mu.Unlock()
			<-s.spaceWakeCh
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
				s.signalTXWake()
			}
			s.mu.Unlock()
		}
		if err != nil {
			s.mu.Lock()
			if !s.closed {
				s.backendEOF = true
				s.signalTXWake()
			}
			s.mu.Unlock()
			return
		}
	}
}
