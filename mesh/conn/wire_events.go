package conn

import (
	"fmt"
)

// SSEEventType identifies the `event:` field emitted by GET /v1/conn/events.
type SSEEventType string

const (
	SSEEventPTYSession        SSEEventType = "ptySession"
	SSEEventPTYSessionRemoved SSEEventType = "ptySessionRemoved"
	SSEEventAuthResult        SSEEventType = "authResult"
	SSEEventPrompt            SSEEventType = "prompt"
	SSEEventRoute             SSEEventType = "route"
	SSEEventState             SSEEventType = "state"
	SSEEventPromptClosed      SSEEventType = "promptClosed"
	SSEEventSnapshot          SSEEventType = "snapshot"
	SSEEventSnapshotEnd       SSEEventType = "snapshotEnd"
	SSEEventDaemonStatus      SSEEventType = "daemonStatus"
)

// Valid reports whether t is a connection SSE event type.
func (t SSEEventType) Valid() bool {
	switch t {
	case SSEEventAuthResult, SSEEventPTYSession, SSEEventPTYSessionRemoved, SSEEventPrompt, SSEEventRoute, SSEEventState, SSEEventPromptClosed, SSEEventSnapshot, SSEEventSnapshotEnd, SSEEventDaemonStatus:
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

// SnapshotBoundary is the shared SSE payload for snapshot and snapshotEnd.
type SnapshotBoundary struct {
	Epoch string `json:"epoch"`
}

// DaemonStatusEvent invalidates /v1/status. The revision is scoped to the event epoch.
type DaemonStatusEvent struct {
	Revision uint64 `json:"revision"`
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

// CredentialPrompt is private to the selected provider. The requesting
// records and revision let it check its own active authentication snapshot.
type CredentialPrompt struct {
	PromptID           string           `json:"promptId"`
	Kind               string           `json:"kind"`
	FlightID           string           `json:"flightId"`
	AttemptID          string           `json:"attemptId"`
	RequestIDs         []string         `json:"requestIds"`
	ServerID           string           `json:"serverId"`
	Endpoint           ProviderEndpoint `json:"endpoint"`
	CredentialRevision string           `json:"credentialRevision"`
	Need               []string         `json:"need"`
}
