package conn

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"

	"sshmon/mesh/proto"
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
	MonitorKindError      = "error"
)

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

// PTYAttachIntent controls role restoration on PTY resume (P2-00 §2 Clause 5).
type PTYAttachIntent string

const (
	PTYAttachIntentObserve PTYAttachIntent = "observe"
	PTYAttachIntentAuto    PTYAttachIntent = "auto"
)

// Valid reports whether i is one of observe/auto.
func (i PTYAttachIntent) Valid() bool {
	return i == PTYAttachIntentObserve || i == PTYAttachIntentAuto
}

// UnmarshalJSON decodes a strict JSON string into PTYAttachIntent.
func (i *PTYAttachIntent) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "PTY attach intent")
	if err != nil {
		return err
	}
	v := PTYAttachIntent(s)
	if !v.Valid() {
		return fmt.Errorf("invalid PTY attach intent %q", s)
	}
	*i = v
	return nil
}

// PTYResumeOptions resumes a managed persistent PTY session from ResumeOffset.
type PTYResumeOptions struct {
	PTYSessionID string          `json:"ptySessionId"`
	ResumeOffset uint64          `json:"resumeOffset"`
	AttachIntent PTYAttachIntent `json:"attachIntent"`
	ControlLease string          `json:"controlLease,omitempty"`
}

// UnmarshalJSON strictly decodes PTYResumeOptions, requiring attachIntent and
// rejecting empty controlLease or controlLease paired with non-auto intent.
func (r *PTYResumeOptions) UnmarshalJSON(data []byte) error {
	if err := checkExactResumeJSONKeys(data); err != nil {
		return err
	}
	var raw struct {
		PTYSessionID *string          `json:"ptySessionId"`
		ResumeOffset *uint64          `json:"resumeOffset"`
		AttachIntent *PTYAttachIntent `json:"attachIntent"`
		ControlLease *string          `json:"controlLease,omitempty"`
	}
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if err := d.Decode(&raw); err != nil {
		return err
	}
	var trailing any
	if err := d.Decode(&trailing); err != io.EOF {
		return errors.New("unexpected trailing JSON token")
	}
	if raw.PTYSessionID == nil {
		return errors.New("PTY resume missing ptySessionId")
	}
	if raw.ResumeOffset == nil {
		return errors.New("PTY resume missing resumeOffset")
	}
	if raw.AttachIntent == nil || !raw.AttachIntent.Valid() {
		return errors.New("PTY resume requires attachIntent observe or auto")
	}
	var lease string
	if raw.ControlLease != nil {
		if *raw.ControlLease == "" {
			return errors.New("PTY resume controlLease must be non-empty when present")
		}
		if *raw.AttachIntent != PTYAttachIntentAuto {
			return errors.New("PTY resume controlLease requires attachIntent auto")
		}
		lease = *raw.ControlLease
	}
	*r = PTYResumeOptions{
		PTYSessionID: *raw.PTYSessionID,
		ResumeOffset: *raw.ResumeOffset,
		AttachIntent: *raw.AttachIntent,
		ControlLease: lease,
	}
	return nil
}

func checkExactResumeJSONKeys(data []byte) error {
	allowed := map[string]struct{}{
		"ptySessionId": {}, "resumeOffset": {}, "attachIntent": {}, "controlLease": {},
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return err
	}
	if delim, ok := tok.(json.Delim); !ok || delim != '{' {
		return errors.New("PTY resume must be a JSON object")
	}
	seen := make(map[string]struct{}, len(allowed))
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return err
		}
		key, ok := keyTok.(string)
		if !ok {
			return errors.New("PTY resume invalid JSON key")
		}
		if _, ok := allowed[key]; !ok {
			return fmt.Errorf("json: unknown field %q", key)
		}
		if _, dup := seen[key]; dup {
			return fmt.Errorf("duplicate PTY resume JSON key %q", key)
		}
		seen[key] = struct{}{}
		var skip json.RawMessage
		if err := dec.Decode(&skip); err != nil {
			return err
		}
	}
	_, err = dec.Token()
	return err
}

