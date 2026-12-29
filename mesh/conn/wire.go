package conn

import (
	"bytes"
	"encoding/json"
	"fmt"

	"sshmon/mesh/sshcore"
)

// ErrorCode is the frozen set of connection and ACC error codes (P1-00 §8 Q10, ACC-00-interface.md §3.5).
type ErrorCode string

const (
	ErrCodeAuthRequired        ErrorCode = "authRequired"
	ErrCodeAuthFailed          ErrorCode = "authFailed"
	ErrCodeHostKeyUnknown      ErrorCode = "hostKeyUnknown"
	ErrCodeHostKeyChanged      ErrorCode = "hostKeyChanged"
	ErrCodeHostKeyRevoked      ErrorCode = "hostKeyRevoked"
	ErrCodeCancelled           ErrorCode = "cancelled"
	ErrCodeTimedOut            ErrorCode = "timedOut"
	ErrCodeUnreachable         ErrorCode = "unreachable"
	ErrCodeRouteUnavailable    ErrorCode = "routeUnavailable"
	ErrCodeUpgradeRequired     ErrorCode = "upgradeRequired"
	ErrCodePolicyDenied        ErrorCode = "policyDenied"
	ErrCodeMaxSessions         ErrorCode = "maxSessions"
	ErrCodeOpenSSHRequired     ErrorCode = "opensshRequired"
	ErrCodeOpenSSHUnsupported  ErrorCode = "opensshUnsupported"
	ErrCodeOutputLimitExceeded ErrorCode = "outputLimitExceeded"
	ErrCodeScriptTooLarge      ErrorCode = "scriptTooLarge"
	ErrCodeSessionNotFound     ErrorCode = "sessionNotFound"
	ErrCodeSessionTerminated   ErrorCode = "sessionTerminated"
	ErrCodeTrustReadOnly       ErrorCode = "trustReadOnly"
	ErrCodeInvalidRequest      ErrorCode = "invalidRequest"
	// ErrCodeHelloRequired: this netd does not know the client instance. The
	// middleware returns it before any handler runs, so the request did not execute.
	ErrCodeHelloRequired ErrorCode = "helloRequired"
	ErrCodeInternal      ErrorCode = "internal"

	// ACC error codes (18 new + existing upgradeRequired = 19 frozen ACC codes, §3.5).
	ErrCodeOffline                  ErrorCode = "offline"
	ErrCodeOnlineSessionClosed      ErrorCode = "onlineSessionClosed"
	ErrCodeAuthorizationUnavailable ErrorCode = "authorizationUnavailable"
	ErrCodeAuthorizationStale       ErrorCode = "authorizationStale"
	ErrCodeDevicePendingApproval    ErrorCode = "devicePendingApproval"
	ErrCodeDeviceRemoved            ErrorCode = "deviceRemoved"
	ErrCodeAccessDenied             ErrorCode = "accessDenied"
	ErrCodeAccessRevoked            ErrorCode = "accessRevoked"
	ErrCodeGrantExpired             ErrorCode = "grantExpired"
	ErrCodeResourceScopeMismatch    ErrorCode = "resourceScopeMismatch"
	ErrCodeConfirmationExpired      ErrorCode = "confirmationExpired"
	ErrCodeInteractionUnavailable   ErrorCode = "interactionUnavailable"
	ErrCodeAccessLimitReached       ErrorCode = "accessLimitReached"
	ErrCodeResumeUnavailable        ErrorCode = "resumeUnavailable"
	ErrCodeImpactChanged            ErrorCode = "impactChanged"
	ErrCodePrivacyModeConflict      ErrorCode = "privacyModeConflict"
	ErrCodeTOTPRequired             ErrorCode = "totpRequired"
	ErrCodeTwoFactorRequired        ErrorCode = "twoFactorRequired"
)

