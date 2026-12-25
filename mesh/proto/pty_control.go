package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"unicode/utf8"
)

const (
	PTYControlSession            = "session"
	PTYControlReplayBoundary     = "replayBoundary"
	PTYControlOutputGeneration   = "outputGeneration"
	PTYControlOutputSize         = "outputSize"
	PTYControlAckShellGeneration = "ackShellGeneration"
	PTYControlCloseDenied        = "closeDenied"

	MaxPTYCloseRequestIDBytes = 64
	MaxPTYHostReasonBytes     = 1024
)

// PTYControlPayload is carried inside PTYFrameControl (type = 8).
type PTYControlPayload struct {
	Type                 string              `json:"type"`
	ShellGeneration      uint64              `json:"shellGeneration,omitempty"`
	Bytes                int                 `json:"bytes,omitempty"`
	WriteMode            string              `json:"writeMode,omitempty"`
	ControllerID         uint64              `json:"controllerId,omitempty"`
	ControllerNodeID     string              `json:"controllerNodeId,omitempty"`
	ControllerDeviceName string              `json:"controllerDeviceName,omitempty"`
	Reason               string              `json:"reason,omitempty"`
	YourAttachmentID     uint64              `json:"yourAttachmentId,omitempty"`
	YourRole             string              `json:"yourRole,omitempty"`
	ControlLease         string              `json:"controlLease,omitempty"`
	Cols                 uint16              `json:"cols,omitempty"`
	Rows                 uint16              `json:"rows,omitempty"`
	BaseOffset           uint64              `json:"baseOffset,omitempty"`
	CurrentOffset        uint64              `json:"currentOffset,omitempty"`
	RecoveryBytes        int                 `json:"recoveryBytes,omitempty"`
	Attachments          []PTYAttachmentInfo `json:"attachments,omitempty"`
}

// ValidPTYCloseRequestID reports whether id is a valid non-empty close request ID (1..64 UTF-8 bytes).
func ValidPTYCloseRequestID(id string) bool {
	return len(id) > 0 && len(id) <= MaxPTYCloseRequestIDBytes
}

// CapPTYReasonUTF8 caps host-generated reason text to at most 1 KiB on a valid UTF-8 character boundary.
func CapPTYReasonUTF8(reason string) string {
	if len(reason) <= MaxPTYHostReasonBytes {
		return reason
	}
	cut := 0
	for cut < len(reason) {
		_, size := utf8.DecodeRuneInString(reason[cut:])
		if size == 0 || cut+size > MaxPTYHostReasonBytes {
			break
		}
		cut += size
	}
	return reason[:cut]
}

// PTYAccessScope identifies the authenticated caller's ownership scope on the
// host running the PTY session. Empty means the host could not verify scope.
type PTYAccessScope string

const (
	PTYAccessScopeOwner PTYAccessScope = "owner"
	PTYAccessScopeGuest PTYAccessScope = "guest"
)

// Valid reports whether s is one of the frozen access scopes ("owner" or "guest").
func (s PTYAccessScope) Valid() bool {
	return s == PTYAccessScopeOwner || s == PTYAccessScopeGuest
}

// UnmarshalJSON decodes a strict JSON string into PTYAccessScope.
func (s *PTYAccessScope) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || trimmed[0] != '"' {
		return errors.New("accessScope must be a JSON string")
	}
	var v string
	if err := json.Unmarshal(trimmed, &v); err != nil {
		return fmt.Errorf("invalid accessScope: %w", err)
	}
	scope := PTYAccessScope(v)
	if !scope.Valid() {
		return fmt.Errorf("invalid accessScope %q", v)
	}
	*s = scope
	return nil
}

// PTYControlState captures an attachment's initial or updated write-arbitration state.
type PTYControlState struct {
	Role                 string `json:"role"`
	WriteMode            string `json:"writeMode"`
	ControllerDeviceName string `json:"controllerDeviceName,omitempty"`
	ControlLease         string `json:"controlLease,omitempty"`
}

// Valid reports whether c carries frozen role, writeMode, and lease invariants.
func (c PTYControlState) Valid() bool {
	roleOK := c.Role == PTYRoleController || c.Role == PTYRoleObserver
	modeOK := c.WriteMode == PTYWriteModeExclusive || c.WriteMode == PTYWriteModeShared
	leaseOK := c.ControlLease == "" || c.Role == PTYRoleController
	return roleOK && modeOK && leaseOK
}

