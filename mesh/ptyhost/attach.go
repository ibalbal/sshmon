package ptyhost

import (
	"context"
	"crypto/ed25519"
	"errors"
	"io"
	"strings"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// ErrClientInstanceIDRequired indicates a missing attachment identity.
var ErrClientInstanceIDRequired = errors.New("clientInstanceId is required")

// ErrSessionClosed indicates that an attachment lost a race with session teardown.
var ErrSessionClosed = errors.New("pty session has been closed")

// ErrResumeOffsetUnavailable indicates a requested offset beyond the output end.
var ErrResumeOffsetUnavailable = errors.New("pty resume offset is outside available output")

// ErrInvalidAckedShellGeneration indicates a reattach request claimed an invalid confirmed generation.
var ErrInvalidAckedShellGeneration = errors.New("pty ackedShellGeneration is invalid for this session")

// AttachmentHooks connects the shared PTY pump to its transport's handshake and
// session lifecycle.
type AttachmentHooks struct {
	Open              func(proto.StreamOpenResponse) error
	Output            func()
	WriteExit         func(*frame.Writer, int) error // Defaults to PTYFrameExit.
	AdminClose        func() bool
	ExactResumeOffset bool
}

// closePTYAttachmentStreamClean unblocks both halves of an AbortableStream without
// resetting the send side (preserving clean FIN after PTYFrameExit), then closes it.
func closePTYAttachmentStreamClean(stream io.ReadWriteCloser, outDone <-chan struct{}, alreadyCancelled bool) {
	if stream == nil {
		return
	}
	if as, ok := stream.(AbortableStream); ok && !alreadyCancelled {
		abortClean(as, outDone)
	}
	_ = stream.Close()
}

func (s *Session) Attach(
	ctx context.Context,
	bs io.ReadWriteCloser,
	req proto.StreamOpenRequest,
	routeKind proto.RouteKind,
	resumed bool,
) {
	s.AttachWithCaller(ctx, bs, Caller{
		ClientInstanceID: strings.TrimSpace(req.ClientInstanceID),
		DeviceName:       strings.TrimSpace(req.DeviceName),
	}, req, routeKind, resumed)
}

// AttachWithCaller serves one client attachment on bs until it detaches, the session closes, or
// ctx ends. Steps: validate mode → openAttachment (under s.mu) → kick the replaced leg → send the
// open response → serveAttachment (input reader + output pump) → teardown.
func (s *Session) AttachWithCaller(
	ctx context.Context,
	bs io.ReadWriteCloser,
	caller Caller,
	req proto.StreamOpenRequest,
	routeKind proto.RouteKind,
	resumed bool,
) {
	_, _ = s.AttachStream(ctx, bs, caller, req, resumed, AttachmentHooks{
		Open: func(resp proto.StreamOpenResponse) error {
			resp.RouteKind = routeKind
			return frame.WriteJSONLine(bs, resp)
		},
	})
}

// AttachStream serves an already authorized caller. The handshake is performed
// before any PTY frames are written. The result carries a process exit code
// only when the final message was delivered.
func (s *Session) AttachStream(
	ctx context.Context,
	stream io.ReadWriteCloser,
	caller Caller,
	req proto.StreamOpenRequest,
	resumed bool,
	hooks AttachmentHooks,
) (*int, error) {
	if strings.TrimSpace(req.ClientInstanceID) == "" {
		return nil, rejectAttach(stream, hooks.Open, ErrClientInstanceIDRequired)
	}
	attachMode, modeErr := NormalizeAttachMode(req.AttachMode)
	if modeErr != nil {
		return nil, rejectAttach(stream, hooks.Open, modeErr)
	}

	attachCtx, cancelAttach := context.WithCancelCause(ctx)
	defer cancelAttach(nil)

	if resumed && caller.IsGuest {
		s.UpdateShare(caller.ShareLabel, caller.shareDeadline())
	}

	open, err := s.openAttachmentWithSize(caller, req, attachMode, resumed, func() { cancelAttach(nil) }, stream, hooks.ExactResumeOffset)
	if err != nil {
		return nil, rejectAttach(stream, hooks.Open, err)
	}
	myAttach := open.att

	// Kick only the replaced hot-migration leg so concurrent devices stay attached.
	if open.prevLeg != nil {
		if open.prevLeg.cancel != nil {
			open.prevLeg.cancel()
		}
		closePTYAttachmentStreamClean(open.prevLeg.stream, nil, false)
	}

	resp := proto.StreamOpenResponse{
		OK:                   true,
		Resumed:              resumed,
		ShellGeneration:      open.shellGeneration,
		BaseOffset:           open.respBaseOffset,
		CurrentOffset:        open.currentOffset,
		AttachmentID:         myAttach.gen,
		Role:                 open.role,
		WriteMode:            open.writeMode,
		ControllerDeviceName: open.ctrlDevice,
		ControlLease:         open.controlLease,
		AccessScope:          open.accessScope,
		RingCapacityBytes:    open.ringCap,
	}
	if hooks.Open != nil {
		if err := hooks.Open(resp); err != nil {
			s.finishAttachment(myAttach, hooks.AdminClose)
			_ = stream.Close()
			return nil, err
		}
	}

	return s.serveAttachment(attachCtx, cancelAttach, stream, myAttach, open.cursor, hooks)
}

type attachRuntimeError struct{ err error }

func (e attachRuntimeError) Error() string { return e.err.Error() }
func (e attachRuntimeError) Unwrap() error { return e.err }

// openAttachmentWithSize serializes attachment role assignment with any initial
// controller size commit under s.sizeMu (the same boundary used by
// claim_control and CommitSize). Because every controller-granting path holds
// s.sizeMu, a non-resumed attach that commits its size is guaranteed to be
// assigned controller when openAttachmentLocked completes.
func (s *Session) openAttachmentWithSize(
	caller Caller,
	req proto.StreamOpenRequest,
	attachMode string,
	resumed bool,
	cancelAttach context.CancelFunc,
	bs io.ReadWriteCloser,
	exactResumeOffset bool,
) (attachOpen, error) {
	prep := prepareAttachInput(caller, req, s.now())

	s.sizeMu.Lock()
	defer s.sizeMu.Unlock()

	s.mu.Lock()
	if err := s.validateAttachOpenLocked(req, resumed, exactResumeOffset); err != nil {
		s.mu.Unlock()
		return attachOpen{}, err
	}
	needResize := !resumed && !s.exited && req.Cols >= 2 && req.Rows >= 1 && s.freshAttachWillBeControllerLocked(attachMode)
	if !needResize {
		open := s.openAttachmentLocked(prep, caller, req, attachMode, resumed, cancelAttach, bs)
		s.mu.Unlock()
		return open, nil
	}
	s.mu.Unlock()

	applyErr := s.applyAndRecordSizeLocked(req.Cols, req.Rows, false)

	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.validateAttachOpenLocked(req, resumed, exactResumeOffset); err != nil {
		return attachOpen{}, err
	}
	// A concurrent natural exit preserves buffered output and the exit record
	// rather than rejecting the attach; only live failures abort open.
	if applyErr != nil && !errors.Is(applyErr, ErrPTYSizeDeferred) && !s.exited {
		if errors.Is(applyErr, ErrSessionClosed) {
			return attachOpen{}, applyErr
		}
		return attachOpen{}, attachRuntimeError{err: applyErr}
	}
	return s.openAttachmentLocked(prep, caller, req, attachMode, resumed, cancelAttach, bs), nil
}

func rejectAttach(stream io.ReadWriteCloser, handshake func(proto.StreamOpenResponse) error, err error) error {
	var runtimeErr attachRuntimeError
	if errors.As(err, &runtimeErr) {
		err = runtimeErr.err
		if handshake != nil {
			_ = handshake(proto.StreamOpenResponse{Error: err.Error()})
		}
		_ = stream.Close()
		return err
	}
	if handshake != nil {
		code := proto.StreamOpenInvalidRequest
		if errors.Is(err, ErrSessionClosed) {
			code = proto.StreamOpenSessionTerminated
		}
		_ = handshake(proto.StreamOpenResponse{Error: err.Error(), ErrorCode: code})
	}
	_ = stream.Close()
	return err
}

// attachOpen is the state captured under s.mu when an attachment is registered.
type attachOpen struct {
	att             *ptyAttachment
	prevLeg         *ptyAttachment
	cursor          uint64
	respBaseOffset  uint64
	currentOffset   uint64
	shellGeneration uint64

	role         string
	writeMode    string
	ctrlDevice   string
	controlLease string
	accessScope  proto.PTYAccessScope
	ringCap      int
}

type attachInput struct {
	nodeID       string
	clientInstID string
	deviceName   string
	pubCopy      ed25519.PublicKey
	now          time.Time
	leaseOwner   callerLeaseOwner
	logicalKey   logicalAttachKey
}

func prepareAttachInput(caller Caller, req proto.StreamOpenRequest, now time.Time) attachInput {
	nodeID := strings.TrimSpace(caller.NodeID)
	clientInstID := strings.TrimSpace(req.ClientInstanceID)
	deviceName := firstNonEmptyString(req.DeviceName, caller.DeviceName, nodeID)
	var pubCopy ed25519.PublicKey
	if len(caller.Pub) > 0 {
		pubCopy = make(ed25519.PublicKey, len(caller.Pub))
		copy(pubCopy, caller.Pub)
	}
	return attachInput{
		nodeID:       nodeID,
		clientInstID: clientInstID,
		deviceName:   deviceName,
		pubCopy:      pubCopy,
		now:          now,
		leaseOwner:   callerIdentityKey(caller),
		logicalKey:   logicalAttachKeyFor(caller, clientInstID),
	}
}

func (s *Session) validateAttachOpenLocked(req proto.StreamOpenRequest, resumed, exactResumeOffset bool) error {
	if s.closed || s.closing {
		return ErrSessionClosed
	}
	if resumed && exactResumeOffset && req.ResumeOffset > s.totalBytes {
		return ErrResumeOffsetUnavailable
	}
	if req.AckedShellGeneration > 0 && (!resumed || req.AckedShellGeneration > s.shellGeneration) {
		return ErrInvalidAckedShellGeneration
	}
	return nil
}

// openAttachmentLocked replaces the previous leg, assigns the role and replay
// cursor, registers the attachment, and wakes the session. Caller must hold s.mu.
func (s *Session) openAttachmentLocked(
	prep attachInput,
	caller Caller,
	req proto.StreamOpenRequest,
	attachMode string,
	resumed bool,
	cancelAttach context.CancelFunc,
	bs io.ReadWriteCloser,
) attachOpen {
	if s.attachments == nil {
		s.attachments = make(map[uint64]*ptyAttachment)
	}
	if s.writeMode == "" {
		s.writeMode = proto.PTYWriteModeExclusive
	}
	s.pruneCloseStatesLocked(prep.now)

	prevLeg := s.takeReplacedLegLocked(prep.nodeID, prep.clientInstID, prep.pubCopy)
	s.attachSeq++
	gen := s.attachSeq
	role, controlLease, demotedPrev := s.assignRoleLocked(attachMode, resumed, caller, prep.leaseOwner, req.ControlLease, prevLeg, gen)
	cursor, respBaseOffset, currentOffset := s.replayCursorLocked(req.ResumeOffset, resumed)
	alreadyExited := s.exited

	ackedShellGen := s.shellGeneration
	if req.AckedShellGeneration > 0 {
		ackedShellGen = req.AckedShellGeneration
	} else if prevLeg != nil && prevLeg.ackedShellGen < ackedShellGen {
		ackedShellGen = prevLeg.ackedShellGen
	}

	var pendingCloseDenied *proto.PTYCloseDeniedPayload
	if st := s.closeStates[prep.logicalKey]; st != nil && st.active != nil {
		pendingCloseDenied = &proto.PTYCloseDeniedPayload{
			Type:      proto.PTYControlCloseDenied,
			RequestID: st.active.requestID,
			Reason:    st.active.reason,
		}
	}

	myAttach := &ptyAttachment{
		gen:                gen,
		logicalKey:         prep.logicalKey,
		leaseOwner:         prep.leaseOwner,
		shellGeneration:    s.shellGeneration,
		ackedShellGen:      ackedShellGen,
		pub:                prep.pubCopy,
		nodeID:             prep.nodeID,
		clientInstanceID:   prep.clientInstID,
		deviceName:         prep.deviceName,
		role:               role,
		cols:               req.Cols,
		rows:               req.Rows,
		lastActiveAt:       prep.now,
		cancel:             cancelAttach,
		stream:             bs,
		cursor:             cursor,
		wakeCh:             make(chan struct{}, 1),
		pendingCloseDenied: pendingCloseDenied,
	}
	s.attachments[gen] = myAttach
	if resumed && !alreadyExited && role == proto.PTYRoleController {
		myAttach.refreshPending = true
		myAttach.refreshOffset = currentOffset
		myAttach.refreshSizeSeq = s.sizeIntentSeq
	}
	s.detachedAt = time.Time{}

	_, _, ctrlDevice := s.controllerSummaryLocked()
	open := attachOpen{
		att: myAttach, prevLeg: prevLeg,
		shellGeneration: s.shellGeneration,
		cursor:          cursor, respBaseOffset: respBaseOffset, currentOffset: currentOffset,

		role:         role,
		writeMode:    s.effectiveWriteModeLocked(),
		ctrlDevice:   ctrlDevice,
		controlLease: controlLease,
		accessScope:  s.callerAccessScopeLocked(caller),
		ringCap:      len(s.ring),
	}
	s.finishAttachmentOpenLocked(myAttach, demotedPrev)
	s.publishLocked()
	return open
}

// finishAttachmentOpenLocked notifies the session and its attachments.
// The authoritative size is committed by CommitSize, outside this lock.
func (s *Session) finishAttachmentOpenLocked(a *ptyAttachment, demotedPrev bool) {
	if len(s.attachments) > 1 || demotedPrev {
		s.enqueuePresenceUpdateLocked()
	}
	s.broadcastLocked()
	s.notifyReaderSpaceLocked()
}

// serveAttachment runs the inbound reader and the outbound pump for a, then tears it down once
// attachCtx ends.
func (s *Session) serveAttachment(
	attachCtx context.Context,
	cancelAttach context.CancelCauseFunc,
	bs io.ReadWriteCloser,
	a *ptyAttachment,
	cursor uint64,
	hooks AttachmentHooks,
) (*int, error) {
	// Inbound client frames -> PTY master / control arbitration.
	// All outbound writes are delegated to runAttachmentPump so a stalled outbound stream
	// never blocks inbound detach, close, or control arbitration frames.
	inDone := make(chan struct{})
	go func() {
		defer close(inDone)
		err := s.readAttachmentInput(bs, a)
		// The hosted transport owns its terminal write. Native peer streams
		// must deliver the protocol error through the sole outbound pump.
		if err == ErrCloseVerdictCapacity && hooks.WriteExit == nil {
			s.mu.Lock()
			a.closeCapacityFailed = true
			a.signalWake()
			s.mu.Unlock()
			return
		}
		cancelAttach(err)
	}()

	// Dedicated per-attachment bounded outbound pump goroutine driven from the shared ring buffer.
	// Close outDone before cancelling so teardown observes outDone already
	// closed on normal exit and sends a clean FIN without setting
	// an expired write deadline.
	fw := frame.NewWriter(bs)
	outDone := make(chan struct{})
	var exitCode *int
	go func() {
		var err error
		exitCode, err = s.runAttachmentPump(attachCtx, a, fw, cursor, hooks)
		close(outDone)
		cancelAttach(err)
	}()

	<-attachCtx.Done()
	s.finishAttachment(a, hooks.AdminClose)
	s.mu.Lock()
	alreadyCancelled := a.streamCancelled
	a.streamCancelled = true
	s.mu.Unlock()
	closePTYAttachmentStreamClean(bs, outDone, alreadyCancelled)
	<-outDone
	<-inDone
	err := context.Cause(attachCtx)
	if errors.Is(err, context.Canceled) || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		err = nil
	}
	return exitCode, err
}

func (s *Session) finishAttachment(a *ptyAttachment, adminClose func() bool) {
	if adminClose != nil && adminClose() {
		s.closeByAdmin(a)
	}
	s.detach(a)
}
