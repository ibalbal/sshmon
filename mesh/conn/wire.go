package conn

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"sshmon/mesh/sshcore"
)

// Exec stream binary frame types (1-byte type + 4-byte big-endian uint32 length).
// Types 1-3 preserve the legacy native_ssh_bridge.go protocol; type 4 adds RouteInfo JSON.
const (
	ExecFrameStdout byte = 1
	ExecFrameStderr byte = 2
	ExecFrameExit   byte = 3
	ExecFrameRoute  byte = 4
)

// Route notification and session metadata envelope markers for PTY control frames and monitor line streams.
const (
	PTYControlTypeRoute   = "route"
	PTYControlTypeSession = "session"
	MonitorLinePrefix     = "SM2\t"
	MonitorKindRoute      = "route"
)

// APIError is the unified HTTP error response body for /v1/conn/* endpoints and
// the optional error payload carried by SSE `state` events.
type APIError struct {
	Code      ErrorCode  `json:"code"`
	Message   string     `json:"message"`
	Retryable bool       `json:"retryable"`
	Stage     ErrorStage `json:"stage,omitempty"`
}

// ErrorCode is the frozen set of connection error codes (P1-00 §8 Q10).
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
	ErrCodePolicyDenied        ErrorCode = "policyDenied"
	ErrCodeMaxSessions         ErrorCode = "maxSessions"
	ErrCodeOpenSSHRequired     ErrorCode = "opensshRequired"
	ErrCodeOpenSSHUnsupported  ErrorCode = "opensshUnsupported"
	ErrCodeOutputLimitExceeded ErrorCode = "outputLimitExceeded"
	ErrCodeScriptTooLarge      ErrorCode = "scriptTooLarge"
	ErrCodeSessionNotFound     ErrorCode = "sessionNotFound"
	ErrCodeTrustReadOnly       ErrorCode = "trustReadOnly"
	ErrCodeInvalidRequest      ErrorCode = "invalidRequest"
	ErrCodeInternal            ErrorCode = "internal"
)

// Valid reports whether c is one of the frozen codes.
func (c ErrorCode) Valid() bool {
	switch c {
	case ErrCodeAuthRequired, ErrCodeAuthFailed, ErrCodeHostKeyUnknown, ErrCodeHostKeyChanged,
		ErrCodeHostKeyRevoked, ErrCodeCancelled, ErrCodeTimedOut, ErrCodeUnreachable,
		ErrCodeRouteUnavailable, ErrCodePolicyDenied, ErrCodeMaxSessions, ErrCodeOpenSSHRequired,
		ErrCodeOpenSSHUnsupported, ErrCodeOutputLimitExceeded, ErrCodeScriptTooLarge,
		ErrCodeSessionNotFound, ErrCodeTrustReadOnly, ErrCodeInvalidRequest, ErrCodeInternal:
		return true
	}
	return false
}

// Retryable reports the frozen retry classification for c.
func (c ErrorCode) Retryable() bool {
	switch c {
	case ErrCodeAuthRequired, ErrCodeAuthFailed, ErrCodeHostKeyUnknown, ErrCodeHostKeyChanged,
		ErrCodeHostKeyRevoked, ErrCodeInvalidRequest, ErrCodeOpenSSHRequired, ErrCodeOpenSSHUnsupported,
		ErrCodeScriptTooLarge, ErrCodeOutputLimitExceeded, ErrCodeSessionNotFound, ErrCodeCancelled,
		ErrCodeTrustReadOnly, ErrCodePolicyDenied:
		return false
	}
	return true
}