// Valid reports whether c is one of the frozen codes.
func (c ErrorCode) Valid() bool {
	switch c {
	case ErrCodeAuthRequired, ErrCodeAuthFailed, ErrCodeHostKeyUnknown, ErrCodeHostKeyChanged,
		ErrCodeHostKeyRevoked, ErrCodeCancelled, ErrCodeTimedOut, ErrCodeUnreachable,
		ErrCodeRouteUnavailable, ErrCodeUpgradeRequired, ErrCodePolicyDenied, ErrCodeMaxSessions, ErrCodeOpenSSHRequired,
		ErrCodeOpenSSHUnsupported, ErrCodeOutputLimitExceeded, ErrCodeScriptTooLarge,
		ErrCodeSessionNotFound, ErrCodeSessionTerminated, ErrCodeTrustReadOnly, ErrCodeInvalidRequest, ErrCodeHelloRequired, ErrCodeInternal,
		ErrCodeOffline, ErrCodeOnlineSessionClosed, ErrCodeAuthorizationUnavailable, ErrCodeAuthorizationStale,
		ErrCodeDevicePendingApproval, ErrCodeDeviceRemoved, ErrCodeAccessDenied, ErrCodeAccessRevoked,
		ErrCodeGrantExpired, ErrCodeResourceScopeMismatch, ErrCodeConfirmationExpired, ErrCodeInteractionUnavailable,
		ErrCodeAccessLimitReached, ErrCodeResumeUnavailable, ErrCodeImpactChanged, ErrCodePrivacyModeConflict,
		ErrCodeTOTPRequired, ErrCodeTwoFactorRequired:
		return true
	default:
		return false
	}
}

// Retryable reports the frozen retry classification for c.
// Uses an explicit exhaustive switch so unknown codes always return false, and among the
// 19 ACC codes only authorizationUnavailable is retryable (§3.5).
func (c ErrorCode) Retryable() bool {
	switch c {
	case ErrCodeTimedOut, ErrCodeUnreachable, ErrCodeRouteUnavailable,
		ErrCodeMaxSessions, ErrCodeHelloRequired, ErrCodeInternal,
		ErrCodeAuthorizationUnavailable:
		return true
	case ErrCodeAuthRequired, ErrCodeAuthFailed, ErrCodeHostKeyUnknown, ErrCodeHostKeyChanged,
		ErrCodeHostKeyRevoked, ErrCodeInvalidRequest, ErrCodeOpenSSHRequired, ErrCodeOpenSSHUnsupported,
		ErrCodeScriptTooLarge, ErrCodeOutputLimitExceeded, ErrCodeSessionNotFound, ErrCodeSessionTerminated,
		ErrCodeCancelled, ErrCodeTrustReadOnly, ErrCodeUpgradeRequired, ErrCodePolicyDenied,
		ErrCodeOffline, ErrCodeOnlineSessionClosed, ErrCodeAuthorizationStale, ErrCodeDevicePendingApproval,
		ErrCodeDeviceRemoved, ErrCodeAccessDenied, ErrCodeAccessRevoked, ErrCodeGrantExpired,
		ErrCodeResourceScopeMismatch, ErrCodeConfirmationExpired, ErrCodeInteractionUnavailable,
		ErrCodeAccessLimitReached, ErrCodeResumeUnavailable, ErrCodeImpactChanged,
		ErrCodePrivacyModeConflict, ErrCodeTOTPRequired, ErrCodeTwoFactorRequired:
		return false
	default:
		return false
	}
}

// UnmarshalJSON rejects unknown or non-string codes.
func (c *ErrorCode) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "error code")
	if err != nil {
		return err
	}
	if !ErrorCode(s).Valid() {
		return fmt.Errorf("invalid error code %q", s)
	}
	*c = ErrorCode(s)
	return nil
}

// ErrorStage names the connection phase an error happened in.
type ErrorStage string

const (
	StageRoute        ErrorStage = "route"
	StageTCP          ErrorStage = "tcp"
	StageHandshake    ErrorStage = "handshake"
	StageHostIdentity ErrorStage = "hostIdentity"
	StageAuth         ErrorStage = "auth"
	StagePeer         ErrorStage = "peer"
	StageChannel      ErrorStage = "channel"
)

