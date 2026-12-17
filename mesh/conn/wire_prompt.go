package conn

import (
	"encoding/json"
	"fmt"
	"maps"
	"strings"

	"sshmon/mesh/sshcore"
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
	Result                  sshcore.CredentialStatus `json:"result,omitempty"`
	Password                string                   `json:"password,omitempty"`
	PrivateKeyPEM           string                   `json:"privateKey,omitempty"`
	Passphrase              string                   `json:"passphrase,omitempty"`
	CertificatePEM          string                   `json:"certificatePEM,omitempty"`
	ExternalKeyCertificates map[string]string        `json:"externalKeyCertificates,omitempty"`
	PromptID                string                   `json:"promptId,omitempty"`
	Accepted                bool                     `json:"accepted"`
	Secret                  string                   `json:"secret,omitempty"`
	Remember                bool                     `json:"remember,omitempty"`
	Answers                 []string                 `json:"answers,omitempty"`
	Reason                  PromptReason             `json:"reason,omitempty"`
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

type ProviderEndpoint struct {
	Index    int    `json:"index"`
	Role     string `json:"role"`
	RecordID string `json:"recordId"`
	Host     string `json:"host"`
	Port     int    `json:"port"`
	Username string `json:"username"`
}

type AuthResult struct {
	FlightID  string               `json:"flightId"`
	AttemptID string               `json:"attemptId"`
	Endpoints []AuthResultEndpoint `json:"endpoints"`
}
type AuthResultEndpoint struct {
	Index            int    `json:"index"`
	PromptID         string `json:"promptId"`
	PasswordAccepted bool   `json:"passwordAccepted"`
}

func (r PromptRespondRequest) credential(need sshcore.CredentialNeed) (sshcore.CredentialResult, error) {
	out := sshcore.CredentialResult{Status: r.Result}
	fields := map[sshcore.CredentialNeed]bool{
		sshcore.NeedPassword: r.Password != "", sshcore.NeedPrivateKey: r.PrivateKeyPEM != "",
		sshcore.NeedPassphrase: r.Passphrase != "", sshcore.NeedCertificate: r.CertificatePEM != "",
		sshcore.NeedExternalCertificates: len(r.ExternalKeyCertificates) > 0,
	}
	for k, present := range fields {
		if present && (k != need || r.Result != sshcore.CredentialAvailable) {
			return out, sshcore.ErrInvalidRequest
		}
	}
	if r.Reason != "" && (r.Accepted || r.Result == sshcore.CredentialAvailable) {
		return out, sshcore.ErrInvalidRequest
	}
	if need == "" && r.Result == "" {
		return out, nil
	}
	switch r.Result {
	case sshcore.CredentialAvailable:
		if need != "" && !fields[need] {
			return out, sshcore.ErrInvalidRequest
		}
	case sshcore.CredentialMissing, sshcore.CredentialStale, sshcore.CredentialCancelled, sshcore.CredentialUnavailable:
		if r.Secret != "" || len(r.Answers) > 0 || r.Accepted {
			return out, sshcore.ErrInvalidRequest
		}
	default:
		return out, sshcore.ErrInvalidRequest
	}
	if need != "" && (r.Secret != "" || len(r.Answers) > 0 || r.Reason != "") {
		return out, sshcore.ErrInvalidRequest
	}
	out.Password, out.PrivateKeyPEM, out.Passphrase, out.CertificatePEM, out.ExternalKeyCertificates = r.Password, r.PrivateKeyPEM, r.Passphrase, r.CertificatePEM, maps.Clone(r.ExternalKeyCertificates)
	return out, nil
}
