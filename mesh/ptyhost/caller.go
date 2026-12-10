package ptyhost

import (
	"crypto/ed25519"
	"crypto/subtle"
	"errors"
	"strings"

	"sshmon/mesh/proto"
)

// Caller captures the verified identity behind a local or peer PTY request.
type Caller struct {
	Local            bool // authenticated host-local caller
	Pub              ed25519.PublicKey
	UserID           string // OwnerUserID for same-account peer, GranteeUserID for GrantTicket
	NodeID           string
	DeviceName       string
	ClientInstanceID string
	GrantID          string
	ShareID          string
	MaxSessions      int   // GrantTicketPayload.MaxSessions (0 = unlimited)
	GrantExpiresAt   int64 // GrantTicketPayload.ExpiresAt Unix seconds (0 = unset)
	IsGuest          bool  // true when authenticated via cross-account GrantTicket
}

// ErrCallerDenied identifies session ownership and expiration failures.
var ErrCallerDenied = errors.New("PTY caller denied")

type callerDeniedError string

func (e callerDeniedError) Error() string { return string(e) }
func (e callerDeniedError) Unwrap() error { return ErrCallerDenied }

func (s *Session) AuthorizeCaller(caller Caller) error {
	if s.localOwner {
		if !caller.Local || caller.IsGuest || caller.GrantID != "" {
			return callerDeniedError("pty session belongs to the local host")
		}
		return nil
	}
	if s.localOnly && (!caller.Local || caller.IsGuest || caller.GrantID != "") {
		return callerDeniedError("pty session belongs to the local host")
	}
	callerGrantID := strings.TrimSpace(caller.GrantID)
	callerUserID := strings.TrimSpace(caller.UserID)

	// Cross-account GrantTicket sessions stay strictly scoped to matching grantID + granteeUserID
	// (falling back to ownerPub only if ownerUserID was empty).
	if s.shareScope == proto.PTYShareScopeGrant || s.grantID != "" {
		if callerGrantID == "" || callerGrantID != s.grantID {
			return callerDeniedError("pty session belongs to a different grant or peer identity")
		}
		if s.ownerUserID != "" {
			if callerUserID == "" || callerUserID != s.ownerUserID {
				return callerDeniedError("pty session belongs to a different account")
			}
			return nil
		}
		if len(s.ownerPub) == 0 || subtle.ConstantTimeCompare(s.ownerPub, caller.Pub) != 1 {
			return callerDeniedError("pty session belongs to a different peer identity")
		}
		return nil
	}

	// Same-account approved non-guest devices may attach concurrently without failing ownerPub mismatch.
	if s.ownerUserID != "" {
		if caller.IsGuest || callerGrantID != "" {
			return callerDeniedError("pty session belongs to a different account")
		}
		if callerUserID == "" || callerUserID != s.ownerUserID {
			return callerDeniedError("pty session belongs to a different account")
		}
		return nil
	}

	// Legacy pubkey-only sessions (e.g. local unit fixtures with empty ownerUserID): constant-time pubkey equality.
	if caller.IsGuest || callerGrantID != "" {
		return callerDeniedError("pty session belongs to a different peer identity")
	}
	if len(s.ownerPub) == 0 || subtle.ConstantTimeCompare(s.ownerPub, caller.Pub) != 1 {
		return callerDeniedError("pty session belongs to a different peer identity")
	}
	return nil
}

func (s *Session) canCallerTerminateViaCtrl(caller Caller) bool {
	if err := s.AuthorizeCaller(caller); err != nil {
		return false
	}
	callerUserID := strings.TrimSpace(caller.UserID)
	// Same-account non-guest owner can always terminate their own session via PEER_PTY_CTRL.
	if s.shareScope == proto.PTYShareScopeAccount && !caller.IsGuest && s.ownerUserID != "" && callerUserID == s.ownerUserID {
		return true
	}
	// Legacy pubkey-only session: authorizeCaller already proved exact ownerPub match.
	if s.shareScope == proto.PTYShareScopePubKey || (s.shareScope == "" && s.grantID == "" && s.ownerUserID == "") {
		return true
	}
	// GrantTicket session: allow creator pubkey, active controller, or any authorized grant device when uncontrolled.
	if len(s.ownerPub) > 0 && subtle.ConstantTimeCompare(s.ownerPub, caller.Pub) == 1 {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.controllerID == 0 {
		return true
	}
	ctrl := s.attachments[s.controllerID]
	if ctrl == nil {
		return true
	}
	if caller.NodeID != "" && caller.ClientInstanceID != "" &&
		ctrl.nodeID == caller.NodeID && ctrl.clientInstanceID == caller.ClientInstanceID {
		return true
	}
	if len(ctrl.pub) > 0 && subtle.ConstantTimeCompare(ctrl.pub, caller.Pub) == 1 {
		return true
	}
	return false
}
