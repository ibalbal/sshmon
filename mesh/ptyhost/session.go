package ptyhost

import (
	"crypto/ed25519"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

type Session struct {
	id                 string
	localOwner         bool
	ownerUserID        string
	shareScope         string // account or grant; host-local sessions omit it
	ownerPub           ed25519.PublicKey
	grantID            string
	shareID            string
	cwd                string
	command            string
	args               []string
	labels             map[string]string
	createdAt          time.Time
	localOnly          bool
	attachmentMetadata any
	manager            *Host

	pty Handle

	// ringCap mirrors len(ring) and is only updated while holding BOTH manager.mu and s.mu.
	ringCap int

	mu            sync.Mutex
	ring          []byte
	ringStart     int
	ringLen       int
	totalBytes    uint64
	spaceCh       chan struct{}
	attachments   map[uint64]*ptyAttachment
	controllerID  uint64
	writeMode     string // proto.PTYWriteModeExclusive | proto.PTYWriteModeShared
	cols          uint16
	rows          uint16
	attachSeq     uint64
	exited        bool
	exitCode      int
	exitDelivered bool
	closed        bool
	detachedAt    time.Time
	detachTimer   *time.Timer
	exitedTimer   *time.Timer
	readLoopDone  chan struct{}
}

func (s *Session) SnapshotInfo() (proto.ManagedPTYSessionInfo, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return proto.ManagedPTYSessionInfo{}, false
	}
	ctrlID, _, ctrlDevice := s.controllerSummaryLocked()
	infos := s.attachmentInfosLocked()
	var createdAt, detachedAt int64
	if !s.createdAt.IsZero() {
		createdAt = s.createdAt.UnixMilli()
	}
	if !s.detachedAt.IsZero() && len(s.attachments) == 0 {
		detachedAt = s.detachedAt.UnixMilli()
	}
	return proto.ManagedPTYSessionInfo{
		SessionID:            s.id,
		OwnerUserID:          s.ownerUserID,
		ShareScope:           s.shareScope,
		GrantID:              s.grantID,
		Cwd:                  s.cwd,
		Command:              s.command,
		Args:                 append([]string(nil), s.args...),
		Labels:               cloneStringMap(s.labels),
		Cols:                 s.cols,
		Rows:                 s.rows,
		RingCapacityBytes:    len(s.ring),
		BaseOffset:           s.baseOffsetLocked(),
		CurrentOffset:        s.totalBytes,
		WriteMode:            s.effectiveWriteModeLocked(),
		ControllerID:         ctrlID,
		ControllerDeviceName: ctrlDevice,
		AttachmentCount:      len(infos),
		Attachments:          infos,
		Exited:               s.exited,
		ExitCode:             s.exitCode,
		CreatedAt:            createdAt,
		DetachedAt:           detachedAt,
	}, true
}

func (s *Session) broadcastLocked() {
	for _, att := range s.attachments {
		att.signalWake()
	}
}

func (s *Session) notifyReaderSpaceLocked() {
	if s.spaceCh != nil {
		close(s.spaceCh)
		s.spaceCh = nil
	}
}

// readPTYLoop reads and buffers output, then reaps the process and publishes its exit.
func (s *Session) readPTYLoop() {
	defer close(s.readLoopDone)
	buf := make([]byte, 16*1024)
	for {
		n, err := s.pty.Read(buf)
		if n > 0 && !s.bufferPTYOutput(buf[:n]) {
			break
		}
		if err != nil {
			break
		}
	}

	code := s.pty.Wait()
	_ = s.pty.Close()

	ttl := defaultPTYExitedTTL
	if s.manager != nil {
		ttl = s.manager.getExitedTTL()
	}

	s.mu.Lock()
	s.exited = true
	s.exitCode = code
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if !s.closed {
		s.exitedTimer = time.AfterFunc(ttl, func() {
			if s.manager != nil {
				s.manager.Remove(s.id, s)
			}
			s.Terminate()
		})
	}
	s.broadcastLocked()
	s.mu.Unlock()
}

// bufferPTYOutput buffers a read for attachments and returns false if it encounters a closed session.
func (s *Session) bufferPTYOutput(remaining []byte) bool {
	for len(remaining) > 0 {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return false
		}
		var ctrl *ptyAttachment
		if s.controllerID != 0 {
			ctrl = s.attachments[s.controllerID]
		}
		if ctrl != nil && len(s.ring) > 0 {
			var unread uint64
			if s.totalBytes > ctrl.cursor {
				unread = s.totalBytes - ctrl.cursor
			}
			if unread >= uint64(len(s.ring)) {
				// Apply POSIX PTY backpressure strictly for the active controller so live
				// controller output bytes and escape sequences are never silently overwritten,
				// while lagging/stalled observer legs never stall readPTYLoop or the child PTY.
				if s.spaceCh == nil {
					s.spaceCh = make(chan struct{})
				}
				waitCh := s.spaceCh
				s.mu.Unlock()
				<-waitCh
				continue
			}
			space := len(s.ring) - int(unread)
			chunk := remaining
			if len(chunk) > space {
				chunk = remaining[:space]
			}
			s.appendRingLocked(chunk)
			s.broadcastLocked()
			s.mu.Unlock()
			remaining = remaining[len(chunk):]
			continue
		}
		// Detached or observer-only: overwrite ring buffer freely so a detached shell or
		// stalled observer never stalls readPTYLoop.
		s.appendRingLocked(remaining)
		s.broadcastLocked()
		s.mu.Unlock()
		remaining = nil
	}
	return true
}

func (s *Session) Terminate() {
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
	victims := make([]*ptyAttachment, 0, len(s.attachments))
	for id, att := range s.attachments {
		if att != nil {
			att.streamCancelled = true
		}
		victims = append(victims, att)
		delete(s.attachments, id)
	}
	s.controllerID = 0
	s.broadcastLocked()
	s.notifyReaderSpaceLocked()
	s.mu.Unlock()

	for _, att := range victims {
		if att == nil {
			continue
		}
		closePTYAttachmentStreamClean(att.stream, nil, false)
		if att.cancel != nil {
			att.cancel()
		}
	}
	s.pty.Terminate()
	_ = s.pty.Close()
	_ = s.pty.Wait()
}

func (s *Session) armDetachTimerLocked(detachedGen uint64, ttl time.Duration) {
	if s.detachTimer != nil {
		s.detachTimer.Stop()
		s.detachTimer = nil
	}
	if ttl <= 0 {
		ttl = defaultPTYDetachedTTL
	}
	s.detachTimer = time.AfterFunc(ttl, func() {
		mgr := s.manager
		if mgr == nil {
			return
		}
		var stillDetached bool
		mgr.updateSessions(func() {
			s.mu.Lock()
			stillDetached = mgr.sessions[s.id] == s &&
				len(s.attachments) == 0 &&
				s.attachSeq == detachedGen &&
				!s.closed
			if stillDetached {
				mgr.removeSessionLocked(s.id, s)
			}
			s.mu.Unlock()
		})
		if stillDetached {
			s.Terminate()
		}
	})
}

// ID returns the session identifier.
func (s *Session) ID() string { return s.id }

// AttachmentMetadata returns the value installed at creation by the hosting service.
func (s *Session) AttachmentMetadata() any { return s.attachmentMetadata }

// Done closes after the process has been reaped and its exit recorded.
func (s *Session) Done() <-chan struct{} { return s.readLoopDone }

// WaitExit returns the reaped process's exit code.
func (s *Session) WaitExit() int {
	<-s.Done()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.exitCode
}
