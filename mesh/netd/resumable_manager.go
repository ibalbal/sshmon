package netd

import (
	"crypto/ed25519"
	"crypto/subtle"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

const (
	resumableRingCapacity  = 1024 * 1024
	resumableMaxFrameChunk = 32 * 1024
	resumableAckThreshold  = 64 * 1024
	resumableAckDelay      = 30 * time.Millisecond
	resumableAckMaxDelay   = 60 * time.Millisecond
	defaultResumableTTL    = 2 * time.Minute
	maxResumableSessions   = 256
)

func resumableAckWindowThreshold(ringCap int) uint64 {
	if ringCap <= 0 {
		return resumableAckThreshold
	}
	quarter := ringCap / 4
	if quarter < 1 {
		quarter = 1
	}
	if quarter < resumableAckThreshold {
		return uint64(quarter)
	}
	return resumableAckThreshold
}

func signalWakeChan(ch chan struct{}) {
	if ch == nil {
		return
	}
	select {
	case ch <- struct{}{}:
	default:
	}
}

func isResumableStreamKind(kind proto.StreamKind) bool {
	switch kind {
	case proto.StreamHostSSH, proto.StreamSubnetTCP, proto.StreamPeerSFTP, proto.StreamLocalPort:
		return true
	default:
		return false
	}
}

// slidingByteRing stores up to len(buf) unacknowledged stream bytes indexed by absolute byte offset.
type slidingByteRing struct {
	buf   []byte
	base  uint64
	total uint64
}

func newSlidingByteRing(capacity int) slidingByteRing {
	if capacity <= 0 {
		capacity = resumableRingCapacity
	}
	return slidingByteRing{buf: make([]byte, capacity)}
}

func (r *slidingByteRing) unacked() int {
	return int(r.total - r.base)
}

func (r *slidingByteRing) freeSpace() int {
	return len(r.buf) - r.unacked()
}

func (r *slidingByteRing) append(p []byte) {
	if len(p) == 0 || len(r.buf) == 0 {
		return
	}
	capU := uint64(len(r.buf))
	pos := int(r.total % capU)
	first := min(len(p), len(r.buf)-pos)
	copy(r.buf[pos:], p[:first])
	if first < len(p) {
		copy(r.buf[0:], p[first:])
	}
	r.total += uint64(len(p))
}

func (r *slidingByteRing) ack(offset uint64) bool {
	if offset <= r.base {
		return false
	}
	if offset > r.total {
		offset = r.total
	}
	r.base = offset
	return true
}

func (r *slidingByteRing) copyAt(offset uint64, dst []byte) (int, error) {
	if offset < r.base || offset > r.total {
		return 0, fmt.Errorf("offset %d outside sliding ring [%d, %d]", offset, r.base, r.total)
	}
	avail := int(r.total - offset)
	if avail == 0 || len(dst) == 0 {
		return 0, nil
	}
	n := min(avail, len(dst))
	capU := uint64(len(r.buf))
	pos := int(offset % capU)
	first := min(n, len(r.buf)-pos)
	copy(dst[:first], r.buf[pos:pos+first])
	if first < n {
		copy(dst[first:n], r.buf[0:n-first])
	}
	return n, nil
}

type resumableSessionManager struct {
	mu          sync.Mutex
	sessions    map[string]*resumableSession
	detachedTTL time.Duration
	ringCap     int
}

func newResumableSessionManager() *resumableSessionManager {
	return &resumableSessionManager{
		sessions:    make(map[string]*resumableSession),
		detachedTTL: defaultResumableTTL,
		ringCap:     resumableRingCapacity,
	}
}

func (m *resumableSessionManager) SetDetachedTTLForTest(d time.Duration) {
	m.mu.Lock()
	if d > 0 {
		m.detachedTTL = d
	}
	m.mu.Unlock()
}

func (m *resumableSessionManager) ActiveCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.sessions)
}

