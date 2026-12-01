package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

type ptyHandle interface {
	Read(p []byte) (int, error)
	Write(p []byte) (int, error)
	Resize(cols, rows uint16) error
	Wait() int
	Terminate()
	Close() error
}

const (
	defaultPTYRingCapacity = 256 * 1024
	defaultPTYDetachedTTL  = 12 * time.Hour
	defaultPTYExitedTTL    = 5 * time.Minute
	maxManagedPTYSessions  = 64
)

func sanitizePTYSessionID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
			return ""
		}
	}
	return s
}

type ptyAttachment struct {
	gen    uint64
	cancel context.CancelFunc
	stream *BufferedStream
}

type managedPTYSession struct {
	id       string
	ownerPub ed25519.PublicKey
	grantID  string
	shareID  string
	manager  *ptySessionManager

	pty ptyHandle

	mu           sync.Mutex
	ring         []byte
	ringStart    int
	ringLen      int
	totalBytes   uint64
	changed      chan struct{}
	active       *ptyAttachment
	attachSeq    uint64
	exited       bool
	exitCode     int
	closed       bool
	detachTimer  *time.Timer
	exitedTimer  *time.Timer
	readLoopDone chan struct{}
}

type ptySessionManager struct {
	mu          sync.Mutex
	sessions    map[string]*managedPTYSession
	detachedTTL time.Duration
	exitedTTL   time.Duration
	ringCap     int
}

func newPTYSessionManager() *ptySessionManager {
	return &ptySessionManager{
		sessions:    make(map[string]*managedPTYSession),
		detachedTTL: defaultPTYDetachedTTL,
		exitedTTL:   defaultPTYExitedTTL,
		ringCap:     defaultPTYRingCapacity,
	}
}

func (m *ptySessionManager) SetDetachedTTLForTest(d time.Duration) {
	m.mu.Lock()
	if d > 0 {
		m.detachedTTL = d
	}
	m.mu.Unlock()
}

func (m *ptySessionManager) ActiveCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.sessions)
}

func (m *ptySessionManager) getOrCreate(
	sessionID string,
	callerPub ed25519.PublicKey,
	grantID, shareID string,
	cols, rows uint16,
	termEnv string,
) (*managedPTYSession, bool, error) {
	m.mu.Lock()
	if existing, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		if subtle.ConstantTimeCompare(existing.ownerPub, callerPub) != 1 {
			return nil, false, errors.New("pty session belongs to a different peer identity")
		}
		existing.mu.Lock()
		isClosed := existing.closed
		existing.mu.Unlock()
		if !isClosed {
			return existing, true, nil
		}
		// Previously closed session; fall through to recreate under lock.
		m.mu.Lock()
		if cur, stillThere := m.sessions[sessionID]; stillThere && cur == existing {
			delete(m.sessions, sessionID)
		}
	}
	if len(m.sessions) >= maxManagedPTYSessions {
		m.mu.Unlock()
		return nil, false, fmt.Errorf("max concurrent persistent PTY sessions (%d) reached", maxManagedPTYSessions)
	}
	ringCap := m.ringCap
	if ringCap <= 0 {
		ringCap = defaultPTYRingCapacity
	}
	m.mu.Unlock()

	ptyH, err := startPTY(cols, rows, termEnv)
	if err != nil {
		return nil, false, fmt.Errorf("start pty: %w", err)
	}

	ownerCopy := make([]byte, len(callerPub))
	copy(ownerCopy, callerPub)

	sess := &managedPTYSession{
		id:           sessionID,
		ownerPub:     ed25519.PublicKey(ownerCopy),
		grantID:      grantID,
		shareID:      shareID,
		manager:      m,
		pty:          ptyH,
		ring:         make([]byte, ringCap),
		changed:      make(chan struct{}),
		readLoopDone: make(chan struct{}),
	}

	m.mu.Lock()
	if raceExisting, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		ptyH.Terminate()
		_ = ptyH.Close()
		_ = ptyH.Wait()
		if subtle.ConstantTimeCompare(raceExisting.ownerPub, callerPub) != 1 {
			return nil, false, errors.New("pty session belongs to a different peer identity")
		}
		return raceExisting, true, nil
	}
	m.sessions[sessionID] = sess
	m.mu.Unlock()

	go sess.readPTYLoop()
	return sess, false, nil
}

func (m *ptySessionManager) remove(sessionID string, target *managedPTYSession) {
	m.mu.Lock()
	if cur, ok := m.sessions[sessionID]; ok && (target == nil || cur == target) {
		delete(m.sessions, sessionID)
	}
	m.mu.Unlock()
}

func (m *ptySessionManager) TerminateSession(sessionID string) {
	m.mu.Lock()
	sess := m.sessions[sessionID]
	delete(m.sessions, sessionID)
	m.mu.Unlock()
	if sess != nil {
		sess.terminate()
	}
}

