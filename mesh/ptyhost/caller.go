package ptyhost

import (
	"crypto/ed25519"
	"errors"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// Caller captures the verified identity behind a local or peer PTY request.
type Caller struct {
	OwnerUserID      string // Verified host owner on a guest ticket.
	HostDeviceName   string
	ShareLabel       string
	ShareExpiresAt   *time.Time // Earliest grant or shared-code deadline in the directory.
	Local            bool       // authenticated host-local caller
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

func (c Caller) validateIdentity(now time.Time) error {
	if c.Local && c.IsGuest {
		return callerDeniedError("invalid local guest PTY identity")
	}
	if c.IsGuest != (strings.TrimSpace(c.GrantID) != "") || c.IsGuest != (strings.TrimSpace(c.ShareID) != "") {
		return callerDeniedError("missing or invalid PTY grant identity")
	}
	if strings.TrimSpace(c.UserID) == "" && (!c.Local || c.IsGuest) {
		return callerDeniedError("PTY caller account is required")
	}
	if c.expired(now) {
		return callerDeniedError("grantTicket expired")
	}
	return nil
}

func (c Caller) shareDeadline() *time.Time {
	if c.GrantExpiresAt > 0 {
		ticket := time.Unix(c.GrantExpiresAt, 0).UTC()
		if c.ShareExpiresAt == nil || ticket.Before(*c.ShareExpiresAt) {
			return &ticket
		}
	}
	return c.ShareExpiresAt
}

func (c Caller) expired(now time.Time) bool {
	deadline := c.shareDeadline()
	return deadline != nil && !now.Before(*deadline)
}

func (s *Session) authorizeView(c Caller) error {
	if err := c.validateIdentity(s.manager.now()); err != nil {
		return err
	}
	if !c.IsGuest {
		// A non-guest remote identity is verified by netd against the
		// local account. Where available, check that account again.
		// Shared sessions require a recorded host owner account for remote
		// callers so an unattributed grant session fails closed.
		if c.Local {
			return nil
		}
		if s.hostUserID != "" {
			if strings.TrimSpace(c.UserID) == s.hostUserID {
				return nil
			}
		} else if s.grantID == "" {
			return nil
		}
	} else if strings.TrimSpace(c.GrantID) == s.grantID &&
		strings.TrimSpace(c.UserID) == s.ownerUserID && strings.TrimSpace(c.ShareID) == s.shareID {
		return nil
	}
	return callerDeniedError("PTY session belongs to a different account or share")
}

// Management rights are independent of control of a live terminal.
func (s *Session) authorizeManage(c Caller) error { return s.authorizeView(c) }

// AuthorizeCaller checks attachment rights. Both the opening guest and the
// verified host owner may attach to a shared session.
func (s *Session) AuthorizeCaller(c Caller) error { return s.authorizeView(c) }

// callerAccessScopeLocked derives the client-visible accessScope strictly from
// the authenticated Caller identity, never from route/device/labels/opener.
func (s *Session) callerAccessScopeLocked(c Caller) proto.PTYAccessScope {
	if c.Local && c.IsGuest {
		return ""
	}
	if c.IsGuest {
		if strings.TrimSpace(c.GrantID) != "" && strings.TrimSpace(c.ShareID) != "" && strings.TrimSpace(c.UserID) != "" {
			return proto.PTYAccessScopeGuest
		}
		return ""
	}
	if c.Local {
		return proto.PTYAccessScopeOwner
	}
	uid := strings.TrimSpace(c.UserID)
	if uid != "" && ((s.hostUserID != "" && uid == s.hostUserID) || (s.grantID == "" && s.hostUserID == "")) {
		return proto.PTYAccessScopeOwner
	}
	return ""
}
