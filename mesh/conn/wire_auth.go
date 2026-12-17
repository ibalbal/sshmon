package conn

import (
	"encoding/base64"
	"fmt"

	"strings"

	"github.com/google/uuid"

	"sshmon/mesh/proto"
)

// CredentialRevisionInvalidError is the 400 for a missing or malformed
// credentialRevision on a local SSH request.
func CredentialRevisionInvalidError() APIError {
	return APIError{Code: ErrCodeInvalidRequest, Stage: StageChannel, Message: "credentialRevision must be a canonical random UUID on the target and every declared jump hop"}
}

// ValidateCredentialRevisions checks the credentialRevision of a planned target and of every jump hop
// (B.21 K1-1). Revisions compare case-insensitively; the declaration
// constructor (sshcore.DeclareAuth) canonicalizes them. Client-declared hops
// carry the client's revision; hops the planner resolved from ssh_config carry
// the revision the planner derived (never a client value), so every hop of a
// planned target is checked the same way.
func ValidateCredentialRevisions(target ConnectionTarget) error {
	if _, ok := canonicalRandomUUID(target.CredentialRevision); !ok {
		return CredentialRevisionInvalidError()
	}
	for _, hop := range target.JumpChain {
		if _, ok := canonicalRandomUUID(hop.CredentialRevision); !ok {
			return CredentialRevisionInvalidError()
		}
	}
	return nil
}

// canonicalRandomUUID accepts exactly a 36-character canonical version 4 UUID
// (any case) and returns it in lower case.
func canonicalRandomUUID(v string) (string, bool) {
	if len(v) != 36 {
		return "", false
	}
	id, err := uuid.Parse(v)
	if err != nil || id.Version() != 4 || id.Variant() != uuid.RFC4122 || !strings.EqualFold(id.String(), v) {
		return "", false
	}
	return id.String(), true
}

// ValidateCertificateFingerprint checks a "SHA256:<unpadded std base64>" fingerprint.
func ValidateCertificateFingerprint(fp string) error {
	rest, ok := strings.CutPrefix(fp, "SHA256:")
	if !ok {
		return fmt.Errorf("certificateFingerprint must start with SHA256:")
	}
	raw, err := base64.RawStdEncoding.Strict().DecodeString(rest)
	if err != nil || len(raw) != 32 || base64.RawStdEncoding.EncodeToString(raw) != rest {
		return fmt.Errorf("certificateFingerprint must be a SHA256 digest")
	}
	return nil
}

const (
	AuthRequiredCredentialsRequired  proto.DenyReason = "credentialsRequired"
	AuthRequiredConfigChanged        proto.DenyReason = "configChanged"
	AuthRequiredTransportUnavailable proto.DenyReason = "transportUnavailable"
)

func AuthRequiredReasonError(reason proto.DenyReason) APIError {
	msg := map[proto.DenyReason]string{
		AuthRequiredCredentialsRequired:  "authentication requires credentials",
		AuthRequiredConfigChanged:        "the authentication configuration changed",
		AuthRequiredTransportUnavailable: "the SSH transport is unavailable",
	}[reason]
	return APIError{Code: ErrCodeAuthRequired, Stage: StageAuth, Reason: reason, Message: msg}
}