// UnmarshalJSON strictly decodes PTYControlState and validates role/writeMode/controlLease.
func (c *PTYControlState) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"role": {}, "writeMode": {}, "controllerDeviceName": {}, "controlLease": {},
	}); err != nil {
		return err
	}
	var raw struct {
		Role                 string  `json:"role"`
		WriteMode            string  `json:"writeMode"`
		ControllerDeviceName string  `json:"controllerDeviceName,omitempty"`
		ControlLease         *string `json:"controlLease,omitempty"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	var lease string
	if raw.ControlLease != nil {
		if *raw.ControlLease == "" {
			return errors.New("PTY controlLease must be non-empty when present")
		}
		lease = *raw.ControlLease
	}
	state := PTYControlState{
		Role:                 raw.Role,
		WriteMode:            raw.WriteMode,
		ControllerDeviceName: raw.ControllerDeviceName,
		ControlLease:         lease,
	}
	if !state.Valid() {
		return fmt.Errorf("invalid PTY control state: role=%q writeMode=%q hasLease=%v", state.Role, state.WriteMode, lease != "")
	}
	*c = state
	return nil
}

// PTYReplayBoundaryPayload is sent on in-stream peer reattach before the route frame.
// CurrentOffset is always encoded explicitly, including 0.
type PTYReplayBoundaryPayload struct {
	Type            string          `json:"type"`
	CurrentOffset   uint64          `json:"currentOffset"`
	ShellGeneration uint64          `json:"shellGeneration"`
	Control         PTYControlState `json:"control"`
}

// UnmarshalJSON strictly decodes PTYReplayBoundaryPayload with required fields.
func (p *PTYReplayBoundaryPayload) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type            string           `json:"type"`
		CurrentOffset   *uint64          `json:"currentOffset"`
		ShellGeneration *uint64          `json:"shellGeneration"`
		Control         *PTYControlState `json:"control"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Type != PTYControlReplayBoundary {
		return fmt.Errorf("unexpected replayBoundary type %q", raw.Type)
	}
	if raw.CurrentOffset == nil {
		return errors.New("replayBoundary missing currentOffset")
	}
	if raw.ShellGeneration == nil || *raw.ShellGeneration == 0 {
		return errors.New("replayBoundary requires shellGeneration > 0")
	}
	if raw.Control == nil {
		return errors.New("replayBoundary missing control")
	}
	*p = PTYReplayBoundaryPayload{
		Type:            raw.Type,
		CurrentOffset:   *raw.CurrentOffset,
		ShellGeneration: *raw.ShellGeneration,
		Control:         *raw.Control,
	}
	return nil
}

// PTYOutputGenerationPayload announces the producing shell generation starting at AtOffset.
// AtOffset is always encoded explicitly, including 0.
type PTYOutputGenerationPayload struct {
	Type            string `json:"type"`
	ShellGeneration uint64 `json:"shellGeneration"`
	AtOffset        uint64 `json:"atOffset"`
}

// UnmarshalJSON strictly decodes PTYOutputGenerationPayload with required fields.
func (p *PTYOutputGenerationPayload) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type            string  `json:"type"`
		ShellGeneration *uint64 `json:"shellGeneration"`
		AtOffset        *uint64 `json:"atOffset"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Type != PTYControlOutputGeneration {
		return fmt.Errorf("unexpected outputGeneration type %q", raw.Type)
	}
	if raw.ShellGeneration == nil || *raw.ShellGeneration == 0 {
		return errors.New("outputGeneration requires shellGeneration > 0")
	}
	if raw.AtOffset == nil {
		return errors.New("outputGeneration missing atOffset")
	}
	*p = PTYOutputGenerationPayload{
		Type:            raw.Type,
		ShellGeneration: *raw.ShellGeneration,
		AtOffset:        *raw.AtOffset,
	}
	return nil
}

// PTYOutputSizePayload announces the terminal size in effect at AtOffset.
// AtOffset is always encoded explicitly, including 0. Cols and Rows are the
// size the host actually applied, not the size a client requested.
type PTYOutputSizePayload struct {
	Type     string `json:"type"`
	Cols     uint16 `json:"cols"`
	Rows     uint16 `json:"rows"`
	AtOffset uint64 `json:"atOffset"`
}

// UnmarshalJSON strictly decodes PTYOutputSizePayload with required fields.
func (p *PTYOutputSizePayload) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type     string  `json:"type"`
		Cols     *uint16 `json:"cols"`
		Rows     *uint16 `json:"rows"`
		AtOffset *uint64 `json:"atOffset"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Type != PTYControlOutputSize {
		return fmt.Errorf("unexpected outputSize type %q", raw.Type)
	}
	if raw.Cols == nil || *raw.Cols < 2 {
		return errors.New("outputSize requires cols >= 2")
	}
	if raw.Rows == nil || *raw.Rows < 1 {
		return errors.New("outputSize requires rows >= 1")
	}
	if raw.AtOffset == nil {
		return errors.New("outputSize missing atOffset")
	}
	*p = PTYOutputSizePayload{
		Type:     raw.Type,
		Cols:     *raw.Cols,
		Rows:     *raw.Rows,
		AtOffset: *raw.AtOffset,
	}
	return nil
}