// PTYTicketOptions configures a PTY stream ticket.
type PTYTicketOptions struct {
	Name   string            `json:"name,omitempty"`
	Labels map[string]string `json:"labels,omitempty"`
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
	Target ConnectionTarget `json:"target"`

	RequestID            string                `json:"requestId,omitempty"`
	QuickConnectActionID string                `json:"quickConnectActionId,omitempty"`
	Kind                 StreamKind            `json:"kind"`
	PTY                  *PTYTicketOptions     `json:"pty,omitempty"`
	Exec                 *ExecTicketOptions    `json:"exec,omitempty"`
	Monitor              *MonitorTicketOptions `json:"monitor,omitempty"`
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
	ExitCode *int      `json:"exitCode,omitempty"`
	Error    *APIError `json:"error,omitempty"`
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
	Type            string                `json:"type"`                   // Always "session" (PTYControlTypeSession).
	PTYSessionID    string                `json:"ptySessionId,omitempty"` // Omitted for unmanaged non-persistent sessions.
	Resumed         bool                  `json:"resumed"`
	ReplayFrom      uint64                `json:"replayFrom"`
	ReplayUntil     uint64                `json:"replayUntil"`
	ShellGeneration uint64                `json:"shellGeneration"`
	Control         proto.PTYControlState `json:"control"`
	AccessScope     proto.PTYAccessScope  `json:"accessScope,omitempty"`
}

// UnmarshalJSON strictly decodes PTYSessionControlMessage and enforces required bounds.
func (m *PTYSessionControlMessage) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type            string                 `json:"type"`
		PTYSessionID    string                 `json:"ptySessionId,omitempty"`
		Resumed         *bool                  `json:"resumed"`
		ReplayFrom      *uint64                `json:"replayFrom"`
		ReplayUntil     *uint64                `json:"replayUntil"`
		ShellGeneration *uint64                `json:"shellGeneration"`
		Control         *proto.PTYControlState `json:"control"`
		AccessScope     proto.PTYAccessScope   `json:"accessScope,omitempty"`
	}
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if err := d.Decode(&raw); err != nil {
		return err
	}
	var trailing any
	if err := d.Decode(&trailing); err != io.EOF {
		return errors.New("unexpected trailing JSON token")
	}
	if raw.Type != PTYControlTypeSession {
		return fmt.Errorf("unexpected session control type %q", raw.Type)
	}
	if raw.Resumed == nil {
		return errors.New("session control missing resumed")
	}
	if raw.ReplayFrom == nil {
		return errors.New("session control missing replayFrom")
	}
	if raw.ReplayUntil == nil {
		return errors.New("session control missing replayUntil")
	}
	if *raw.ReplayUntil < *raw.ReplayFrom {
		return fmt.Errorf("session control replayUntil (%d) < replayFrom (%d)", *raw.ReplayUntil, *raw.ReplayFrom)
	}
	if raw.ShellGeneration == nil || *raw.ShellGeneration == 0 {
		return errors.New("session control requires shellGeneration > 0")
	}
	if raw.Control == nil {
		return errors.New("session control missing control")
	}
	*m = PTYSessionControlMessage{
		Type:            raw.Type,
		PTYSessionID:    raw.PTYSessionID,
		Resumed:         *raw.Resumed,
		ReplayFrom:      *raw.ReplayFrom,
		ReplayUntil:     *raw.ReplayUntil,
		ShellGeneration: *raw.ShellGeneration,
		Control:         *raw.Control,
		AccessScope:     raw.AccessScope,
	}
	return nil
}

// MonitorRouteMessage is the JSON payload emitted as `SM2\t<json>\n` on a monitor
// stream when announcing an initial route or a route change.
type MonitorRouteMessage struct {
	Kind  string    `json:"kind"` // Always "route" (MonitorKindRoute).
	Route RouteInfo `json:"route"`
}

// MonitorErrorMessage reports why the monitor stream ended.
type MonitorErrorMessage struct {
	Kind  string   `json:"kind"` // Always "error" (MonitorKindError).
	Error APIError `json:"error"`
}
