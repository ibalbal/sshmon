package ptyhost

import (
	"crypto/ed25519"
	"fmt"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

type CreateOptions struct {
	Cols               uint16
	Rows               uint16
	Spec               LaunchSpec
	AttachMode         string
	WriteMode          string
	Labels             map[string]string
	RingCapacityBytes  int
	StartDetachedTTL   bool
	LocalOnly          bool
	AttachmentMetadata any // Immutable, in-process metadata for the attaching service.
}

func (m *Host) getOrCreateSimple(
	sessionID string,
	callerPub ed25519.PublicKey,
	grantID, shareID string,
	cols, rows uint16,
	termEnv string,
) (*Session, bool, error) {
	return m.GetOrCreate(sessionID, Caller{
		Pub:     callerPub,
		GrantID: grantID,
		ShareID: shareID,
		IsGuest: grantID != "",
	}, CreateOptions{
		Cols: cols,
		Rows: rows,
		Spec: LaunchSpec{Term: termEnv},
	})
}

// GetOrCreate returns the live session sessionID (reused=true) or launches a new one. Steps:
// normalize options → reuse a live session → validate launch spec → reserve budget →
// start the process → publish (losing a creation race reuses the winner).
func (m *Host) GetOrCreate(
	sessionID string,
	caller Caller,
	opts CreateOptions,
) (*Session, bool, error) {
	caller.UserID = strings.TrimSpace(caller.UserID)
	caller.GrantID = strings.TrimSpace(caller.GrantID)
	caller.ShareID = strings.TrimSpace(caller.ShareID)
	if caller.GrantExpiresAt > 0 && time.Now().Unix() >= caller.GrantExpiresAt {
		return nil, false, callerDeniedError("grantTicket expired")
	}
	opts, err := normalizeCreateOptions(opts)
	if err != nil {
		return nil, false, err
	}

	if sess, reused, err, done := m.reuseForCreate(sessionID, caller, opts.AttachMode); done {
		return sess, reused, err
	}

	cleanSpec, _, err := validatePTYLaunchSpec(opts.Spec)
	if err != nil {
		return nil, false, err
	}
	cleanLabels := sanitizePTYLabels(opts.Labels)

	res, live, err := m.reserveSlot(sessionID, caller, opts.RingCapacityBytes, cleanLabels)
	if err != nil {
		return nil, false, err
	}
	if live != nil {
		if err := live.AuthorizeCaller(caller); err != nil {
			return nil, false, err
		}
		return liveCreateResult(live, sessionID, opts.AttachMode)
	}
	released := false
	defer func() {
		if !released {
			m.mu.Lock()
			m.releasePendingLocked(res)
			m.mu.Unlock()
		}
	}()

	starter := res.starter
	if starter == nil {
		starter = StartWithSpec
	}
	ptyH, err := starter(opts.Cols, opts.Rows, cleanSpec)
	if err != nil {
		return nil, false, fmt.Errorf("start pty: %w", err)
	}
	now := time.Now()
	sess := m.newSession(sessionID, caller, cleanSpec, cleanLabels, ptyH, res.ringCap, opts.WriteMode, opts.Cols, opts.Rows, now)
	sess.localOnly, sess.attachmentMetadata = opts.LocalOnly, opts.AttachmentMetadata

	m.mu.Lock()
	m.releasePendingLocked(res)
	released = true
	if raceExisting, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		ptyH.Terminate()
		_ = ptyH.Close()
		_ = ptyH.Wait()
		if err := raceExisting.AuthorizeCaller(caller); err != nil {
			return nil, false, err
		}
		return liveCreateResult(raceExisting, sessionID, opts.AttachMode)
	}
	m.registerSessionLocked(sess, opts.StartDetachedTTL)
	m.mu.Unlock()

	go sess.readPTYLoop()
	return sess, false, nil
}

// normalizeCreateOptions validates the modes and supplies default terminal dimensions.
func normalizeCreateOptions(opts CreateOptions) (CreateOptions, error) {
	var err error
	opts.AttachMode, err = NormalizeAttachMode(opts.AttachMode)
	if err != nil {
		return CreateOptions{}, err
	}
	opts.WriteMode, err = normalizePTYWriteMode(opts.WriteMode)
	if err != nil {
		return CreateOptions{}, err
	}
	if opts.Cols == 0 {
		opts.Cols = 80
	}
	if opts.Rows == 0 {
		opts.Rows = 24
	}
	return opts, nil
}