// UnmarshalJSON rejects unknown codes.
func (c *ErrorCode) UnmarshalJSON(data []byte) error {
	var s string
	if err := json.Unmarshal(data, &s); err != nil {
		return fmt.Errorf("error code must be a JSON string: %w", err)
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
	StageChannel      ErrorStage = "channel"
)

// UnmarshalJSON rejects unknown stages.
func (s *ErrorStage) UnmarshalJSON(data []byte) error {
	var v string
	if err := json.Unmarshal(data, &v); err != nil {
		return fmt.Errorf("error stage must be a JSON string: %w", err)
	}
	switch ErrorStage(v) {
	case StageRoute, StageTCP, StageHandshake, StageHostIdentity, StageAuth, StageChannel:
		*s = ErrorStage(v)
		return nil
	}
	return fmt.Errorf("invalid error stage %q", v)
}

func (e APIError) Error() string {
	if e.Code == "" {
		return e.Message
	}
	return string(e.Code) + ": " + e.Message
}

// StreamKind identifies stream types opened via POST /v1/conn/ticket and
// upgraded via GET /v1/conn/stream/{kind}?ticket=.
// Port forwarding does not use tickets; it uses /v1/conn/forwards/{status,sync}.
type StreamKind string

const (
	StreamKindPTY     StreamKind = "pty"
	StreamKindExec    StreamKind = "exec"
	StreamKindSFTP    StreamKind = "sftp"
	StreamKindMonitor StreamKind = "monitor"
)

// Valid reports whether k is one of pty/exec/sftp/monitor.
func (k StreamKind) Valid() bool {
	switch k {
	case StreamKindPTY, StreamKindExec, StreamKindSFTP, StreamKindMonitor:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into StreamKind.
func (k *StreamKind) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "stream kind")
	if err != nil {
		return err
	}
	v := StreamKind(s)
	if !v.Valid() {
		return fmt.Errorf("invalid stream kind %q", s)
	}
	*k = v
	return nil
}

// PTYResumeOptions resumes a managed persistent PTY session from ResumeOffset.
type PTYResumeOptions struct {
	PTYSessionID string `json:"ptySessionId"`
	ResumeOffset uint64 `json:"resumeOffset"`
}

// PTYTicketOptions configures a PTY stream ticket.
type PTYTicketOptions struct {
	Cols   int               `json:"cols"`
	Rows   int               `json:"rows"`
	Term   string            `json:"term"`
	Resume *PTYResumeOptions `json:"resume,omitempty"`
}

// ExecTicketOptions configures a one-shot exec stream ticket.
type ExecTicketOptions struct {
	Command        string `json:"command"`
	TimeoutSeconds int    `json:"timeoutSeconds,omitempty"`
}

// MonitorTicketOptions configures a host metrics monitor stream ticket.
type MonitorTicketOptions struct {
	Script                string `json:"script,omitempty"`
	BasicScript           string `json:"basicScript,omitempty"`
	SlowScript            string `json:"slowScript,omitempty"`
	DetailInitiallyActive bool   `json:"detailInitiallyActive"`
}

// TicketRequest is the JSON request body for POST /v1/conn/ticket.
// SFTP tickets supply no additional option struct.
type TicketRequest struct {
	Target  Target                `json:"target"`
	Kind    StreamKind            `json:"kind"`
	PTY     *PTYTicketOptions     `json:"pty,omitempty"`
	Exec    *ExecTicketOptions    `json:"exec,omitempty"`
	Monitor *MonitorTicketOptions `json:"monitor,omitempty"`
	// Interactive defaults to true; false fails fast with authRequired /
	// hostKeyUnknown instead of raising prompts.
	Interactive *bool `json:"interactive,omitempty"`
}

// TicketResponse is the JSON response body for POST /v1/conn/ticket.
// SessionID is generated by netd and correlates prompts, route updates, and state events.
type TicketResponse struct {
	Ticket    string    `json:"ticket"`
	SessionID string    `json:"sessionId"`
	ExpiresAt time.Time `json:"expiresAt"`
	Plan      RoutePlan `json:"plan"`
}

// StreamParameters snapshots path/query parameters for GET /v1/conn/stream/{kind}?ticket=.
// Real HTTP requests pass kind in the URL path and ticket in the query string with no body.
type StreamParameters struct {
	Kind   StreamKind `json:"kind"`
	Ticket string     `json:"ticket"`
}

// ExecExitPayload is the JSON payload carried by ExecFrameExit (frame type 3).
type ExecExitPayload struct {
	ExitCode int    `json:"exitCode"`
	Error    string `json:"error,omitempty"`
}

// PTYRouteControlMessage is the JSON payload carried inside proto.PTYFrameControl
// (frame type 8) when announcing an initial route or a route change on a PTY stream.
type PTYRouteControlMessage struct {
	Type  string    `json:"type"` // Always "route" (PTYControlTypeRoute).
	Route RouteInfo `json:"route"`
}

// PTYSessionControlMessage is the JSON payload carried inside proto.PTYFrameControl
// (frame type 8) once before the first route frame to report persistent PTY metadata (P1-00 §9 Q21).
type PTYSessionControlMessage struct {
	Type         string `json:"type"`                   // Always "session" (PTYControlTypeSession).
	PTYSessionID string `json:"ptySessionId,omitempty"` // Omitted for unmanaged non-persistent sessions.
	Resumed      bool   `json:"resumed"`
}

// MonitorRouteMessage is the JSON payload emitted as `SM2\t<json>\n` on a monitor
// stream when announcing an initial route or a route change.
type MonitorRouteMessage struct {
	Kind  string    `json:"kind"` // Always "route" (MonitorKindRoute).
	Route RouteInfo `json:"route"`
}

// SSEEventType identifies the `event:` field emitted by GET /v1/conn/events.
type SSEEventType string

const (
	SSEEventPrompt       SSEEventType = "prompt"
	SSEEventRoute        SSEEventType = "route"
	SSEEventState        SSEEventType = "state"
	SSEEventPromptClosed SSEEventType = "promptClosed"
)

// Valid reports whether t is prompt, route, or state.
func (t SSEEventType) Valid() bool {
	switch t {
	case SSEEventPrompt, SSEEventRoute, SSEEventState, SSEEventPromptClosed:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into SSEEventType.
func (t *SSEEventType) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "sse event type")
	if err != nil {
		return err
	}
	v := SSEEventType(s)
	if !v.Valid() {
		return fmt.Errorf("invalid sse event type %q", s)
	}
	*t = v
	return nil
}

// SessionState identifies the lifecycle state emitted in SSE `state` events.
type SessionState string

const (
	SessionStateConnecting   SessionState = "connecting"
	SessionStateConnected    SessionState = "connected"
	SessionStateReconnecting SessionState = "reconnecting"
	SessionStateFailed       SessionState = "failed"
	SessionStateClosed       SessionState = "closed"
)

// Valid reports whether s is one of the 5 frozen SessionState values.
func (s SessionState) Valid() bool {
	switch s {
	case SessionStateConnecting, SessionStateConnected, SessionStateReconnecting, SessionStateFailed, SessionStateClosed:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into SessionState.
func (s *SessionState) UnmarshalJSON(data []byte) error {
	raw, err := unmarshalStrictString(data, "session state")
	if err != nil {
		return err
	}
	v := SessionState(raw)
	if !v.Valid() {
		return fmt.Errorf("invalid session state %q", raw)
	}
	*s = v
	return nil
}

// PromptEvent is the SSE `data` JSON payload for `event: prompt` (always includes sessionId).
type PromptEvent = Prompt

// RouteEvent is the SSE `data` JSON payload for `event: route`.
type RouteEvent struct {
	SessionID string    `json:"sessionId"`
	Route     RouteInfo `json:"route"`
}

// StateEvent is the SSE `data` JSON payload for `event: state`.
type StateEvent struct {
	SessionID string       `json:"sessionId"`
	State     SessionState `json:"state"`
	Error     *APIError    `json:"error,omitempty"`
	// Attempt and RetryInSeconds are set while reconnecting (attempt starts at 1).
	Attempt        int `json:"attempt,omitempty"`
	RetryInSeconds int `json:"retryInSeconds,omitempty"`
	// ExitCode is set on closed when the remote process exited (0 = no reconnect).
	ExitCode *int `json:"exitCode,omitempty"`
}

// PromptClosedReason says why a pending prompt went away.
type PromptClosedReason string

const (
	PromptClosedAnswered  PromptClosedReason = "answered"
	PromptClosedTimedOut  PromptClosedReason = "timedOut"
	PromptClosedCancelled PromptClosedReason = "cancelled"
)

// UnmarshalJSON rejects unknown reasons.
func (r *PromptClosedReason) UnmarshalJSON(data []byte) error {
	var v string
	if err := json.Unmarshal(data, &v); err != nil {
		return fmt.Errorf("promptClosed reason must be a JSON string: %w", err)
	}
	switch PromptClosedReason(v) {
	case PromptClosedAnswered, PromptClosedTimedOut, PromptClosedCancelled:
		*r = PromptClosedReason(v)
		return nil
	}
	return fmt.Errorf("invalid promptClosed reason %q", v)
}

// PromptClosedEvent is the SSE `promptClosed` payload.
type PromptClosedEvent struct {
	PromptID  string             `json:"promptId"`
	SessionID string             `json:"sessionId"`
	Reason    PromptClosedReason `json:"reason"`
}

// PromptReason validates the optional PromptRespondRequest.Reason field ("" or "cancelled").
type PromptReason string

const (
	PromptReasonNone      PromptReason = ""
	PromptReasonCancelled PromptReason = "cancelled"
)

// Valid reports whether r is "" or "cancelled".
func (r PromptReason) Valid() bool {
	return r == PromptReasonNone || r == PromptReasonCancelled
}

// UnmarshalJSON rejects non-string values or unrecognized cancel reasons.
func (r *PromptReason) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "prompt reason")
	if err != nil {
		return err
	}
	v := PromptReason(strings.TrimSpace(s))
	if !v.Valid() {
		return fmt.Errorf("%w: %q", ErrInvalidPromptReason, s)
	}
	*r = v
	return nil
}

// PromptRespondRequest is the JSON request body for POST /v1/conn/prompts/{id}.
// The path {id} is authoritative: promptId may be omitted from the body, and if
// present with a different value handlers must return HTTP 400.
type PromptRespondRequest struct {
	PromptID string       `json:"promptId,omitempty"`
	Accepted bool         `json:"accepted"`
	Secret   string       `json:"secret,omitempty"`
	Remember bool         `json:"remember,omitempty"`
	Answers  []string     `json:"answers,omitempty"`
	Reason   PromptReason `json:"reason,omitempty"`
}

// ToPromptAnswer resolves the authoritative pathID against the optional body PromptID.
func (r PromptRespondRequest) ToPromptAnswer(pathID string) (PromptAnswer, error) {
	pid := strings.TrimSpace(pathID)
	bodyID := strings.TrimSpace(r.PromptID)
	if pid == "" {
		return PromptAnswer{}, fmt.Errorf("%w: empty path id", ErrPromptIDMismatch)
	}
	if bodyID != "" && bodyID != pid {
		return PromptAnswer{}, fmt.Errorf("%w: body %q != path %q", ErrPromptIDMismatch, bodyID, pid)
	}
	reason := PromptReason(strings.TrimSpace(string(r.Reason)))
	if !reason.Valid() {
		return PromptAnswer{}, fmt.Errorf("%w: %q", ErrInvalidPromptReason, r.Reason)
	}
	var answers []string
	if r.Answers != nil {
		answers = append([]string(nil), r.Answers...)
	}
	return PromptAnswer{
		PromptID: pid,
		Accepted: r.Accepted,
		Secret:   r.Secret,
		Remember: r.Remember,
		Answers:  answers,
		Reason:   string(reason),
	}, nil
}

// TrustAcceptRequest is the JSON request body for POST /v1/conn/trust (returns 204).
// Set Replace=true only after explicit user confirmation when replacing a changed host key.
type TrustAcceptRequest struct {
	Host      string `json:"host"`
	Port      int    `json:"port"`
	PublicKey string `json:"publicKey"`
	Replace   bool   `json:"replace"`
}

// TrustDeleteQuery snapshots URL query parameters for DELETE /v1/conn/trust?host=&port= (returns 204).
// Real HTTP DELETE requests carry host and port in the query string with no body.
type TrustDeleteQuery struct {
	Host string `json:"host"`
	Port int    `json:"port"`
}

// EnvironmentRequest is the JSON request body for POST /v1/conn/environment (returns 204).
type EnvironmentRequest struct {
	Event EnvEvent `json:"event"`
}

// Preferences is the JSON payload for GET and PUT /v1/conn/preferences.
type Preferences struct {
	BypassTUN bool                      `json:"bypassTUN"`
	PerHost   map[string]BypassOverride `json:"perHost"`
	// BypassTUNSupported is response-only (PlatformCaps.BypassTUN); ignored on PUT.
	BypassTUNSupported bool `json:"bypassTUNSupported"`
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
	ServerID    string                    `json:"serverId"`
	Target      *Target                   `json:"target,omitempty"`
	Rules       []sshcore.PortForwardRule `json:"rules"`
	SessionID   string                    `json:"sessionId,omitempty"`
	Interactive *bool                     `json:"interactive,omitempty"`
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
	Target         Target `json:"target"`
	SessionID      string `json:"sessionId,omitempty"`
	TimeoutSeconds int    `json:"timeoutSeconds,omitempty"`
	Interactive    *bool  `json:"interactive,omitempty"`
}

// TestResponse is the JSON response body for POST /v1/conn/test.
type TestResponse = sshcore.ProbeReport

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
	Target      Target `json:"target"`
	PublicKey   string `json:"publicKey"`
	SessionID   string `json:"sessionId,omitempty"`
	Interactive *bool  `json:"interactive,omitempty"`
}

// DeployKeyResponse is the JSON response body for POST /v1/conn/deploy-key.
type DeployKeyResponse = sshcore.DeployKeyResult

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