func (m *ptySessionManager) RevokeByGrantOrShare(grantID, shareID string) int {
	var victims []*managedPTYSession
	m.mu.Lock()
	for id, sess := range m.sessions {
		if (grantID != "" && sess.grantID == grantID) || (shareID != "" && sess.shareID == shareID) {
			victims = append(victims, sess)
			delete(m.sessions, id)
		}
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
	return len(victims)
}

func (m *ptySessionManager) CloseAll() {
	m.mu.Lock()
	victims := make([]*managedPTYSession, 0, len(m.sessions))
	for id, sess := range m.sessions {
		victims = append(victims, sess)
		delete(m.sessions, id)
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
}

func (s *managedPTYSession) broadcastLocked() {
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *managedPTYSession) appendRingLocked(data []byte) {
	capLen := len(s.ring)
	if capLen == 0 || len(data) == 0 {
		return
	}
	s.totalBytes += uint64(len(data))
	if len(data) >= capLen {
		copy(s.ring, data[len(data)-capLen:])
		s.ringStart = 0
		s.ringLen = capLen
		return
	}
	if s.ringLen+len(data) > capLen {
		drop := s.ringLen + len(data) - capLen
		s.ringStart = (s.ringStart + drop) % capLen
		s.ringLen -= drop
	}
	writePos := (s.ringStart + s.ringLen) % capLen
	first := min(len(data), capLen-writePos)
	copy(s.ring[writePos:], data[:first])
	if first < len(data) {
		copy(s.ring[0:], data[first:])
	}
	s.ringLen += len(data)
}

func (s *managedPTYSession) baseOffsetLocked() uint64 {
	return s.totalBytes - uint64(s.ringLen)
}

// copyFromOffsetIntoLocked copies buffered bytes from max(offset, baseOffset) through totalBytes
// into dst (reusing dst's backing capacity up to 64KB to avoid per-keystroke echo heap allocs).
func (s *managedPTYSession) copyFromOffsetIntoLocked(offset uint64, dst []byte) ([]byte, []byte, uint64) {
	base := s.baseOffsetLocked()
	if offset < base {
		offset = base
	}
	if offset >= s.totalBytes {
		return nil, dst, s.totalBytes
	}
	avail := int(s.totalBytes - offset)
	if avail <= 0 {
		return nil, dst, s.totalBytes
	}
	var out []byte
	if avail <= cap(dst) {
		out = dst[:avail]
	} else if avail <= maxPTYFrameScratchCap {
		dst = make([]byte, avail)
		out = dst
	} else {
		out = make([]byte, avail)
	}
	capLen := len(s.ring)
	rel := int(offset - base)
	readPos := (s.ringStart + rel) % capLen
	first := min(avail, capLen-readPos)
	copy(out[:first], s.ring[readPos:readPos+first])
	if first < avail {
		copy(out[first:], s.ring[0:avail-first])
	}
	return out, dst, s.totalBytes
}

// copyFromOffsetLocked copies all buffered bytes from max(offset, baseOffset) through totalBytes.
func (s *managedPTYSession) copyFromOffsetLocked(offset uint64) ([]byte, uint64) {
	out, _, next := s.copyFromOffsetIntoLocked(offset, nil)
	return out, next
}

func (s *managedPTYSession) readPTYLoop() {
	defer close(s.readLoopDone)
	buf := make([]byte, 16*1024)
	for {
		n, err := s.pty.Read(buf)
		if n > 0 {
			s.mu.Lock()
			s.appendRingLocked(buf[:n])
			s.broadcastLocked()
			s.mu.Unlock()
		}
		if err != nil {
			break
		}
	}

	code := s.pty.Wait()
	_ = s.pty.Close()

	s.mu.Lock()
	s.exited = true
	s.exitCode = code
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if !s.closed {
		ttl := s.manager.exitedTTL
		if ttl <= 0 {
			ttl = defaultPTYExitedTTL
		}
		s.exitedTimer = time.AfterFunc(ttl, func() {
			s.manager.remove(s.id, s)
			s.terminate()
		})
	}
	s.broadcastLocked()
	s.mu.Unlock()
}

func (s *managedPTYSession) terminate() {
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
	if s.exitedTimer != nil {
		s.exitedTimer.Stop()
		s.exitedTimer = nil
	}
	active := s.active
	s.active = nil
	s.broadcastLocked()
	s.mu.Unlock()

	if active != nil {
		if active.cancel != nil {
			active.cancel()
		}
		if active.stream != nil {
			_ = active.stream.Close()
		}
	}
	s.pty.Terminate()
	_ = s.pty.Close()
	_ = s.pty.Wait()
}

func (s *managedPTYSession) attach(
	ctx context.Context,
	bs *BufferedStream,
	req proto.StreamOpenRequest,
	linkType proto.LinkType,
	resumed bool,
) {
	attachCtx, cancelAttach := context.WithCancel(ctx)
	defer cancelAttach()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "pty session has been closed",
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	prevActive := s.active
	s.attachSeq++
	myAttach := &ptyAttachment{
		gen:    s.attachSeq,
		cancel: cancelAttach,
		stream: bs,
	}
	s.active = myAttach
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	baseOffset := s.baseOffsetLocked()
	currentOffset := s.totalBytes
	s.broadcastLocked()
	s.mu.Unlock()

	// Kick any stale half-open previous attachment cleanly so only one live stream drives this PTY.
	if prevActive != nil {
		if prevActive.cancel != nil {
			prevActive.cancel()
		}
		if prevActive.stream != nil {
			_ = prevActive.stream.Close()
		}
	}

	if req.Cols > 0 && req.Rows > 0 {
		_ = s.pty.Resize(req.Cols, req.Rows)
	}

	resp := proto.StreamOpenResponse{
		OK:            true,
		LinkType:      linkType,
		Resumed:       resumed,
		BaseOffset:    baseOffset,
		CurrentOffset: currentOffset,
	}
	if err := WriteJSONLine(bs, resp); err != nil {
		s.detach(myAttach)
		_ = bs.Close()
		return
	}

	defer func() {
		s.detach(myAttach)
		_ = bs.Close()
	}()

	fw := NewPTYFrameWriter(bs)

	// Inbound client frames -> PTY master (network drops only detach; explicit PTYFrameClose terminates shell).
	inDone := make(chan struct{})
	go func() {
		defer close(inDone)
		defer cancelAttach()
		scratch := make([]byte, 0, 4096)
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, scratch, err = ReadPTYFrameInto(bs, scratch)
			if err != nil {
				return
			}
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					_, _ = s.pty.Write(payload)
				}
			case proto.PTYFrameResize:
				var rz proto.PTYResizePayload
				if json.Unmarshal(payload, &rz) == nil && rz.Cols > 0 && rz.Rows > 0 {
					_ = s.pty.Resize(rz.Cols, rz.Rows)
				}
			case proto.PTYFramePing:
				_ = fw.WritePong()
			case proto.PTYFrameClose:
				s.manager.TerminateSession(s.id)
				return
			}
		}
	}()

	// Outbound replay + live stream loop (pulling monotonically from ring buffer -> zero race / zero drops).
	cursor := req.ResumeOffset
	if !resumed && cursor == 0 {
		cursor = 0
	} else if cursor < baseOffset {
		cursor = baseOffset
	} else if cursor > currentOffset {
		cursor = currentOffset
	}

	outScratch := make([]byte, 0, 16*1024)
	for {
		s.mu.Lock()
		if s.active != myAttach {
			s.mu.Unlock()
			return
		}
		if cursor < s.totalBytes {
			var chunk []byte
			var nextCursor uint64
			chunk, outScratch, nextCursor = s.copyFromOffsetIntoLocked(cursor, outScratch)
			cursor = nextCursor
			s.mu.Unlock()
			if len(chunk) > 0 {
				if err := fw.WriteData(chunk); err != nil {
					cancelAttach()
					return
				}
			}
			continue
		}
		if s.exited {
			code := s.exitCode
			s.mu.Unlock()
			_ = fw.WriteExit(code)
			s.manager.remove(s.id, s)
			s.terminate()
			return
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		waitCh := s.changed
		s.mu.Unlock()

		select {
		case <-waitCh:
		case <-attachCtx.Done():
			return
		}
	}
}

