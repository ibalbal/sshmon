package ptyhost

import (
	"crypto/ed25519"
	"crypto/subtle"
	"errors"
	"strings"
	"time"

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

func (c Caller) validateIdentity() error {
	if c.IsGuest != (strings.TrimSpace(c.GrantID) != "") {
		return callerDeniedError("missing or invalid PTY grant identity")
	}
	if strings.TrimSpace(c.UserID) == "" && (!c.Local || c.IsGuest) {
		return callerDeniedError("PTY caller account is required")
	}
	if c.GrantExpiresAt > 0 && time.Now().Unix() >= c.GrantExpiresAt {
		return callerDeniedError("grantTicket expired")
	}
	return nil
}

func (s *Session) AuthorizeCaller(caller Caller) error {
	if err := caller.validateIdentity(); err != nil {
		return err
	}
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

	if callerUserID == "" || callerUserID != s.ownerUserID {
		return callerDeniedError("pty session belongs to a different account")
	}
	if s.shareScope == proto.PTYShareScopeGrant {
		if !caller.IsGuest || callerGrantID == "" || callerGrantID != s.grantID {
			return callerDeniedError("pty session belongs to a different grant")
		}
	} else if caller.IsGuest || callerGrantID != "" {
		return callerDeniedError("pty session belongs to a different account")
	}
	return nil
}

func (s *Session) canCallerTerminateViaCtrl(caller Caller) bool {
	if err := s.AuthorizeCaller(caller); err != nil {
		return false
	}
	// AuthorizeCaller already matched the local host or the owner account.
	if s.localOwner || s.shareScope == proto.PTYShareScopeAccount {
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
