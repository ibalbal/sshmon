package ptyhost

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"io"
	"sort"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

type pendingDeniedFrame struct {
	raw     []byte
	isClose bool
}

type ptyAttachment struct {
	gen              uint64
	logicalKey       logicalAttachKey
	leaseOwner       callerLeaseOwner
	pub              ed25519.PublicKey
	nodeID           string
	clientInstanceID string
	deviceName       string
	role             string // proto.PTYRoleController | proto.PTYRoleObserver
	cols             uint16
	rows             uint16
	lastActiveAt     time.Time

	cancel          context.CancelFunc
	stream          io.ReadWriteCloser
	streamCancelled bool // set under s.mu when another path owns stream cleanup
	cursor          uint64
	wakeCh          chan struct{}
	refreshPending  bool
	refreshOffset   uint64
	refreshSizeSeq  uint64
	// Must-deliver feedback (shellReplaced, inputDropped, closeDenied, control_denied)
	// is kept separate from coalescable latest-state updates (route, presence_update).
	shellGeneration     uint64
	ackedShellGen       uint64
	hasAnnouncedGen     bool
	announcedGen        uint64
	hasAnnouncedSize    bool
	announcedCols       uint16
	announcedRows       uint16
	droppedBytes        int
	pendingPong         bool
	closeCapacityFailed bool
	pendingCloseDenied  *proto.PTYCloseDeniedPayload
	pendingDenied       []pendingDeniedFrame
	pendingRoute        []byte
	pendingPresence     bool
}

func (a *ptyAttachment) signalWake() {
	if a == nil || a.wakeCh == nil {
		return
	}
	select {
	case a.wakeCh <- struct{}{}:
	default:
	}
}

func (a *ptyAttachment) enqueueDeniedLocked(raw []byte, isClose bool) {
	if a == nil || len(raw) == 0 {
		return
	}
	entry := pendingDeniedFrame{raw: raw, isClose: isClose}
	if len(a.pendingDenied) >= maxPTYPendingDeniedFrames {
		// Preserve close denials over non-close write denials if an unread client floods writes.
		evictIdx := 0
		for i, f := range a.pendingDenied {
			if !f.isClose {
				evictIdx = i
				break
			}
		}
		copy(a.pendingDenied[evictIdx:], a.pendingDenied[evictIdx+1:])
		a.pendingDenied[len(a.pendingDenied)-1] = entry
	} else {
		a.pendingDenied = append(a.pendingDenied, entry)
	}
	a.signalWake()
}

func (a *ptyAttachment) setPendingRouteLocked(raw []byte) {
	if a == nil || len(raw) == 0 {
		return
	}
	a.pendingRoute = raw
	a.signalWake()
}

func (s *Session) effectiveWriteModeLocked() string {
	// Cross-account guest-shared sessions always enforce exclusive controller
	// write/resize semantics so observers stay read-only and host takeover
	// immediately blocks guest input.
	if s.grantID == "" && s.writeMode == proto.PTYWriteModeShared {
		return proto.PTYWriteModeShared
	}
	return proto.PTYWriteModeExclusive
}

func (s *Session) controllerSummaryLocked() (id uint64, nodeID, deviceName string) {
	if s.controllerID == 0 {
		return 0, "", ""
	}
	if ctrl := s.attachments[s.controllerID]; ctrl != nil {
		return ctrl.gen, ctrl.nodeID, ctrl.deviceName
	}
	return 0, "", ""
}

