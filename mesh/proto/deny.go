package proto

import "time"

// DenyReason identifies an authorization failure on a peer stream.
type DenyReason string

const (
	DenyNotPermitted  DenyReason = "notPermitted"
	DenyRevoked       DenyReason = "revoked"
	DenyExpired       DenyReason = "expired"
	DenyDeviceRemoved DenyReason = "deviceRemoved"
	DenyUnidentified  DenyReason = "unidentified"
)

const firstDenyCode uint64 = 0x1401

var denyReasons = [...]DenyReason{
	DenyNotPermitted, DenyRevoked, DenyExpired, DenyDeviceRemoved, DenyUnidentified,
}

func (r DenyReason) StreamErrorCode() uint64 {
	for i, reason := range denyReasons {
		if r == reason {
			return firstDenyCode + uint64(i)
		}
	}
	return firstDenyCode
}

func DenyReasonFromStreamErrorCode(code uint64) (DenyReason, bool) {
	if code < firstDenyCode || code-firstDenyCode >= uint64(len(denyReasons)) {
		return "", false
	}
	return denyReasons[code-firstDenyCode], true
}

// Normalize gives recipients the Q36 fallback for an unfamiliar reason.
func (r DenyReason) Normalize() DenyReason {
	reason, _ := DenyReasonFromStreamErrorCode(r.StreamErrorCode())
	return reason
}

type DenyDetail struct {
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
	RevokedAt *time.Time `json:"revokedAt,omitempty"`
}

// PeerDenial is used in the PTY denial frame and as the typed peer-stream error.
type PeerDenial struct {
	DenyReason DenyReason `json:"denyReason"`
	DenyDetail
}

func (d PeerDenial) Error() string { return "peer stream denied: " + string(d.DenyReason.Normalize()) }

const PTYControlTypeDenied = "denied"

type PTYDenialControl struct {
	Type string `json:"type"`
	PeerDenial
}

// ExpiredGrantTicketError contains claims whose signature has been verified.
// The ticket cannot authorize a stream. Its claims can explain the rejection
// after the caller and target have been matched.
type ExpiredGrantTicketError struct {
	Payload GrantTicketPayload
}

func (e *ExpiredGrantTicketError) Error() string { return "grant ticket expired" }
