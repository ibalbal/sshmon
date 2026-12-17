package sshcore

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
)

const (
	sshMsgUserAuthRequest byte = 50
	sshAuthMethodPubKey        = "publickey"
)

// ExternalSignRequest carries structured RFC 4252 §7 userauth signing parameters
// without placing any certificate blob on SSE/prompt wire payloads (P2-11-interface B.9-2).
type ExternalSignRequest struct {
	SessionIdentifier string `json:"sessionIdentifier"`
	User              string `json:"user"`
	Service           string `json:"service"`
	Algorithm         string `json:"algorithm"`
	KeyRef            string `json:"keyRef"`
	Fingerprint       string `json:"fingerprint"`
}

// Validate checks that all 6 structured signing fields are populated and sessionIdentifier is valid base64.
func (r *ExternalSignRequest) Validate() error {
	if r == nil {
		return errors.New("externalSign signRequest is required")
	}
	if strings.TrimSpace(r.SessionIdentifier) == "" || r.SessionIdentifier != strings.TrimSpace(r.SessionIdentifier) {
		return errors.New("externalSign signRequest.sessionIdentifier must be non-empty base64")
	}
	rawSID, err := base64.StdEncoding.DecodeString(r.SessionIdentifier)
	if err != nil || len(rawSID) == 0 {
		return errors.New("externalSign signRequest.sessionIdentifier must be valid non-empty base64")
	}
	if strings.TrimSpace(r.User) == "" {
		return errors.New("externalSign signRequest.user is required")
	}
	if strings.TrimSpace(r.Service) == "" {
		return errors.New("externalSign signRequest.service is required")
	}
	if strings.TrimSpace(r.Algorithm) == "" {
		return errors.New("externalSign signRequest.algorithm is required")
	}
	if strings.TrimSpace(r.KeyRef) == "" {
		return errors.New("externalSign signRequest.keyRef is required")
	}
	if strings.TrimSpace(r.Fingerprint) == "" {
		return errors.New("externalSign signRequest.fingerprint is required")
	}
	return nil
}

// PromptItem is an interactive verification, secret, or hardware-signing prompt emitted by sshcore.
type PromptItem struct {
	PromptID    string `json:"promptId"`
	SessionID   string `json:"sessionId"`
	Kind        string `json:"kind"` // "hostKeyUnknown" | "hostKeyChanged" | "password" | "passphrase" | "oneTimeCode" | "challenge" | "externalSign"
	Host        string `json:"host"`
	Port        int    `json:"port"`
	Username    string `json:"username"`
	KeyRef      string `json:"keyRef,omitempty"`
	Algorithm   string `json:"algorithm"`
	Fingerprint string `json:"fingerprint"`
	Title       string `json:"title"`
	Instruction string `json:"instruction"`
	PromptText  string `json:"promptText"`
	Echo        bool   `json:"echo"`

	ServerID            string               `json:"serverId,omitempty"`
	JumpHop             *int                 `json:"jumpHop,omitempty"`   // nil = target host; n = index into JumpChain
	PublicKey           string               `json:"publicKey,omitempty"` // authorized_keys text (host-key prompts)
	PreviousAlgorithm   string               `json:"previousAlgorithm,omitempty"`
	PreviousFingerprint string               `json:"previousFingerprint,omitempty"`
	Questions           []PromptQuestion     `json:"questions,omitempty"`   // kind "challenge"
	SignRequest         *ExternalSignRequest `json:"signRequest,omitempty"` // kind "externalSign" (B.9-2)
}

// PromptQuestion is one keyboard-interactive question of a "challenge" prompt.
type PromptQuestion struct {
	Text string `json:"text"`
	Echo bool   `json:"echo"`
}

// PromptResponse carries the user's answer (or hardware signature) to a pending PromptItem.
type PromptResponse struct {
	PromptID string `json:"promptId"`
	Accepted bool   `json:"accepted"`
	Secret   string `json:"secret,omitempty"`
	Remember bool   `json:"remember,omitempty"`
	// Answers holds one reply per question for kind "challenge".
	Answers []string `json:"answers,omitempty"`
	// Reason is "" or "cancelled" when Accepted is false.
	Reason string `json:"reason,omitempty"`
}

