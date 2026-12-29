package proto

import (
	"errors"
	"fmt"
	"strings"
)

// ACCErrorChannel is a bitmask classifying which transport channels may emit an ACC error code (§3.5).
type ACCErrorChannel uint8

const (
	ACCChannelLocal ACCErrorChannel = 1 << iota
	ACCChannelPeer
	ACCChannelCoord
)

// Has reports whether c includes target.
func (c ACCErrorChannel) Has(target ACCErrorChannel) bool {
	return c&target != 0
}

// ACCErrorSpec freezes the wire code, HTTP status, retryability, and allowed channels for one ACC error (§3.5).
type ACCErrorSpec struct {
	Code       string
	HTTPStatus int
	Retryable  bool
	Channels   ACCErrorChannel
}

// ACCErrorSpecs returns the frozen 19-entry ACC error classification table (18 new + upgradeRequired, §3.5).
func ACCErrorSpecs() []ACCErrorSpec {
	return []ACCErrorSpec{
		{Code: "offline", HTTPStatus: 503, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "onlineSessionClosed", HTTPStatus: 409, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer | ACCChannelCoord},
		{Code: "authorizationUnavailable", HTTPStatus: 503, Retryable: true, Channels: ACCChannelLocal | ACCChannelPeer | ACCChannelCoord},
		{Code: "authorizationStale", HTTPStatus: 409, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "devicePendingApproval", HTTPStatus: 403, Retryable: false, Channels: ACCChannelLocal | ACCChannelCoord},
		{Code: "deviceRemoved", HTTPStatus: 403, Retryable: false, Channels: ACCChannelLocal | ACCChannelCoord},
		{Code: "accessDenied", HTTPStatus: 403, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "accessRevoked", HTTPStatus: 403, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "grantExpired", HTTPStatus: 403, Retryable: false, Channels: ACCChannelPeer | ACCChannelCoord},
		{Code: "resourceScopeMismatch", HTTPStatus: 403, Retryable: false, Channels: ACCChannelPeer},
		{Code: "confirmationExpired", HTTPStatus: 408, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "interactionUnavailable", HTTPStatus: 503, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer},
		{Code: "accessLimitReached", HTTPStatus: 429, Retryable: false, Channels: ACCChannelPeer},
		{Code: "resumeUnavailable", HTTPStatus: 410, Retryable: false, Channels: ACCChannelPeer},
		{Code: "impactChanged", HTTPStatus: 409, Retryable: false, Channels: ACCChannelLocal | ACCChannelCoord},
		{Code: "privacyModeConflict", HTTPStatus: 409, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer | ACCChannelCoord},
		{Code: "totpRequired", HTTPStatus: 401, Retryable: false, Channels: ACCChannelLocal | ACCChannelCoord},
		{Code: "twoFactorRequired", HTTPStatus: 409, Retryable: false, Channels: ACCChannelLocal | ACCChannelCoord},
		{Code: "upgradeRequired", HTTPStatus: 412, Retryable: false, Channels: ACCChannelLocal | ACCChannelPeer | ACCChannelCoord},
	}
}

// UpgradeTarget identifies which component requires a major-version upgrade (§3.1, §3.5 #19).
type UpgradeTarget string

const (
	UpgradeTargetApp       UpgradeTarget = "app"
	UpgradeTargetLocalNetd UpgradeTarget = "localNetd"
	UpgradeTargetPeerNetd  UpgradeTarget = "peerNetd"
	UpgradeTargetServer    UpgradeTarget = "server"
)

func (t UpgradeTarget) Valid() bool {
	switch t {
	case UpgradeTargetApp, UpgradeTargetLocalNetd, UpgradeTargetPeerNetd, UpgradeTargetServer:
		return true
	default:
		return false
	}
}

func (t *UpgradeTarget) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "upgradeTarget")
	if err != nil {
		return err
	}
	target := UpgradeTarget(v)
	if !target.Valid() {
		return fmt.Errorf("invalid upgradeTarget %q", v)
	}
	*t = target
	return nil
}

// ValidateUpgradePayload enforces valid UpgradeTarget and non-empty RequiredVersion on upgradeRequired errors.
func ValidateUpgradePayload(u *Upgrade) error {
	if u == nil {
		return errors.New("upgradeRequired error requires upgrade payload")
	}
	if !UpgradeTarget(u.Target).Valid() {
		return fmt.Errorf("invalid upgrade target %q", u.Target)
	}
	if strings.TrimSpace(u.RequiredVersion) == "" {
		return errors.New("upgrade payload requires non-empty requiredVersion")
	}
	return nil
}

