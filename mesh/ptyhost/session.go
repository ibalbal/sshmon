package ptyhost

import (
	"sync"
	"time"

	"sshmon/mesh/proto"
)

type Session struct {
	shellGeneration uint64
	id              string
	hostUserID      string
	ownerUserID     string
	shareScope      string // account or grant; host-local sessions omit it

	grantID                    string
	shareID                    string
	cwd                        string
	command                    string
	args                       []string
	labels                     map[string]string
	createdAt                  time.Time
	baseName, name, serverID   string
	nameIsDefault              bool
	opener                     proto.PTYSessionOpener
	route                      proto.RouteInfo
	lastActivityAt             time.Time
	observer                   func(proto.PTYSessionInfo, bool)
	attachmentMetadata         any
	manager                    *Host
	closeVerdictTTL, exitedTTL time.Duration

	pty Handle

	// ringCap mirrors len(ring) and is only updated while holding BOTH manager.mu and s.mu.
	ringCap int

	mu sync.Mutex
	// sizeMu serializes a PTY size ioctl with the record of the size that ioctl
	// applied. The ioctl is the one external call taken inside sizeMu: it must
	// not acquire s.mu and must not call CommitSize. Never acquire sizeMu while
	// holding s.mu. Without it, two proposers can apply one size and publish another.
	sizeMu               sync.Mutex
	ring                 []byte
	ringStart            int
	ringLen              int
	totalBytes           uint64
	genBounds            []outputGenBound
	genBoundHead         int
	sizeBounds           []outputSizeBound
	sizeBoundHead        int
	sizeIntentSeq        uint64
	sizeCommitSeq        uint64
	afterRead            func(uint64)
	spaceCh              chan struct{}
	attachments          map[uint64]*ptyAttachment
	controllerID         uint64
	controllerLease      string
	controllerLeaseOwner callerLeaseOwner
	closeStates          map[logicalAttachKey]*logicalCloseState
	writeMode            string // proto.PTYWriteModeExclusive | proto.PTYWriteModeShared
	cols                 uint16
	rows                 uint16
	attachSeq            uint64
	exited               bool
	exitCode             int

	closing      bool
	closed       bool
	detachedAt   time.Time
	shareTimer   timer
	exitedTimer  timer
	readLoopDone chan struct{}
}

func (s *Session) SnapshotInfo() (proto.ManagedPTYSessionInfo, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.closing {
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
	genReader, hasGenReader := s.pty.(GenerationReader)
	for {
		var n int
		var gen uint64
		var err error
		if hasGenReader {
			n, gen, err = genReader.ReadGeneration(buf)
		} else {
			n, err = s.pty.Read(buf)
			if n > 0 {
				s.mu.Lock()
				gen = s.shellGeneration
				s.mu.Unlock()
			}
		}
		if n > 0 {
			s.mu.Lock()
			hook := s.afterRead
			s.mu.Unlock()
			if hook != nil {
				hook(gen)
			}
			if !s.bufferPTYOutputGen(buf[:n], gen) {
				break
			}
		}
		if err != nil {
			break
		}
	}

	code := s.pty.Wait()

	// Mark exited before closing the handle so any concurrent Resize/RefreshSize
	// that fails because Close() tore down the fd/pipe is guaranteed to observe
	// s.exited == true under s.mu instead of treating natural exit as a live error.
	s.mu.Lock()
	s.exited = true
	s.exitCode = code
	s.mu.Unlock()

	_ = s.pty.Close()

	s.mu.Lock()
	if !s.closed && !s.closing && s.manager != nil {
		s.publishLocked()
		ttl := s.exitedTTL
		if ttl <= 0 {
			ttl = defaultPTYExitedTTL
		}
		s.exitedTimer = s.manager.afterFunc(ttl, func() {
			s.manager.CloseSessionClean(s.id, s)
		})
	}
	s.broadcastLocked()
	s.mu.Unlock()
}

// bufferPTYOutputGen buffers a read tagged with its producing generation and
// returns false if it encounters a closed session.
func (s *Session) bufferPTYOutputGen(remaining []byte, gen uint64) bool {
	for len(remaining) > 0 {
		s.mu.Lock()
		if s.closed || s.closing {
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
			s.appendRingLockedGen(chunk, gen)
			s.broadcastLocked()
			s.mu.Unlock()
			remaining = remaining[len(chunk):]
			continue
		}
		// Detached or observer-only: overwrite ring buffer freely so a detached shell or
		// stalled observer never stalls readPTYLoop.
		s.appendRingLockedGen(remaining, gen)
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
	reaped := s.exited
	alreadyClosing := s.closing
	s.closed = true
	s.closing = true
	if s.shareTimer != nil {
		s.shareTimer.Stop()
		s.shareTimer = nil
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
	s.clearControllerLeaseLocked()
	s.closeStates = nil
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
	// A retained exit record no longer owns the process group. Its PID
	// may have been reused by the time the history timer fires.
	if !reaped {
		s.pty.Terminate()
		_ = s.pty.Close()
		if alreadyClosing {
			<-s.readLoopDone
		} else {
			s.pty.Wait()
		}
	}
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

// IsClosing reports whether an accepted client close request is terminating this session.
func (s *Session) IsClosing() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.closing
}
