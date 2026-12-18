package conn

import (
	"errors"
	"fmt"
	"strings"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// ErrCredentialsNotSerializable prevents accidental JSON serialization of authentication material.
var ErrCredentialsNotSerializable = errors.New("dial credentials must not be marshaled to JSON")

// CredentialsNotAllowedReason is the APIError.Reason for requests that must not carry credentials.
const CredentialsNotAllowedReason proto.DenyReason = "credentialsNotAllowed"

// CredentialsNotAllowedError returns the frozen invalidRequest error when credentials are supplied
// on a request type that forbids raw credential material (P2-11-interface B.3 / B.8).
func CredentialsNotAllowedError() APIError {
	return APIError{
		Code:      ErrCodeInvalidRequest,
		Reason:    CredentialsNotAllowedReason,
		Stage:     StageChannel,
		Retryable: false,
		Message:   "credentials are not allowed for this request",
	}
}

// InlineIdentityKind identifies whether an endpoint will supply an inline private key at auth time.
type InlineIdentityKind string

const (
	InlineIdentityNone       InlineIdentityKind = "none"
	InlineIdentityPrivateKey InlineIdentityKind = "privateKey"
)

// Valid reports whether k is "none" or "privateKey".
func (k InlineIdentityKind) Valid() bool {
	return k == InlineIdentityNone || k == InlineIdentityPrivateKey
}

// UnmarshalJSON strictly decodes InlineIdentityKind.
func (k *InlineIdentityKind) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "inlineIdentity kind")
	if err != nil {
		return err
	}
	v := InlineIdentityKind(s)
	if !v.Valid() {
		return fmt.Errorf("invalid inlineIdentity kind %q", s)
	}
	*k = v
	return nil
}

// InlineIdentity carries non-secret metadata describing inline key/certificate material
// that the platform will supply only at authentication time (P2-11-interface B.5 & B.9-3).
type InlineIdentity struct {
	Kind           InlineIdentityKind `json:"kind"`
	KeyType        string             `json:"keyType,omitempty"`
	PublicKey      string             `json:"publicKey,omitempty"`
	HasCertificate bool               `json:"hasCertificate"`
	// CertificateFingerprint is the SHA256 fingerprint ("SHA256:…") of the full
	// SSH user certificate blob; required when HasCertificate (P2-11 B.5).
	CertificateFingerprint string `json:"certificateFingerprint,omitempty"`
}

// Clone returns a deep copy of id (or nil).
func (id *InlineIdentity) Clone() *InlineIdentity {
	if id == nil {
		return nil
	}
	cp := *id
	return &cp
}

// HasPrivateKey reports whether id declares an inline private key.
func (id *InlineIdentity) HasPrivateKey() bool {
	return id != nil && id.Kind == InlineIdentityPrivateKey
}

// ParsePublicKey parses id.PublicKey as a single-line non-certificate OpenSSH public key.
func (id *InlineIdentity) ParsePublicKey() (ssh.PublicKey, error) {
	if id == nil {
		return nil, nil
	}
	if strings.ContainsAny(id.PublicKey, "\r\n\x00") {
		return nil, fmt.Errorf("%w: inlineIdentity publicKey contains control characters", ErrInvalidTarget)
	}
	pubLine := strings.TrimSpace(id.PublicKey)
	if pubLine == "" {
		return nil, nil
	}
	pub, _, options, rest, err := ssh.ParseAuthorizedKey([]byte(pubLine))
	if err != nil || len(options) != 0 || strings.TrimSpace(string(rest)) != "" {
		return nil, fmt.Errorf("%w: inlineIdentity publicKey must be a single-line OpenSSH public key", ErrInvalidTarget)
	}
	if _, isCert := pub.(*ssh.Certificate); isCert {
		return nil, fmt.Errorf("%w: inlineIdentity publicKey must not contain a certificate", ErrInvalidTarget)
	}
	return pub, nil
}

