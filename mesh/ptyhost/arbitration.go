package ptyhost

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"io"
	"sort"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

type ptyAttachment struct {
	gen              uint64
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
	// Keep generation changes and lost byte counts outside the lossy control FIFO.
	shellGeneration uint64
	droppedBytes    int
	pendingPong     bool
	pendingCtrl     [][]byte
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

func (a *ptyAttachment) enqueueControlLocked(raw []byte) {
	if a == nil || len(raw) == 0 {
		return
	}
	if len(a.pendingCtrl) >= maxPTYPendingControlFrames {
		copy(a.pendingCtrl, a.pendingCtrl[1:])
		a.pendingCtrl[len(a.pendingCtrl)-1] = raw
	} else {
		a.pendingCtrl = append(a.pendingCtrl, raw)
	}
	a.signalWake()
}

func (s *Session) effectiveWriteModeLocked() string {
	if s.writeMode == proto.PTYWriteModeShared {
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

func (s *Session) enqueuePresenceUpdateLocked() {
	if len(s.attachments) == 0 {
		return
	}
	ctrlID, ctrlNodeID, ctrlDevice := s.controllerSummaryLocked()
	infos := s.attachmentInfosLocked()
	wm := s.effectiveWriteModeLocked()
	for _, att := range s.attachments {
		raw, err := json.Marshal(proto.PTYControlPayload{
			Type:                 proto.PTYControlPresenceUpdate,
			WriteMode:            wm,
			ControllerID:         ctrlID,
			ControllerNodeID:     ctrlNodeID,
			ControllerDeviceName: ctrlDevice,
			YourAttachmentID:     att.gen,
			YourRole:             att.role,
			Cols:                 s.cols,
			Rows:                 s.rows,
			Attachments:          infos,
		})
		if err == nil {
			att.enqueueControlLocked(raw)
		}
	}
}

func (s *Session) enqueueControlDeniedLocked(att *ptyAttachment, reason string) {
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
		Reason:               reason,
		YourAttachmentID:     att.gen,
		YourRole:             att.role,
	})
	if err == nil {
		att.enqueueControlLocked(raw)
	}
}

func (s *Session) handleControlFrame(att *ptyAttachment, ctrl proto.PTYControlPayload) {
	action := strings.ToLower(strings.TrimSpace(ctrl.Type))
	switch action {
	case proto.PTYControlClaimControl:
		var doResize, doRefresh bool
		var targetCols, targetRows uint16

		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if ctrl.Cols > 0 && ctrl.Rows > 0 {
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
		att.lastActiveAt = time.Now()
		if !s.exited && att.cols > 0 && att.rows > 0 {
			targetCols = att.cols
			targetRows = att.rows
			if s.cols != targetCols || s.rows != targetRows {
				s.cols = targetCols
				s.rows = targetRows
				doResize = true
			} else {
				doRefresh = true
			}
		}
		s.notifyReaderSpaceLocked()
		if changed {
			s.publishLocked()
		}
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()

		if doResize {
			_ = s.pty.Resize(targetCols, targetRows)
		} else if doRefresh {
			_ = s.pty.RefreshSize(targetCols, targetRows)
		}

	case proto.PTYControlReleaseControl:
		s.mu.Lock()
		if s.attachments[att.gen] != att || s.closed {
			s.mu.Unlock()
			return
		}
		if s.controllerID == att.gen {
			att.role = proto.PTYRoleObserver
			s.controllerID = 0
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
			s.enqueueControlDeniedLocked(att, "only the active controller can change writeMode")
			s.mu.Unlock()
			return
		}
		s.writeMode = nextMode
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
	}
}
