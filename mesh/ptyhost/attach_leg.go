package ptyhost

import (
	"crypto/ed25519"
	"crypto/subtle"

	"sshmon/mesh/proto"
)

// takeReplacedLegLocked removes and returns the attachment that a new leg replaces, if any.
// Replace an existing leg only on hot-migration / reconnect:
//  1. Matching (nodeID, clientInstanceID) when both are non-empty.
//  2. Matching (pub, clientInstanceID) when clientInstanceID is set and nodeID is empty
//     (e.g. GrantTicket peer absent from local directory cache).
//  3. Legacy single-client reconnects without clientInstanceID where the exact same peer
//     pubkey reattaches with ResumeOffset > 0 in default attach mode.
func (s *Session) takeReplacedLegLocked(
	nodeID, clientInstID string,
	pub ed25519.PublicKey,
	resumeOffset uint64,
	attachMode string,
) *ptyAttachment {
	if clientInstID != "" {
		for id, existing := range s.attachments {
			if existing.clientInstanceID != clientInstID || !sameAttachPeer(existing, nodeID, pub) {
				continue
			}
			existing.streamCancelled = true
			delete(s.attachments, id)
			return existing
		}
		return nil
	}
	if resumeOffset == 0 || attachMode != proto.PTYAttachAttach || len(pub) == 0 {
		return nil
	}
	var fallbackID uint64
	var fallback *ptyAttachment
	for id, existing := range s.attachments {
		if existing.clientInstanceID != "" || len(existing.pub) == 0 ||
			subtle.ConstantTimeCompare(existing.pub, pub) != 1 {
			continue
		}
		if existing.gen == s.controllerID {
			existing.streamCancelled = true
			delete(s.attachments, id)
			return existing
		}
		if fallback == nil {
			fallbackID = id
			fallback = existing
		}
	}
	if fallback != nil {
		fallback.streamCancelled = true
		delete(s.attachments, fallbackID)
	}
	return fallback
}

// sameAttachPeer reports whether existing belongs to the peer identified by nodeID and pub,
// comparing whichever identifiers both sides carry.
func sameAttachPeer(existing *ptyAttachment, nodeID string, pub ed25519.PublicKey) bool {
	bothHaveNode := nodeID != "" && existing.nodeID != ""
	bothHavePub := len(pub) > 0 && len(existing.pub) > 0
	switch {
	case bothHaveNode && bothHavePub:
		return existing.nodeID == nodeID && subtle.ConstantTimeCompare(existing.pub, pub) == 1
	case bothHaveNode:
		return existing.nodeID == nodeID
	case bothHavePub:
		return subtle.ConstantTimeCompare(existing.pub, pub) == 1
	}
	return false
}

// assignRoleLocked picks the new attachment's role and updates controllerID. demotedPrev is
// true when a takeover demoted the previous controller to observer.
func (s *Session) assignRoleLocked(attachMode string, prevLeg *ptyAttachment, gen uint64) (role string, demotedPrev bool) {
	switch attachMode {
	case proto.PTYAttachObserve:
		if prevLeg != nil && s.controllerID == prevLeg.gen {
			s.controllerID = 0
		}
		return proto.PTYRoleObserver, false
	case proto.PTYAttachTakeover:
		if s.controllerID != 0 {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
				demotedPrev = true
			}
		}
		s.controllerID = gen
		return proto.PTYRoleController, demotedPrev
	}
	if prevLeg != nil {
		if s.controllerID == prevLeg.gen {
			s.controllerID = gen
			return proto.PTYRoleController, false
		}
		// Preserve observer role when replacing an observer's own leg so a
		// migrating/reconnecting observer is never auto-promoted if controllerID == 0.
		return proto.PTYRoleObserver, false
	}
	if s.controllerID == 0 {
		s.controllerID = gen
		return proto.PTYRoleController, false
	}
	return proto.PTYRoleObserver, false
}

// replayCursorLocked returns where the new attachment starts replaying, the BaseOffset to
// advertise, and the current end offset.
func (s *Session) replayCursorLocked(resumeOffset uint64, resumed bool) (cursor, respBaseOffset, currentOffset uint64) {
	rawBase := s.baseOffsetLocked()
	currentOffset = s.totalBytes
	cursor = resumeOffset
	respBaseOffset = rawBase
	if !resumed {
		cursor = 0
		if cursor < rawBase {
			cursor = s.alignReplayOffsetLocked(rawBase)
			respBaseOffset = cursor
		}
	} else if cursor < rawBase {
		// Genuine detached overflow: align the replay cursor forward to a clean UTF-8 / VT
		// boundary and advertise that exact offset in BaseOffset so client offsets stay exact.
		cursor = s.alignReplayOffsetLocked(rawBase)
		respBaseOffset = cursor
	} else if cursor > currentOffset {
		cursor = currentOffset
	}
	return cursor, respBaseOffset, currentOffset
}
