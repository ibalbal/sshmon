package conn

import (
	"encoding/json"
	"fmt"
	"strings"
)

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