func (s *Session) attachmentInfosLocked() []proto.PTYAttachmentInfo {
	if len(s.attachments) == 0 {
		return nil
	}
	out := make([]proto.PTYAttachmentInfo, 0, len(s.attachments))
	for _, att := range s.attachments {
		var lastActive int64
		if !att.lastActiveAt.IsZero() {
			lastActive = att.lastActiveAt.UnixMilli()
		}
		out = append(out, proto.PTYAttachmentInfo{
			ID:               att.gen,
			NodeID:           att.nodeID,
			ClientInstanceID: att.clientInstanceID,
			DeviceName:       att.deviceName,
			Role:             att.role,
			Cols:             att.cols,
			Rows:             att.rows,
			LastActiveAt:     lastActive,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

func (s *Session) enqueuePresenceFor(att *ptyAttachment) {
	s.mu.Lock()
	if s.attachments[att.gen] == att && !s.closed {
		s.enqueuePresenceUpdateLocked()
	}
	s.mu.Unlock()
}

func (s *Session) enqueuePresenceUpdateLocked() {
	for _, att := range s.attachments {
		att.pendingPresence = true
		att.signalWake()
	}
}

func (s *Session) marshalPresenceUpdateLocked(att *ptyAttachment) ([]byte, error) {
	ctrlID, ctrlNodeID, ctrlDevice := s.controllerSummaryLocked()
	var lease string
	if att.role == proto.PTYRoleController && s.controllerID == att.gen {
		lease = s.controllerLease
	}
	// Cols and Rows are informational for the session list. They no longer
	// synchronize the terminal grid. The grid size is the outputSize sequence.
	return json.Marshal(proto.PTYControlPayload{
		Type:                 proto.PTYControlPresenceUpdate,
		WriteMode:            s.effectiveWriteModeLocked(),
		ControllerID:         ctrlID,
		ControllerNodeID:     ctrlNodeID,
		ControllerDeviceName: ctrlDevice,
		YourAttachmentID:     att.gen,
		YourRole:             att.role,
		ControlLease:         lease,
		Cols:                 s.cols,
		Rows:                 s.rows,
		Attachments:          s.attachmentInfosLocked(),
	})
}

func (s *Session) enqueueControlDeniedLocked(att *ptyAttachment, reason string, isClose bool) {
	if att == nil {
		return
	}
	ctrlID, ctrlNodeID, ctrlDevice := s.controllerSummaryLocked()
	raw, err := json.Marshal(proto.PTYControlPayload{
		Type:                 proto.PTYControlDenied,
		WriteMode:            s.effectiveWriteModeLocked(),
		ControllerID:         ctrlID,
		ControllerNodeID:     ctrlNodeID,
		ControllerDeviceName: ctrlDevice,
		Reason:               proto.CapPTYReasonUTF8(reason),
		YourAttachmentID:     att.gen,
		YourRole:             att.role,
	})
	if err == nil {
		att.enqueueDeniedLocked(raw, isClose)
	}
}

func (s *Session) handleControlPayload(att *ptyAttachment, payload []byte) {
	var header struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(payload, &header); err != nil {
		return
	}
	if header.Type == proto.PTYControlAckShellGeneration {
		var ack proto.PTYAckShellGenerationPayload
		if err := json.Unmarshal(payload, &ack); err != nil {
			return
		}
		s.handleAckShellGeneration(att, ack.ShellGeneration)
		return
	}
	var ctrl proto.PTYControlPayload
	if err := json.Unmarshal(payload, &ctrl); err != nil {
		return
	}
	s.handleControlFrame(att, ctrl)
}

func (s *Session) handleControlFrame(att *ptyAttachment, ctrl proto.PTYControlPayload) {
	action := strings.ToLower(strings.TrimSpace(ctrl.Type))
	switch action {
	case proto.PTYControlClaimControl:
		// Serialize role transition with size commit under s.sizeMu (same boundary
		// as AttachStream) so concurrent claims or attaches cannot race role and
		// PTY dimensions out of order.
		s.sizeMu.Lock()
		defer s.sizeMu.Unlock()

		var commit, refresh bool
		var targetCols, targetRows uint16

		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if ctrl.Cols >= 2 && ctrl.Rows >= 1 {
			att.cols = ctrl.Cols
			att.rows = ctrl.Rows
		}
		changed := s.controllerID != att.gen
		if changed {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
			}
			att.role = proto.PTYRoleController
			s.controllerID = att.gen
		}
		s.issueControllerLeaseLocked(att.leaseOwner)
		att.lastActiveAt = time.Now()
		if !s.exited && att.cols >= 2 && att.rows >= 1 {
			targetCols = att.cols
			targetRows = att.rows
			commit = true
			refresh = s.cols == targetCols && s.rows == targetRows
		}
		s.notifyReaderSpaceLocked()
		if changed {
			s.publishLocked()
		}
		s.mu.Unlock()

		if commit {
			// applyAndRecordSizeLocked logs a hard failure and leaves the
			// authoritative size unchanged. Presence is sent afterwards so its
			// informational cols and rows match the applied size.
			if err := s.applyAndRecordSizeLocked(targetCols, targetRows, refresh); err != nil && !errors.Is(err, ErrPTYSizeDeferred) {
				s.enqueuePresenceFor(att)
				return
			}
		}
		s.enqueuePresenceFor(att)

	case proto.PTYControlReleaseControl:
		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if s.controllerID == att.gen {
			att.role = proto.PTYRoleObserver
			s.controllerID = 0
			s.clearControllerLeaseLocked()
			s.publishLocked()
			s.notifyReaderSpaceLocked()
			s.enqueuePresenceUpdateLocked()
		}
		s.mu.Unlock()

	case proto.PTYControlSetWriteMode:
		nextMode, err := normalizePTYWriteMode(ctrl.WriteMode)
		if err != nil {
			return
		}
		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if att.role != proto.PTYRoleController {
			s.enqueueControlDeniedLocked(att, "only the active controller can change writeMode", false)
			s.mu.Unlock()
			return
		}
		if s.grantID != "" && nextMode == proto.PTYWriteModeShared {
			s.enqueueControlDeniedLocked(att, "shared writeMode is not permitted on guest-shared sessions", false)
			s.mu.Unlock()
			return
		}
		s.writeMode = nextMode
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
	}
}

func (s *Session) handleAckShellGeneration(att *ptyAttachment, gen uint64) {
	if gen == 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.attachments[att.gen] != att || s.closed {
		return
	}
	if gen > s.shellGeneration {
		return
	}
	if gen > att.ackedShellGen {
		att.ackedShellGen = gen
	}
}