// ValidateUpgradePayloadForTarget enforces that an upgradeRequired payload specifies the exact
// channel-directed UpgradeTarget (§3.1, §3.5 #19): e.g. "app" from coordination server, "peerNetd" from peer host.
func ValidateUpgradePayloadForTarget(u *Upgrade, expected UpgradeTarget) error {
	if err := ValidateUpgradePayload(u); err != nil {
		return err
	}
	if !expected.Valid() || UpgradeTarget(u.Target) != expected {
		return fmt.Errorf("upgrade target %q is invalid for this channel, want %q", u.Target, expected)
	}
	return nil
}

// CoordinatorErrorCode restricts coordination server errors to the frozen §3.5 Coord channel codes
// plus existing generic coordinator request/auth/internal error codes (§2.8 #5, §3.5).
type CoordinatorErrorCode string

const (
	// Coord-channel ACC codes (§3.5, 10 codes).
	CoordErrOnlineSessionClosed      CoordinatorErrorCode = "onlineSessionClosed"
	CoordErrAuthorizationUnavailable CoordinatorErrorCode = "authorizationUnavailable"
	CoordErrDevicePendingApproval    CoordinatorErrorCode = "devicePendingApproval"
	CoordErrDeviceRemoved            CoordinatorErrorCode = "deviceRemoved"
	CoordErrGrantExpired             CoordinatorErrorCode = "grantExpired"
	CoordErrImpactChanged            CoordinatorErrorCode = "impactChanged"
	CoordErrPrivacyModeConflict      CoordinatorErrorCode = "privacyModeConflict"
	CoordErrTOTPRequired             CoordinatorErrorCode = "totpRequired"
	CoordErrTwoFactorRequired        CoordinatorErrorCode = "twoFactorRequired"
	CoordErrUpgradeRequired          CoordinatorErrorCode = "upgradeRequired"

	// Existing generic coordinator codes referenced by ACC-00-interface.md (e.g. §2.8 #5 400 invalidRequest).
	CoordErrInvalidRequest CoordinatorErrorCode = "invalidRequest"
	CoordErrAuthRequired   CoordinatorErrorCode = "authRequired"
	CoordErrAuthFailed     CoordinatorErrorCode = "authFailed"
	CoordErrInternal       CoordinatorErrorCode = "internal"
)

func (c CoordinatorErrorCode) Valid() bool {
	switch c {
	case CoordErrOnlineSessionClosed, CoordErrAuthorizationUnavailable,
		CoordErrDevicePendingApproval, CoordErrDeviceRemoved, CoordErrGrantExpired,
		CoordErrImpactChanged, CoordErrPrivacyModeConflict, CoordErrTOTPRequired,
		CoordErrTwoFactorRequired, CoordErrUpgradeRequired,
		CoordErrInvalidRequest, CoordErrAuthRequired, CoordErrAuthFailed, CoordErrInternal:
		return true
	default:
		return false
	}
}

func (c *CoordinatorErrorCode) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "coordinatorErrorCode")
	if err != nil {
		return err
	}
	code := CoordinatorErrorCode(v)
	if !code.Valid() {
		return fmt.Errorf("invalid coordinatorErrorCode %q", v)
	}
	*c = code
	return nil
}

// CoordinatorErrorResponse is the structured error envelope returned by the coordination server (§3.5).
type CoordinatorErrorResponse struct {
	Code    CoordinatorErrorCode `json:"code"`
	Reason  string               `json:"reason,omitempty"`
	Message string               `json:"message"`
	Upgrade *Upgrade             `json:"upgrade,omitempty"`
}

func (e CoordinatorErrorResponse) Validate() error {
	if !e.Code.Valid() {
		return fmt.Errorf("invalid coordinator error code %q", e.Code)
	}
	if strings.TrimSpace(e.Message) == "" {
		return errors.New("coordinator error requires non-empty message")
	}
	if e.Code == CoordErrUpgradeRequired {
		return ValidateUpgradePayloadForTarget(e.Upgrade, UpgradeTargetApp)
	}
	if e.Upgrade != nil {
		return errors.New("coordinator error upgrade payload is only valid with code upgradeRequired")
	}
	return nil
}

func (e *CoordinatorErrorResponse) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"code": {}, "reason": {}, "message": {}, "upgrade": {},
	}); err != nil {
		return err
	}
	type alias CoordinatorErrorResponse
	var raw alias
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	out := CoordinatorErrorResponse(raw)
	if err := out.Validate(); err != nil {
		return err
	}
	*e = out
	return nil
}