// UnmarshalJSON rejects unknown stages.
func (s *ErrorStage) UnmarshalJSON(data []byte) error {
	var v string
	if err := json.Unmarshal(data, &v); err != nil {
		return fmt.Errorf("error stage must be a JSON string: %w", err)
	}
	switch ErrorStage(v) {
	case StageRoute, StageTCP, StageHandshake, StageHostIdentity, StageAuth, StageChannel, StagePeer:
		*s = ErrorStage(v)
		return nil
	}
	return fmt.Errorf("invalid error stage %q", v)
}

// TrustAcceptRequest is the JSON request body for POST /v1/conn/trust (returns 204).
// Set Replace=true only after explicit user confirmation when replacing a changed host key.
type TrustAcceptRequest struct {
	Host      string `json:"host"`
	Port      int    `json:"port"`
	PublicKey string `json:"publicKey"`
	Replace   bool   `json:"replace"`
}

// TrustResetRequest is the JSON request body for DELETE /v1/conn/trust (returns 204).
type TrustResetRequest struct {
	Target ConnectionTarget `json:"target"`
}

// EnvironmentRequest is the JSON request body for POST /v1/conn/environment (returns 204).
type EnvironmentRequest struct {
	Event EnvEvent `json:"event"`
}

// Preferences is the JSON payload for GET and PUT /v1/conn/preferences.
type Preferences struct {
	// BypassTUN is the global Direct-SSH TUN bypass default (default false on desktop;
	// decoupled from MeshBypassTUN per HARD-P0-5 / ACC-00-interface.md §4.3).
	BypassTUN bool                      `json:"bypassTUN"`
	PerHost   map[string]BypassOverride `json:"perHost"`
	// BypassTUNSupported is response-only (PlatformCaps.BypassTUN); ignored on PUT.
	BypassTUNSupported bool `json:"bypassTUNSupported"`
	// MeshBypassTUN enables TUN bypass for global Mesh purposes (peer UDP, coordination
	// HTTP/WS, relay UDP/WSS, STUN, DNS). Completely decoupled from Direct-SSH BypassTUN
	// and PerHost overrides; defaults to false.
	MeshBypassTUN bool `json:"meshBypassTUN,omitempty"`
	// StrictEgress enforces fail-closed EgressBypassStrict (returns routeUnavailable instead
	// of falling back to OS/TUN when physical bind or authorized DNS fails). Defaults to false.
	StrictEgress bool `json:"strictEgress,omitempty"`
	// AllowPublicDNSFallback explicitly opts into third-party public DNS fallback
	// (223.5.5.5, 119.29.29.29, 1.1.1.1, 8.8.8.8) when bypassing Fake-IP TUN proxies. Defaults to false.
	AllowPublicDNSFallback bool `json:"allowPublicDNSFallback,omitempty"`
}

// ForwardsStatusQuery snapshots URL query parameters for GET /v1/conn/forwards/status?serverId=.
// Real HTTP GET requests pass serverId in the query string with no body.
type ForwardsStatusQuery struct {
	ServerID string `json:"serverId,omitempty"`
}

// ForwardsStatusResponse is the JSON response body for GET /v1/conn/forwards/status.
type ForwardsStatusResponse struct {
	OK       bool                        `json:"ok"`
	ServerID string                      `json:"serverId"`
	Statuses []sshcore.PortForwardStatus `json:"statuses"`
}

// ForwardsSyncRequest is the JSON request body for POST /v1/conn/forwards/sync.
type ForwardsSyncRequest struct {
	ServerID string            `json:"serverId"`
	Target   *ConnectionTarget `json:"target,omitempty"`

	RequestID            string                    `json:"requestId,omitempty"`
	QuickConnectActionID string                    `json:"quickConnectActionId,omitempty"`
	Rules                []sshcore.PortForwardRule `json:"rules"`
	SessionID            string                    `json:"sessionId,omitempty"`
	Interactive          *bool                     `json:"interactive,omitempty"`
}

