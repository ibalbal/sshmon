package ptyhost

import (
	"encoding/json"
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
		if !s.handleInputFrame(a, ft, payload) {
			return nil
		}
	}
}

// handleInputFrame applies one client frame; it returns false when the attachment should end.
func (s *Session) handleInputFrame(a *ptyAttachment, ft byte, payload []byte) bool {
	switch ft {
	case proto.PTYFrameData:
		return s.inputData(a, payload)
	case proto.PTYFrameResize:
		return s.inputResize(a, payload)
	case proto.PTYFrameControl:
		var ctrl proto.PTYControlPayload
		if json.Unmarshal(payload, &ctrl) == nil {
			s.handleControlFrame(a, ctrl)
		}
	case proto.PTYFramePing:
		s.mu.Lock()
		if s.attachments[a.gen] == a {
			a.pendingPong = true
			a.signalWake()
		}
		s.mu.Unlock()
	case proto.PTYFrameDetach:
		// Explicitly detach ONLY this attachment without terminating the PTY process.
		return false
	case proto.PTYFrameClose:
		return s.inputClose(a)
	}
	return true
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
	if allowed {
		a.lastActiveAt = time.Now()
		s.lastActivityAt = a.lastActiveAt
		s.mu.Unlock()
		n, err := s.pty.Write(payload)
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
	reason := "session write control is held by another attachment"
	if s.controllerID == 0 {
		reason = "attachment is in observer mode; send claim_control to write"
	}
	s.enqueueControlDeniedLocked(a, reason)
	s.mu.Unlock()
	return true
}

func (s *Session) inputResize(a *ptyAttachment, payload []byte) bool {
	var rz proto.PTYResizePayload
	if json.Unmarshal(payload, &rz) != nil || rz.Cols == 0 || rz.Rows == 0 {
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
	if canResize {
		s.cols = rz.Cols
		s.rows = rz.Rows
	}
	s.mu.Unlock()
	if canResize {
		if rz.Force {
			_ = s.pty.RefreshSize(rz.Cols, rz.Rows)
		} else {
			_ = s.pty.Resize(rz.Cols, rz.Rows)
		}
	}
	return true
}

func (s *Session) inputClose(a *ptyAttachment) bool {
	s.mu.Lock()
	if s.attachments[a.gen] != a {
		s.mu.Unlock()
		return false
	}
	if a.role != proto.PTYRoleController {
		reason := "only the active controller can close this session; claim control first or detach"
		s.enqueueControlDeniedLocked(a, reason)
		s.mu.Unlock()
		return true
	}
	s.mu.Unlock()
	if s.manager != nil {
		s.manager.CloseSessionClean(s.id, s)
	} else {
		s.Terminate()
	}
	return false
}
