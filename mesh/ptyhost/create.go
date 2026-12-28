package ptyhost

import (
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
	Name, ServerID     string
	Route              proto.RouteInfo
	Starter            StartFunc
	AttachmentMetadata any // Immutable, in-process metadata for the attaching service.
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
	if err := caller.validateIdentity(m.now()); err != nil {
		return nil, false, err
	}
	opts, err := normalizeCreateOptions(opts)
	if err != nil {
		return nil, false, err
	}
	if caller.IsGuest && opts.WriteMode == proto.PTYWriteModeShared {
		return nil, false, callerDeniedError("shared writeMode is not permitted on guest-shared sessions")
	}

	if sess, reused, err, done := m.reuseForCreate(sessionID, caller, opts.AttachMode); done {
		return sess, reused, err
	}

	cleanSpec, _, err := validatePTYLaunchSpec(opts.Spec)
	if err != nil {
		return nil, false, err
	}
	if err := ValidateLabels(opts.Labels); err != nil {
		return nil, false, err
	}
	cleanLabels := cloneStringMap(opts.Labels)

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
			m.updateSessions(func() { m.releasePendingLocked(res) })
		}
	}()

	starter := opts.Starter
	if starter == nil {
		starter = res.starter
	}
	if starter == nil {
		starter = StartWithSpec
	}
	cols, rows := opts.Cols, opts.Rows
	ptyH, err := starter(cols, rows, cleanSpec)
	if err != nil {
		return nil, false, fmt.Errorf("start pty: %w", err)
	}
	// Start already applied a size. Learn it before the read loop so the
	// initial bound matches the process, including ConPTY clamping or an SSH
	// handshake resize. Later changes go through CommitSize.
	cols, rows = appliedHandleSize(ptyH, cols, rows)
	now := m.now()
	sess := m.newSession(sessionID, caller, cleanSpec, cleanLabels, ptyH, res.ringCap, opts.WriteMode, cols, rows, now)
	sess.initInfo(caller, opts)

	var raceExisting *Session
	m.updateSessions(func() {
		m.releasePendingLocked(res)
		released = true
		if res.share != nil && (res.share.revoked || caller.expired(m.now())) {
			err = callerDeniedError("PTY share expired or revoked during launch")
			return
		}
		raceExisting = m.sessions[sessionID]
		if raceExisting == nil {
			m.registerSessionLocked(sess)
		}
	})
	if err != nil || raceExisting != nil {
		ptyH.Terminate()
		_ = ptyH.Close()
		ptyH.Wait()
		if err != nil {
			return nil, false, err
		}
		if err := raceExisting.AuthorizeCaller(caller); err != nil {
			return nil, false, err
		}
		return liveCreateResult(raceExisting, sessionID, opts.AttachMode)
	}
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
	if opts.Cols < 2 {
		opts.Cols = 80
	}
	if opts.Rows < 1 {
		opts.Rows = 24
	}
	return opts, nil
}

func (m *Host) registerSessionLocked(sess *Session) {
	sess.shellGeneration = 1
	sess.name = m.defaultNameLocked(sess)
	sess.nameIsDefault = true
	sess.detachedAt = sess.createdAt
	sess.observer = m.observer
	m.sessions[sess.id] = sess
	sess.scheduleShareEndLocked()
	sess.publishLocked()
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
	return s.closed || s.closing
}

// reuseForCreate resolves sessionID against live sessions before anything is launched.
// done=false means the caller must create the session; a closed entry is dropped first.
func (m *Host) reuseForCreate(sessionID string, caller Caller, attachMode string) (sess *Session, reused bool, err error, done bool) {
	if existing := m.Lookup(sessionID); existing != nil {
		if err := existing.AuthorizeCaller(caller); err != nil {
			return nil, false, err, true
		}
		if !existing.isClosed() {
			sess, reused, err = liveCreateResult(existing, sessionID, attachMode)
			return sess, reused, err, true
		}
		m.Remove(sessionID, existing)
	}
	if attachMode == proto.PTYAttachObserve {
		return nil, false, fmt.Errorf("pty session %q does not exist", sessionID), true
	}
	return nil, false, nil, false
}

// reserveSlot re-checks sessionID (returning a live session if one appeared) and otherwise
// reserves a session slot and ring bytes against the global and per-grant budgets.
func (m *Host) reserveSlot(sessionID string, caller Caller, requestedRing int, labels map[string]string) (reservation, *Session, error) {
	var res reservation
	var live *Session
	var err error
	m.updateSessions(func() {
		if m.sealed {
			err = ErrHostSealed
			return
		}
		if existing := m.sessions[sessionID]; existing != nil {
			if !existing.isClosed() {
				live = existing
				return
			}
			m.removeSessionLocked(sessionID, existing)
		}
		ringCap := resolvePTYRingCapacity(requestedRing, labels, m.ringCap)
		if err = m.checkBudgetLocked(caller, ringCap); err != nil {
			return
		}
		res = reservation{grantID: caller.GrantID, ringCap: ringCap, starter: m.startFn}
		if caller.IsGuest {
			res.share = &shareLaunch{grantID: caller.GrantID, shareID: caller.ShareID}
		}
		m.addPendingLocked(res)
	})
	return res, live, err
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

	shareScope := ""
	if caller.IsGuest {
		shareScope = proto.PTYShareScopeGrant
		writeMode = proto.PTYWriteModeExclusive
	} else if caller.UserID != "" {
		shareScope = proto.PTYShareScopeAccount
	}
	sess := &Session{
		id:              sessionID,
		ownerUserID:     caller.UserID,
		shareScope:      shareScope,
		grantID:         caller.GrantID,
		shareID:         caller.ShareID,
		cwd:             spec.Cwd,
		command:         spec.Command,
		args:            append([]string(nil), spec.Args...),
		labels:          labels,
		createdAt:       now,
		manager:         m,
		closeVerdictTTL: m.closeVerdictTTL,
		exitedTTL:       m.exitedTTL,
		pty:             ptyH,
		ringCap:         ringCap,
		ring:            make([]byte, ringCap),
		attachments:     make(map[uint64]*ptyAttachment),
		writeMode:       writeMode,
		cols:            cols,
		rows:            rows,
		readLoopDone:    make(chan struct{}),
	}
	if cols >= 2 && rows >= 1 {
		sess.sizeBounds = []outputSizeBound{{offset: 0, cols: cols, rows: rows}}
	}
	return sess
}