type promptItemWire struct {
	PromptID            string               `json:"promptId"`
	SessionID           string               `json:"sessionId"`
	Kind                string               `json:"kind"`
	Host                string               `json:"host"`
	Port                int                  `json:"port"`
	Username            string               `json:"username"`
	KeyRef              string               `json:"keyRef,omitempty"`
	Algorithm           string               `json:"algorithm"`
	Fingerprint         string               `json:"fingerprint"`
	Title               string               `json:"title"`
	Instruction         string               `json:"instruction"`
	PromptText          *string              `json:"promptText,omitempty"`
	Echo                bool                 `json:"echo"`
	ServerID            string               `json:"serverId,omitempty"`
	JumpHop             *int                 `json:"jumpHop,omitempty"`
	PublicKey           string               `json:"publicKey,omitempty"`
	PreviousAlgorithm   string               `json:"previousAlgorithm,omitempty"`
	PreviousFingerprint string               `json:"previousFingerprint,omitempty"`
	Questions           []PromptQuestion     `json:"questions,omitempty"`
	SignRequest         *ExternalSignRequest `json:"signRequest,omitempty"`
}

// MarshalJSON enforces P2-11-interface B.9-2 wire invariants:
// - externalSign omits promptText and requires a valid 6-field signRequest.
// - all other kinds always encode promptText (even "") and forbid signRequest.
func (p PromptItem) MarshalJSON() ([]byte, error) {
	wire := promptItemWire{
		PromptID:            p.PromptID,
		SessionID:           p.SessionID,
		Kind:                p.Kind,
		Host:                p.Host,
		Port:                p.Port,
		Username:            p.Username,
		KeyRef:              p.KeyRef,
		Algorithm:           p.Algorithm,
		Fingerprint:         p.Fingerprint,
		Title:               p.Title,
		Instruction:         p.Instruction,
		Echo:                p.Echo,
		ServerID:            p.ServerID,
		JumpHop:             p.JumpHop,
		PublicKey:           p.PublicKey,
		PreviousAlgorithm:   p.PreviousAlgorithm,
		PreviousFingerprint: p.PreviousFingerprint,
		Questions:           p.Questions,
	}
	if p.Kind == PromptExternalSign {
		if err := p.SignRequest.Validate(); err != nil {
			return nil, err
		}
		wire.SignRequest = p.SignRequest
		return json.Marshal(wire)
	}
	if p.SignRequest != nil {
		return nil, fmt.Errorf("prompt kind %q must not include signRequest", p.Kind)
	}
	pt := p.PromptText
	wire.PromptText = &pt
	return json.Marshal(wire)
}

// UnmarshalJSON enforces P2-11-interface B.9-2 wire invariants on decode.
func (p *PromptItem) UnmarshalJSON(data []byte) error {
	var rawFields map[string]json.RawMessage
	if err := json.Unmarshal(data, &rawFields); err != nil {
		return err
	}
	var wire promptItemWire
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&wire); err != nil {
		return err
	}
	if err := dec.Decode(new(json.RawMessage)); err != io.EOF {
		return errors.New("unexpected trailing JSON content in PromptItem")
	}
	// Reject case-variant duplicates or key mismatches for promptText / signRequest.
	hasPromptText := false
	hasSignRequest := false
	for key := range rawFields {
		if strings.EqualFold(key, "promptText") {
			if key != "promptText" {
				return fmt.Errorf("invalid PromptItem field %q", key)
			}
			hasPromptText = true
		}
		if strings.EqualFold(key, "signRequest") {
			if key != "signRequest" {
				return fmt.Errorf("invalid PromptItem field %q", key)
			}
			hasSignRequest = true
		}
	}
	if wire.Kind == PromptExternalSign {
		if hasPromptText {
			return errors.New("externalSign prompt must not include promptText")
		}
		if !hasSignRequest || wire.SignRequest == nil {
			return errors.New("externalSign prompt requires signRequest")
		}
		if err := wire.SignRequest.Validate(); err != nil {
			return err
		}
	} else {
		if hasSignRequest || wire.SignRequest != nil {
			return fmt.Errorf("prompt kind %q must not include signRequest", wire.Kind)
		}
	}
	out := PromptItem{
		PromptID:            wire.PromptID,
		SessionID:           wire.SessionID,
		Kind:                wire.Kind,
		Host:                wire.Host,
		Port:                wire.Port,
		Username:            wire.Username,
		KeyRef:              wire.KeyRef,
		Algorithm:           wire.Algorithm,
		Fingerprint:         wire.Fingerprint,
		Title:               wire.Title,
		Instruction:         wire.Instruction,
		Echo:                wire.Echo,
		ServerID:            wire.ServerID,
		JumpHop:             wire.JumpHop,
		PublicKey:           wire.PublicKey,
		PreviousAlgorithm:   wire.PreviousAlgorithm,
		PreviousFingerprint: wire.PreviousFingerprint,
		Questions:           wire.Questions,
		SignRequest:         wire.SignRequest,
	}
	if wire.PromptText != nil && wire.Kind != PromptExternalSign {
		out.PromptText = *wire.PromptText
	}
	*p = out
	return nil
}