// ForwardsSyncResponse is the JSON response body for POST /v1/conn/forwards/sync.
type ForwardsSyncResponse struct {
	OK       bool                        `json:"ok"`
	ServerID string                      `json:"serverId"`
	Statuses []sshcore.PortForwardStatus `json:"statuses"`
	Error    string                      `json:"error"`
}

// SessionCloseResponse is the JSON response body for POST /v1/conn/sessions/{sessionId}/close.
type SessionCloseResponse struct {
	OK     bool `json:"ok"`
	Closed bool `json:"closed"`
}

// TestRequest is the JSON request body for POST /v1/conn/test.
type TestRequest struct {
	Target ConnectionTarget `json:"target"`

	RequestID            string `json:"requestId,omitempty"`
	QuickConnectActionID string `json:"quickConnectActionId,omitempty"`
	SessionID            string `json:"sessionId,omitempty"`
	TimeoutSeconds       int    `json:"timeoutSeconds,omitempty"`
	Interactive          *bool  `json:"interactive,omitempty"`
}

// TestResponse is the JSON response body for POST /v1/conn/test.
type TestResponse struct {
	sshcore.ProbeReport
	Engine        Engine         `json:"engine,omitempty"`
	EngineReasons []EngineReason `json:"engineReasons"`
	Route         *RouteInfo     `json:"route,omitempty"`
}

// KeygenRequest is the JSON request body for POST /v1/conn/keygen.
type KeygenRequest struct {
	Comment   string `json:"comment"`
	SavePath  string `json:"savePath,omitempty"`
	Overwrite bool   `json:"overwrite,omitempty"`
}

// KeygenResponse is the JSON response body for POST /v1/conn/keygen.
type KeygenResponse = sshcore.GeneratedKeyPair

// DeployKeyRequest is the JSON request body for POST /v1/conn/deploy-key.
type DeployKeyRequest struct {
	Target ConnectionTarget `json:"target"`

	RequestID            string `json:"requestId,omitempty"`
	QuickConnectActionID string `json:"quickConnectActionId,omitempty"`
	PublicKey            string `json:"publicKey"`
	SessionID            string `json:"sessionId,omitempty"`
	Interactive          *bool  `json:"interactive,omitempty"`
}

// DeployKeyResponse is the JSON response body for POST /v1/conn/deploy-key.
type DeployKeyResponse struct {
	sshcore.DeployKeyResult
}

// CWDRequest is the JSON request body for POST /v1/conn/cwd.
type CWDRequest struct {
	SessionID string `json:"sessionId"`
}

// CWDResponse is the JSON response body for POST /v1/conn/cwd.
type CWDResponse struct {
	OK        bool   `json:"ok"`
	SessionID string `json:"sessionId"`
	CWD       string `json:"cwd"`
	Error     string `json:"error"`
}

// AgentsResponse is the JSON response body for GET /v1/conn/agents.
type AgentsResponse struct {
	OK     bool                           `json:"ok"`
	Agents []sshcore.AgentSocketCandidate `json:"agents"`
}

func unmarshalStrictString(data []byte, field string) (string, error) {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || trimmed[0] != '"' {
		return "", fmt.Errorf("%s must be a JSON string", field)
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err != nil {
		return "", fmt.Errorf("invalid %s: %w", field, err)
	}
	return s, nil
}

// SessionReconnect: POST /v1/conn/sessions/{sessionId}/reconnect, no body, 204.

// EvictResponse is returned by POST /v1/conn/servers/{serverId}/evict, which
// closes idle pooled connections for one server without touching active sessions.
type EvictResponse struct {
	OK       bool   `json:"ok"`
	ServerID string `json:"serverId"`
	Evicted  int    `json:"evicted"`
}
