package ptyhost

import (
	"errors"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

const terminatedSessionLimit = 1024

// Host owns every persistent PTY session on this machine: creation under memory and grant
// budgets, lookup, listing, multi-client attachment, detach/resume, and teardown.
type Host struct {
	mu               sync.Mutex
	sessions         map[string]*Session
	idPrefix         string
	terminated       [terminatedSessionLimit]string
	nextTerminated   int
	pendingSessions  int
	pendingRingBytes int64
	pendingByGrant   map[string]int
	pendingRingGrant map[string]int64
	pendingShares    map[*shareLaunch]struct{}
	// sealed is set once by SealIfSessionsAre; afterwards the host launches nothing.
	sealed              bool
	observer            func(proto.PTYSessionInfo, bool)
	now                 func() time.Time
	afterFunc           func(time.Duration, func()) timer
	exitedTTL           time.Duration
	closeVerdictTTL     time.Duration
	ringCap             int
	maxTotalRingBytes   int64
	maxGrantRingBytes   int64
	startFn             StartFunc
	sessionCountChanged func()
}

// StartFunc launches the process behind a new session.
type StartFunc func(cols, rows uint16, spec LaunchSpec) (Handle, error)

// Option configures a Host.
type Option func(*Host)

// WithStarter replaces the process launcher (tests inject fake handles; OpenSSH hosting injects ssh).
func WithStarter(fn StartFunc) Option {
	return func(h *Host) { h.startFn = fn }
}

// WithSessionCountChanged installs a callback for changes to the number of
// registered sessions and for every launch that ends, registered or not. The
// host calls it outside its lock.
func WithSessionCountChanged(fn func()) Option {
	return func(h *Host) { h.sessionCountChanged = fn }
}

// WithRingCapacity sets the default per-session replay ring size in bytes (n <= 0 keeps the default).
func WithRingCapacity(n int) Option {
	return func(h *Host) {
		if n > 0 {
			h.ringCap = n
		}
	}
}

// WithGrantRingBudget caps the replay-ring bytes one grant may hold across its sessions.
func WithGrantRingBudget(n int64) Option {
	return func(h *Host) {
		if n > 0 {
			h.maxGrantRingBytes = n
		}
	}
}

// WithCloseVerdictTTL overrides the recovery retention window for unconfirmed close verdicts.
func WithCloseVerdictTTL(d time.Duration) Option {
	return func(h *Host) {
		if d > 0 {
			h.closeVerdictTTL = d
		}
	}
}

// NewHost returns an empty Host with production limits.
func NewHost(opts ...Option) *Host {
	h := &Host{
		sessions:          make(map[string]*Session),
		idPrefix:          GenerateSessionID() + "-",
		now:               time.Now,
		afterFunc:         func(d time.Duration, f func()) timer { return time.AfterFunc(d, f) },
		pendingShares:     make(map[*shareLaunch]struct{}),
		exitedTTL:         defaultPTYExitedTTL,
		closeVerdictTTL:   defaultCloseVerdictTTL,
		ringCap:           defaultPTYRingCapacity,
		maxTotalRingBytes: maxTotalPTYRingBytes,
		maxGrantRingBytes: maxGrantPTYRingBytes,
	}
	for _, opt := range opts {
		opt(h)
	}
	return h
}

type timer interface{ Stop() bool }

func (m *Host) ActiveCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.sessions)
}

// updateSessions serializes changes to the registry and launch reservations.
// It notifies once when the session count changed or a launch ended, registered
// or not: a waiter for an idle host must see every launch finish.
func (m *Host) updateSessions(fn func()) {
	m.mu.Lock()
	count, launching := len(m.sessions), m.pendingSessions
	fn()
	changed := len(m.sessions) != count || m.pendingSessions < launching
	m.mu.Unlock()
	if changed && m.sessionCountChanged != nil {
		m.sessionCountChanged()
	}
}

func (m *Host) Lookup(sessionID string) *Session {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.sessions[sessionID]
}

// NewSessionID scopes ticket-created IDs to this host's lifetime. A removed
// ID in this namespace stays terminal even after arbitrary session churn.
func (m *Host) NewSessionID() string {
	return m.idPrefix + strings.TrimPrefix(GenerateSessionID(), "mpty-")
}