func (m *resumableSessionManager) lookupExisting(
	sessionID string,
	kind proto.StreamKind,
	callerPub ed25519.PublicKey,
) (*resumableSession, error) {
	m.mu.Lock()
	existing, ok := m.sessions[sessionID]
	m.mu.Unlock()
	if !ok {
		return nil, nil
	}
	if subtle.ConstantTimeCompare(existing.ownerPub, callerPub) != 1 {
		return nil, errors.New("resumable stream session belongs to a different peer identity")
	}
	if existing.kind != kind {
		return nil, errors.New("resumable stream kind mismatch")
	}
	existing.mu.Lock()
	closed := existing.closed
	existing.mu.Unlock()
	if closed {
		m.remove(sessionID, existing)
		return nil, nil
	}
	return existing, nil
}

func (m *resumableSessionManager) registerNew(
	sessionID string,
	kind proto.StreamKind,
	localPort int,
	callerPub ed25519.PublicKey,
	grantID, shareID string,
	backend io.ReadWriteCloser,
	initialServerBytes []byte,
) (*resumableSession, error) {
	ownerCopy := make([]byte, len(callerPub))
	copy(ownerCopy, callerPub)

	m.mu.Lock()
	if existing, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		_ = backend.Close()
		if subtle.ConstantTimeCompare(existing.ownerPub, callerPub) != 1 {
			return nil, errors.New("resumable stream session belongs to a different peer identity")
		}
		return existing, nil
	}
	if len(m.sessions) >= maxResumableSessions {
		m.mu.Unlock()
		_ = backend.Close()
		return nil, fmt.Errorf("max concurrent resumable stream sessions (%d) reached", maxResumableSessions)
	}
	ringCap := m.ringCap
	if ringCap <= 0 {
		ringCap = resumableRingCapacity
	}
	sess := &resumableSession{
		id:          sessionID,
		kind:        kind,
		localPort:   localPort,
		ownerPub:    ed25519.PublicKey(ownerCopy),
		grantID:     grantID,
		shareID:     shareID,
		manager:     m,
		backend:     backend,
		txRing:      newSlidingByteRing(ringCap),
		txWakeCh:    make(chan struct{}, 1),
		spaceWakeCh: make(chan struct{}, 1),
	}
	if len(initialServerBytes) > 0 {
		sess.txRing.append(initialServerBytes)
	}
	m.sessions[sessionID] = sess
	m.mu.Unlock()

	go sess.readBackendLoop()
	return sess, nil
}

func (m *resumableSessionManager) remove(sessionID string, target *resumableSession) {
	m.mu.Lock()
	if cur, ok := m.sessions[sessionID]; ok && (target == nil || cur == target) {
		delete(m.sessions, sessionID)
	}
	m.mu.Unlock()
}

func (m *resumableSessionManager) RevokeByGrantOrShare(grantID, shareID string) int {
	var victims []*resumableSession
	m.mu.Lock()
	for id, s := range m.sessions {
		if (grantID != "" && s.grantID == grantID) || (shareID != "" && s.shareID == shareID) {
			victims = append(victims, s)
			delete(m.sessions, id)
		}
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
	return len(victims)
}

func (m *resumableSessionManager) TerminateByKind(kind proto.StreamKind) int {
	var victims []*resumableSession
	m.mu.Lock()
	for id, s := range m.sessions {
		if s.kind == kind {
			victims = append(victims, s)
			delete(m.sessions, id)
		}
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
	return len(victims)
}

func (m *resumableSessionManager) TerminateDisallowedLocalPorts(allowedPorts []int) int {
	allowSet := make(map[int]bool, len(allowedPorts))
	for _, p := range allowedPorts {
		allowSet[p] = true
	}
	var victims []*resumableSession
	m.mu.Lock()
	for id, s := range m.sessions {
		if s.kind == proto.StreamLocalPort && !allowSet[s.localPort] {
			victims = append(victims, s)
			delete(m.sessions, id)
		}
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
	return len(victims)
}

func (m *resumableSessionManager) CloseAll() {
	m.mu.Lock()
	victims := make([]*resumableSession, 0, len(m.sessions))
	for id, s := range m.sessions {
		victims = append(victims, s)
		delete(m.sessions, id)
	}
	m.mu.Unlock()
	for _, s := range victims {
		s.terminate()
	}
}