// IsFIDO2 reports whether id declares an inline FIDO2 security-key algorithm or public key.
func (id *InlineIdentity) IsFIDO2() bool {
	if id == nil {
		return false
	}
	if sshcore.IsFIDO2KeyType(id.KeyType) {
		return true
	}
	if pub, err := id.ParsePublicKey(); err == nil && pub != nil {
		return sshcore.IsFIDO2KeyType(pub.Type())
	}
	return false
}

// Validate checks structural invariants on InlineIdentity (P2-11-interface B.5 & B.9-3).
func (id *InlineIdentity) Validate() error {
	if id == nil {
		return nil
	}
	if !id.Kind.Valid() {
		return fmt.Errorf("%w: invalid inlineIdentity kind %q", ErrInvalidTarget, id.Kind)
	}
	keyType := strings.TrimSpace(id.KeyType)
	if strings.ContainsAny(id.KeyType, "\r\n\x00") {
		return fmt.Errorf("%w: inlineIdentity keyType contains control characters", ErrInvalidTarget)
	}
	if strings.ContainsAny(id.PublicKey, "\r\n\x00") {
		return fmt.Errorf("%w: inlineIdentity publicKey contains control characters", ErrInvalidTarget)
	}
	pubLine := strings.TrimSpace(id.PublicKey)
	if id.HasCertificate {
		if err := ValidateCertificateFingerprint(id.CertificateFingerprint); err != nil {
			return fmt.Errorf("%w: inlineIdentity.hasCertificate requires certificateFingerprint: %v", ErrInvalidTarget, err)
		}
	} else if id.CertificateFingerprint != "" {
		return fmt.Errorf("%w: inlineIdentity.certificateFingerprint requires hasCertificate", ErrInvalidTarget)
	}
	if id.Kind == InlineIdentityNone && !id.HasCertificate {
		if keyType != "" {
			return fmt.Errorf("%w: inlineIdentity kind \"none\" without certificate must not set keyType", ErrInvalidTarget)
		}
		if pubLine != "" {
			return fmt.Errorf("%w: inlineIdentity kind \"none\" without certificate must not set publicKey", ErrInvalidTarget)
		}
		return nil
	}
	if id.Kind == InlineIdentityPrivateKey && pubLine == "" {
		return fmt.Errorf("%w: inlineIdentity kind \"privateKey\" requires non-empty publicKey", ErrInvalidTarget)
	}
	if pubLine != "" {
		pub, err := id.ParsePublicKey()
		if err != nil {
			return err
		}
		if keyType != "" && pub.Type() != keyType {
			return fmt.Errorf("%w: inlineIdentity keyType %q does not match publicKey type %q", ErrInvalidTarget, keyType, pub.Type())
		}
	}
	return nil
}

// EndpointCredentials holds single-use raw authentication material for one SSH endpoint
// (either the target host or a jump hop). It must never be serialized out of Go.
type EndpointCredentials struct {
	Password                string            `json:"password,omitempty"`
	PrivateKeyPEM           string            `json:"privateKeyPEM,omitempty"`
	Passphrase              string            `json:"passphrase,omitempty"`
	CertificatePEM          string            `json:"certificatePEM,omitempty"`
	ExternalKeyCertificates map[string]string `json:"externalKeyCertificates,omitempty"`
}

// MarshalJSON always fails so credentials can never enter JSON responses, logs, or events.
func (EndpointCredentials) MarshalJSON() ([]byte, error) {
	return nil, ErrCredentialsNotSerializable
}

// String redacts credential material from fmt formatting.
func (EndpointCredentials) String() string { return "<redacted>" }

// GoString redacts credential material from %#v formatting.
func (EndpointCredentials) GoString() string { return "<redacted>" }

// Clear drops all references to raw credential material.
func (e *EndpointCredentials) Clear() {
	if e == nil {
		return
	}
	e.Password = ""
	e.PrivateKeyPEM = ""
	e.Passphrase = ""
	e.CertificatePEM = ""
	for k := range e.ExternalKeyCertificates {
		delete(e.ExternalKeyCertificates, k)
	}
	e.ExternalKeyCertificates = nil
}