// PTYAckShellGenerationPayload confirms a client observed a writable shell replacement.
type PTYAckShellGenerationPayload struct {
	Type            string `json:"type"`
	ShellGeneration uint64 `json:"shellGeneration"`
}

// UnmarshalJSON strictly decodes PTYAckShellGenerationPayload with required fields.
func (p *PTYAckShellGenerationPayload) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type            string  `json:"type"`
		ShellGeneration *uint64 `json:"shellGeneration"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Type != PTYControlAckShellGeneration {
		return fmt.Errorf("unexpected ackShellGeneration type %q", raw.Type)
	}
	if raw.ShellGeneration == nil || *raw.ShellGeneration == 0 {
		return errors.New("ackShellGeneration requires shellGeneration > 0")
	}
	*p = PTYAckShellGenerationPayload{
		Type:            raw.Type,
		ShellGeneration: *raw.ShellGeneration,
	}
	return nil
}

// PTYCloseRequestPayload is carried inside PTYFrameClose (frame type 4).
type PTYCloseRequestPayload struct {
	RequestID string `json:"requestID"`
}

// UnmarshalJSON strictly decodes PTYCloseRequestPayload and validates requestID bounds.
func (p *PTYCloseRequestPayload) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{"requestID": {}}); err != nil {
		return err
	}
	var raw struct {
		RequestID *string `json:"requestID"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.RequestID == nil || !ValidPTYCloseRequestID(*raw.RequestID) {
		return fmt.Errorf("PTY close requestID must be 1..%d UTF-8 bytes", MaxPTYCloseRequestIDBytes)
	}
	*p = PTYCloseRequestPayload{RequestID: *raw.RequestID}
	return nil
}

// PTYCloseDeniedPayload is sent inside PTYFrameControl (type == "closeDenied")
// when the host denies a client's PTYFrameClose request.
type PTYCloseDeniedPayload struct {
	Type      string `json:"type"`
	RequestID string `json:"requestID"`
	Reason    string `json:"reason"`
}

// UnmarshalJSON strictly decodes PTYCloseDeniedPayload with required fields.
func (p *PTYCloseDeniedPayload) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"type": {}, "requestID": {}, "reason": {},
	}); err != nil {
		return err
	}
	var raw struct {
		Type      string  `json:"type"`
		RequestID *string `json:"requestID"`
		Reason    *string `json:"reason"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Type != PTYControlCloseDenied {
		return fmt.Errorf("unexpected closeDenied type %q", raw.Type)
	}
	if raw.RequestID == nil || !ValidPTYCloseRequestID(*raw.RequestID) {
		return fmt.Errorf("closeDenied requestID must be 1..%d UTF-8 bytes", MaxPTYCloseRequestIDBytes)
	}
	if raw.Reason == nil {
		return errors.New("closeDenied missing reason")
	}
	*p = PTYCloseDeniedPayload{
		Type:      raw.Type,
		RequestID: *raw.RequestID,
		Reason:    *raw.Reason,
	}
	return nil
}

func checkExactJSONKeys(data []byte, allowed map[string]struct{}) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return err
	}
	if delim, ok := tok.(json.Delim); !ok || delim != '{' {
		return errors.New("expected JSON object")
	}
	seen := make(map[string]struct{}, len(allowed))
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return err
		}
		key, ok := keyTok.(string)
		if !ok {
			return errors.New("expected JSON object key")
		}
		if _, ok := allowed[key]; !ok {
			return fmt.Errorf("json: unknown field %q", key)
		}
		if _, dup := seen[key]; dup {
			return fmt.Errorf("duplicate JSON key %q", key)
		}
		seen[key] = struct{}{}
		var skip json.RawMessage
		if err := dec.Decode(&skip); err != nil {
			return err
		}
	}
	if _, err := dec.Token(); err != nil {
		return err
	}
	return nil
}

func decodeStrictPTYJSON(data []byte, dst any) error {
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if err := d.Decode(dst); err != nil {
		return err
	}
	var trailing any
	if err := d.Decode(&trailing); err != io.EOF {
		return errors.New("unexpected trailing JSON token")
	}
	return nil
}