// LookupForResume distinguishes a terminal ID from one lost on restart.
// Caller-supplied IDs have no epoch prefix, so retain a bounded history for them.
func (m *Host) LookupForResume(id string) (session *Session, terminated bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if session = m.sessions[id]; session != nil || id == "" {
		return session, false
	}
	return nil, strings.HasPrefix(id, m.idPrefix) || slices.Contains(m.terminated[:], id)
}

func (m *Host) List(caller Caller) []proto.ManagedPTYSessionInfo {
	m.mu.Lock()
	snapshot := make([]*Session, 0, len(m.sessions))
	for _, sess := range m.sessions {
		snapshot = append(snapshot, sess)
	}
	m.mu.Unlock()

	out := make([]proto.ManagedPTYSessionInfo, 0, len(snapshot))
	for _, sess := range snapshot {
		if err := sess.authorizeView(caller); err != nil {
			continue
		}
		info, ok := sess.SnapshotInfo()
		if ok {
			out = append(out, info)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAt != out[j].CreatedAt {
			return out[i].CreatedAt < out[j].CreatedAt
		}
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

func (m *Host) Remove(sessionID string, target *Session) {
	m.updateSessions(func() { m.removeSessionLocked(sessionID, target) })
}

func (m *Host) TerminateSession(sessionID string) {
	m.CloseSessionClean(sessionID, nil)
}

func (m *Host) TerminateIfMatch(sessionID string, target *Session) {
	if target == nil {
		return
	}
	m.Remove(sessionID, target)
	target.Terminate()
}

func (m *Host) CloseSessionClean(sessionID string, target *Session) {
	m.closeSession(sessionID, target)
}

func (m *Host) closeSession(sessionID string, target *Session) bool {
	var sess *Session
	m.updateSessions(func() { sess = m.removeSessionLocked(sessionID, target) })
	if sess != nil {
		sess.Terminate()
	}
	return sess != nil
}

func (m *Host) removeSessionLocked(sessionID string, target *Session) *Session {
	sess := m.sessions[sessionID]
	if sess == nil || (target != nil && sess != target) {
		return nil
	}
	delete(m.sessions, sessionID)
	if !strings.HasPrefix(sessionID, m.idPrefix) {
		m.terminated[m.nextTerminated] = sessionID
		m.nextTerminated = (m.nextTerminated + 1) % len(m.terminated)
	}
	sess.mu.Lock()
	if sess.observer != nil {
		sess.observer(proto.PTYSessionInfo{PTYSessionID: sessionID}, true)
		sess.observer = nil
	}
	sess.mu.Unlock()
	return sess
}

func (m *Host) RevokeByGrantOrShare(grantID, shareID string) int {
	var victims []*Session
	m.updateSessions(func() {
		for launch := range m.pendingShares {
			if (grantID != "" && launch.grantID == grantID) || (shareID != "" && launch.shareID == shareID) {
				launch.revoked = true
			}
		}
		for id, sess := range m.sessions {
			if (grantID != "" && sess.grantID == grantID) || (shareID != "" && sess.shareID == shareID) {
				victims = append(victims, m.removeSessionLocked(id, sess))
			}
		}
	})
	for _, s := range victims {
		s.Terminate()
	}
	return len(victims)
}

// ErrHostSealed reports a launch after SealIfSessionsAre sealed the host.
var ErrHostSealed = errors.New("pty host is restarting")

// SealIfSessionsAre seals the host when its sessions are exactly confirmed
// (nil: none) and no launch is in progress, and reports whether it did. A
// sealed host launches nothing, so the caller may restart the process ending
// only confirmed sessions. The decision and the seal are one step under m.mu,
// so no session can start or end between them.
func (m *Host) SealIfSessionsAre(confirmed []string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pendingSessions != 0 || len(m.sessions) != len(confirmed) {
		return false
	}
	seen := make(map[string]struct{}, len(confirmed))
	for _, id := range confirmed {
		if _, live := m.sessions[id]; !live {
			return false
		}
		if _, dup := seen[id]; dup {
			return false
		}
		seen[id] = struct{}{}
	}
	m.sealed = true
	return true
}

// SessionIDs returns the IDs of the registered sessions, sorted.
func (m *Host) SessionIDs() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	ids := make([]string, 0, len(m.sessions))
	for id := range m.sessions {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

func (m *Host) CloseAll() {
	var victims []*Session
	m.updateSessions(func() {
		victims = make([]*Session, 0, len(m.sessions))
		for id, sess := range m.sessions {
			victims = append(victims, m.removeSessionLocked(id, sess))
		}
	})
	for _, s := range victims {
		s.Terminate()
	}
}