type rfc4252PublicKeySignData struct {
	SessionID []byte
	User      string
	Service   string
	Algorithm string
	KeyBlob   []byte
}

// parseRFC4252PublicKeySignPayload strictly decodes the RFC 4252 §7 publickey
// userauth signing payload:
// string(sessionID) || byte(50) || string(user) || string(service) ||
// string("publickey") || byte(1) || string(algorithm) || string(keyBlob)
// with zero trailing bytes.
func parseRFC4252PublicKeySignPayload(data []byte) (rfc4252PublicKeySignData, error) {
	r := data
	sessionID, r, ok := readSSHWireBytes(r)
	if !ok || len(sessionID) == 0 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: missing session identifier")
	}
	if len(r) < 1 || r[0] != sshMsgUserAuthRequest {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: unexpected message type")
	}
	r = r[1:]
	userBytes, r, ok := readSSHWireBytes(r)
	if !ok || len(userBytes) == 0 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: missing user")
	}
	serviceBytes, r, ok := readSSHWireBytes(r)
	if !ok || len(serviceBytes) == 0 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: missing service")
	}
	methodBytes, r, ok := readSSHWireBytes(r)
	if !ok || string(methodBytes) != sshAuthMethodPubKey {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: method is not publickey")
	}
	if len(r) < 1 || r[0] != 1 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: signature flag must be 1")
	}
	r = r[1:]
	algoBytes, r, ok := readSSHWireBytes(r)
	if !ok || len(algoBytes) == 0 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: missing algorithm")
	}
	keyBlob, r, ok := readSSHWireBytes(r)
	if !ok || len(keyBlob) == 0 {
		return rfc4252PublicKeySignData{}, errors.New("invalid RFC 4252 signing payload: missing key blob")
	}
	if len(r) != 0 {
		return rfc4252PublicKeySignData{}, fmt.Errorf("invalid RFC 4252 signing payload: %d trailing bytes", len(r))
	}
	return rfc4252PublicKeySignData{
		SessionID: append([]byte(nil), sessionID...),
		User:      string(userBytes),
		Service:   string(serviceBytes),
		Algorithm: string(algoBytes),
		KeyBlob:   append([]byte(nil), keyBlob...),
	}, nil
}

// BuildRFC4252PublicKeySignPayload reconstructs the exact RFC 4252 §7 byte payload
// to sign from a structured ExternalSignRequest and the caller's local SSH public key
// or certificate wire blob. It verifies that SHA256(keyOrCertBlob) matches req.Fingerprint.
func BuildRFC4252PublicKeySignPayload(req ExternalSignRequest, keyOrCertBlob []byte) ([]byte, error) {
	if err := req.Validate(); err != nil {
		return nil, err
	}
	if len(keyOrCertBlob) == 0 {
		return nil, errors.New("key or certificate blob is required")
	}
	sum := sha256.Sum256(keyOrCertBlob)
	gotFP := "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
	if gotFP != req.Fingerprint {
		return nil, fmt.Errorf("local key/certificate fingerprint %s does not match signRequest fingerprint %s", gotFP, req.Fingerprint)
	}
	sessionID, err := base64.StdEncoding.DecodeString(req.SessionIdentifier)
	if err != nil || len(sessionID) == 0 {
		return nil, errors.New("invalid sessionIdentifier base64")
	}
	total := 4 + len(sessionID) + 1 + 4 + len(req.User) + 4 + len(req.Service) +
		4 + len(sshAuthMethodPubKey) + 1 + 4 + len(req.Algorithm) + 4 + len(keyOrCertBlob)
	out := make([]byte, 0, total)
	appendWire := func(b []byte) {
		var l [4]byte
		binary.BigEndian.PutUint32(l[:], uint32(len(b)))
		out = append(out, l[:]...)
		out = append(out, b...)
	}
	appendWire(sessionID)
	out = append(out, sshMsgUserAuthRequest)
	appendWire([]byte(req.User))
	appendWire([]byte(req.Service))
	appendWire([]byte(sshAuthMethodPubKey))
	out = append(out, 1)
	appendWire([]byte(req.Algorithm))
	appendWire(keyOrCertBlob)
	return out, nil
}