// registerSessionLocked arms the initial detach timer if needed, then publishes the session.
func (m *Host) registerSessionLocked(sess *Session, startDetachedTTL bool) {
	if startDetachedTTL {
		ttl := m.detachedTTL
		if ttl <= 0 {
			ttl = defaultPTYDetachedTTL
		}
		sess.mu.Lock()
		sess.detachedAt = sess.createdAt
		sess.armDetachTimerLocked(0, ttl)
		sess.mu.Unlock()
	}
	m.sessions[sess.id] = sess
}

// liveCreateResult is GetOrCreate's answer when sessionID is already live.
func liveCreateResult(existing *Session, sessionID, attachMode string) (*Session, bool, error) {
	if attachMode == proto.PTYAttachCreate {
		return nil, false, fmt.Errorf("pty session %q already exists", sessionID)
	}
	return existing, true, nil
}

func (s *Session) isClosed() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.closed
}

// reuseForCreate resolves sessionID against live sessions before anything is launched.
// done=false means the caller must create the session; a closed entry is dropped first.
func (m *Host) reuseForCreate(sessionID string, caller Caller, attachMode string) (sess *Session, reused bool, err error, done bool) {
	m.mu.Lock()
	if existing, ok := m.sessions[sessionID]; ok {
		m.mu.Unlock()
		if err := existing.AuthorizeCaller(caller); err != nil {
			return nil, false, err, true
		}
		if !existing.isClosed() {
			sess, reused, err = liveCreateResult(existing, sessionID, attachMode)
			return sess, reused, err, true
		}
		// Previously closed session; fall through to recreate under lock.
		m.mu.Lock()
		if cur, stillThere := m.sessions[sessionID]; stillThere && cur == existing {
			delete(m.sessions, sessionID)
		}
	}
	m.mu.Unlock()
	if attachMode == proto.PTYAttachObserve {
		return nil, false, fmt.Errorf("pty session %q does not exist", sessionID), true
	}
	return nil, false, nil, false
}

// reserveSlot re-checks sessionID (returning a live session if one appeared) and otherwise
// reserves a session slot and ring bytes against the global and per-grant budgets.
func (m *Host) reserveSlot(sessionID string, caller Caller, requestedRing int, labels map[string]string) (reservation, *Session, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if existing, ok := m.sessions[sessionID]; ok {
		if !existing.isClosed() {
			return reservation{}, existing, nil
		}
		delete(m.sessions, sessionID)
	}
	ringCap := resolvePTYRingCapacity(requestedRing, labels, m.ringCap)
	if err := m.checkBudgetLocked(caller, ringCap); err != nil {
		return reservation{}, nil, err
	}
	res := reservation{grantID: caller.GrantID, ringCap: ringCap, starter: m.startFn}
	m.addPendingLocked(res)
	return res, nil, nil
}

func (m *Host) newSession(
	sessionID string,
	caller Caller,
	spec LaunchSpec,
	labels map[string]string,
	ptyH Handle,
	ringCap int,
	writeMode string,
	cols, rows uint16,
	now time.Time,
) *Session {
	ownerCopy := make([]byte, len(caller.Pub))
	copy(ownerCopy, caller.Pub)

	shareScope := proto.PTYShareScopePubKey
	if caller.GrantID != "" || caller.IsGuest {
		shareScope = proto.PTYShareScopeGrant
	} else if caller.UserID != "" {
		shareScope = proto.PTYShareScopeAccount
	}
	return &Session{
		id:           sessionID,
		localOwner:   caller.Local && caller.UserID == "" && len(ownerCopy) == 0,
		ownerUserID:  caller.UserID,
		shareScope:   shareScope,
		ownerPub:     ed25519.PublicKey(ownerCopy),
		grantID:      caller.GrantID,
		shareID:      caller.ShareID,
		cwd:          spec.Cwd,
		command:      spec.Command,
		args:         append([]string(nil), spec.Args...),
		labels:       labels,
		createdAt:    now,
		manager:      m,
		pty:          ptyH,
		ringCap:      ringCap,
		ring:         make([]byte, ringCap),
		attachments:  make(map[uint64]*ptyAttachment),
		writeMode:    writeMode,
		cols:         cols,
		rows:         rows,
		readLoopDone: make(chan struct{}),
	}
}