func (s *managedPTYSession) detach(att *ptyAttachment) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active != att {
		return
	}
	s.active = nil
	if s.closed || s.exited {
		return
	}
	ttl := s.manager.detachedTTL
	if ttl <= 0 {
		ttl = defaultPTYDetachedTTL
	}
	detachedGen := att.gen
	s.detachTimer = time.AfterFunc(ttl, func() {
		s.mu.Lock()
		stillDetached := s.active == nil && s.attachSeq == detachedGen && !s.closed
		s.mu.Unlock()
		if stillDetached {
			s.manager.TerminateSession(s.id)
		}
	})
}

func (d *Daemon) servePersistentInboundPTY(
	ctx context.Context,
	bs *BufferedStream,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	sessionID := sanitizePTYSessionID(req.SessionID)
	if sessionID == "" {
		d.serveInboundPTY(ctx, bs, req, linkType)
		return
	}

	cols := req.Cols
	rows := req.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	termEnv := sanitizeTerm(req.Term)

	var grantID, shareID string
	if ticketPayload != nil {
		grantID = ticketPayload.GrantID
		shareID = ticketPayload.ShareCodeID
	}

	sess, resumed, err := d.ptyManager.getOrCreate(sessionID, callerPub, grantID, shareID, cols, rows, termEnv)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    err.Error(),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	sess.attach(ctx, bs, req, linkType, resumed)
}
