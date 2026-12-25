package ptyhost

import (
	"encoding/json"
	"errors"
	"io"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// readAttachmentInput reads client frames from bs and applies them to the session until the
// stream fails, the client detaches or closes, or a is no longer attached.
func (s *Session) readAttachmentInput(bs io.Reader, a *ptyAttachment) error {
	scratch := make([]byte, 0, 4096)
	for {
		var ft byte
		var payload []byte
		var err error
		ft, payload, scratch, err = frame.ReadInto(bs, scratch)
		if err != nil {
			return err
		}
		keep, handleErr := s.handleInputFrame(a, ft, payload)
		if handleErr != nil {
			return handleErr
		}
		if !keep {
			return nil
		}
	}
}

// handleInputFrame applies one client frame; it returns keep=false when the attachment should end.
func (s *Session) handleInputFrame(a *ptyAttachment, ft byte, payload []byte) (bool, error) {
	switch ft {
	case proto.PTYFrameData:
		return s.inputData(a, payload), nil
	case proto.PTYFrameResize:
		return s.inputResize(a, payload), nil
	case proto.PTYFrameControl:
		s.handleControlPayload(a, payload)
	case proto.PTYFramePing:
		s.mu.Lock()
		if s.attachments[a.gen] == a {
			a.pendingPong = true
			a.signalWake()
		}
		s.mu.Unlock()
	case proto.PTYFrameDetach:
		// Explicit logical attachment end: clear stored close verdicts for this logical attachment.
		s.mu.Lock()
		if s.attachments[a.gen] == a {
			delete(s.closeStates, a.logicalKey)
		}
		s.mu.Unlock()
		return false, nil
	case proto.PTYFrameClose:
		return s.inputClose(a, payload)
	}
	return true, nil
}

func (s *Session) inputData(a *ptyAttachment, payload []byte) bool {
	if len(payload) == 0 {
		return true
	}
	s.mu.Lock()
	if s.attachments[a.gen] != a {
		s.mu.Unlock()
		return false
	}
	allowed := a.role == proto.PTYRoleController || s.effectiveWriteModeLocked() == proto.PTYWriteModeShared
	if !allowed {
		reason := "session write control is held by another attachment"
		if s.controllerID == 0 {
			reason = "attachment is in observer mode; send claim_control to write"
		}
		s.enqueueControlDeniedLocked(a, reason, false)
		s.mu.Unlock()
		return true
	}
	if a.ackedShellGen < s.shellGeneration {
		a.droppedBytes += len(payload)
		a.signalWake()
		s.mu.Unlock()
		return true
	}
	writeGen := s.shellGeneration
	a.lastActiveAt = time.Now()
	s.lastActivityAt = a.lastActiveAt
	s.mu.Unlock()

	var n int
	var err error
	if gw, ok := s.pty.(GenerationWriter); ok {
		n, err = gw.WriteGeneration(payload, writeGen)
	} else {
		n, err = s.pty.Write(payload)
	}
	if err != nil || n != len(payload) {
		// Never retry a partial write against a potentially different shell.
		s.mu.Lock()
		if s.attachments[a.gen] == a && n < len(payload) {
			a.droppedBytes += len(payload) - max(0, n)
			a.signalWake()
		}
		s.mu.Unlock()
	}
	return true
}

func (s *Session) inputResize(a *ptyAttachment, payload []byte) bool {
	var rz proto.PTYResizePayload
	if json.Unmarshal(payload, &rz) != nil || rz.Cols < 2 || rz.Rows < 1 {
		return true
	}
	s.mu.Lock()
	if s.attachments[a.gen] != a {
		s.mu.Unlock()
		return false
	}
	a.cols = rz.Cols
	a.rows = rz.Rows
	canResize := a.role == proto.PTYRoleController || s.effectiveWriteModeLocked() == proto.PTYWriteModeShared
	s.mu.Unlock()
	if canResize {
		// A rejected apply leaves the authoritative size unchanged. The stream
		// stays up: a resize failure is not a detach. ErrPTYSizeDeferred is an
		// intent stored until the PTY is connected again.
		if err := s.commitAttachmentSize(a, sizeCommitInput, rz.Cols, rz.Rows, rz.Force); err != nil && !errors.Is(err, ErrPTYSizeDeferred) {
			return true
		}
	}
	return true
}

func (s *Session) inputClose(a *ptyAttachment, payload []byte) (bool, error) {
	if len(payload) == 0 {
		return false, ErrInvalidCloseRequest
	}
	var req proto.PTYCloseRequestPayload
	if err := json.Unmarshal(payload, &req); err != nil {
		return false, ErrInvalidCloseRequest
	}
	now := s.now()
	s.mu.Lock()
	if s.attachments[a.gen] != a || s.closed {
		s.mu.Unlock()
		return false, nil
	}
	s.pruneCloseStatesLocked(now)
	if s.closeStates == nil {
		s.closeStates = make(map[logicalAttachKey]*logicalCloseState)
	}
	st := s.closeStates[a.logicalKey]
	if st == nil {
		if !s.reserveCloseStateLocked() {
			s.mu.Unlock()
			return false, ErrCloseVerdictCapacity
		}
		st = &logicalCloseState{updatedAt: now}
		s.closeStates[a.logicalKey] = st
	}
	if s.closing || st.acceptedID == req.RequestID {
		s.mu.Unlock()
		return true, nil
	}
	// A different request ID acknowledges the previous denial, even if the
	// pump is still returning from Write. Retries replay the original decision.
	reason, duplicate := st.deniedByID[req.RequestID]
	if duplicate || a.role != proto.PTYRoleController {
		if !duplicate {
			reason = proto.CapPTYReasonUTF8("only the active controller can close this session; claim control first or detach")
			st.recordDenied(req.RequestID, reason)
		}
		st.active = &closeDeniedVerdict{requestID: req.RequestID, reason: reason, createdAt: now}
		st.updatedAt = now
		a.pendingCloseDenied = &proto.PTYCloseDeniedPayload{
			Type: proto.PTYControlCloseDenied, RequestID: req.RequestID, Reason: reason,
		}
		a.signalWake()
		s.mu.Unlock()
		return true, nil
	}

	// Controller close accepted: terminate the process so readPTYLoop reaps exitCode and
	// runAttachmentPump sends PTYFrameExit BEFORE closing the attachment stream.
	st.active = nil
	a.pendingCloseDenied = nil
	st.acceptedID = req.RequestID
	st.updatedAt = now
	s.closing = true
	s.clearControllerLeaseLocked()
	if s.shareTimer != nil {
		s.shareTimer.Stop()
		s.shareTimer = nil
	}
	if s.exitedTimer != nil {
		s.exitedTimer.Stop()
		s.exitedTimer = nil
	}
	reaped := s.exited
	s.notifyReaderSpaceLocked()
	s.broadcastLocked()
	s.mu.Unlock()

	if s.manager != nil {
		s.manager.Remove(s.id, s)
	}
	if !reaped {
		s.pty.Terminate()
		_ = s.pty.Close()
	}
	return true, nil
}

func (s *Session) closeByAdmin(a *ptyAttachment) {
	s.mu.Lock()
	if s.attachments[a.gen] != a || a.role != proto.PTYRoleController {
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()
	if s.manager != nil {
		s.manager.CloseSessionClean(s.id, s)
	} else {
		s.Terminate()
	}
}
