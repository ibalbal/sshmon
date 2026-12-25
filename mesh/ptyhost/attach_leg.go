package ptyhost

import (
	"crypto/ed25519"
	"crypto/subtle"

	"sshmon/mesh/proto"
)

// takeReplacedLegLocked removes the previous leg for the same client and peer.
// The public key identifies grant peers that are absent from the local directory.
func (s *Session) takeReplacedLegLocked(nodeID, clientInstID string, pub ed25519.PublicKey) *ptyAttachment {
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

// freshAttachWillBeControllerLocked reports whether a non-resumed attach with
// attachMode will become controller given the current controllerID. Caller must
// hold s.mu (and s.sizeMu when serializing with Resize).
func (s *Session) freshAttachWillBeControllerLocked(attachMode string) bool {
	switch attachMode {
	case proto.PTYAttachObserve:
		return false
	case proto.PTYAttachTakeover:
		return true
	default:
		return s.controllerID == 0
	}
}

// assignRoleLocked picks the new attachment's role, updates controllerID and
// controllerLease, and returns the lease issued to this attachment (empty for
// observers). On resumed attaches, controller is restored ONLY with explicit
// takeover or attach + a matching valid controlLease for the authenticated caller.
func (s *Session) assignRoleLocked(
	attachMode string,
	resumed bool,
	caller Caller,
	leaseOwner callerLeaseOwner,
	requestedLease string,
	prevLeg *ptyAttachment,
	gen uint64,
) (role, issuedLease string, demotedPrev bool) {
	switch attachMode {
	case proto.PTYAttachObserve:
		if prevLeg != nil && s.controllerID == prevLeg.gen {
			s.controllerID = 0
			s.clearControllerLeaseLocked()
		}
		return proto.PTYRoleObserver, "", false
	case proto.PTYAttachTakeover:
		if s.controllerID != 0 {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
				demotedPrev = true
			}
		}
		s.controllerID = gen
		return proto.PTYRoleController, s.issueControllerLeaseLocked(leaseOwner), demotedPrev
	}

	if !resumed {
		if s.freshAttachWillBeControllerLocked(attachMode) {
			s.controllerID = gen
			return proto.PTYRoleController, s.issueControllerLeaseLocked(leaseOwner), false
		}
		return proto.PTYRoleObserver, "", false
	}

	// Resumed attach (same-bridge leg switch, new-bridge resume, or local hosted resume):
	// restore controller ONLY when requestedLease matches the currently valid controller lease
	// for this authenticated caller. Never auto-promote just because controllerID == 0.
	if requestedLease != "" && s.matchesControllerLeaseLocked(caller, requestedLease) {
		if s.controllerID != 0 && (prevLeg == nil || s.controllerID != prevLeg.gen) {
			if prevCtrl, ok := s.attachments[s.controllerID]; ok {
				prevCtrl.role = proto.PTYRoleObserver
				demotedPrev = true
			}
		}
		s.controllerID = gen
		return proto.PTYRoleController, s.issueControllerLeaseLocked(leaseOwner), demotedPrev
	}
	if prevLeg != nil && s.controllerID == prevLeg.gen {
		s.controllerID = 0
		s.clearControllerLeaseLocked()
	}
	return proto.PTYRoleObserver, "", false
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
