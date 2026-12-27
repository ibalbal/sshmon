package proto

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
)

const (
	// MaxDeviceProofSkew bounds Ed25519 possession and recovery proofs to ±2 minutes (§1.4, §1.5).
	MaxDeviceProofSkew = 2 * time.Minute

	// CoordinatorProtocolHeader carries the coordinator major.minor protocol version (§3.1).
	CoordinatorProtocolHeader = "AirTTY-Coordinator-Protocol"
	// CoordinatorHelloPath is the side-effect-free coordinator negotiation endpoint (§3.1).
	CoordinatorHelloPath = "/api/v1/hello"
)

var (
	// ErrRemovalImpactChanged indicates DELETE /api/v1/nodes/{nodeId} submitted a stale planVersion (HTTP 409 impactChanged).
	ErrRemovalImpactChanged = errors.New("removal planVersion mismatch")
	// ErrUnknownRealtimeUnacknowledged indicates an offline removal plan lacked acknowledgeUnknownRealtime=true (HTTP 400 invalidRequest).
	ErrUnknownRealtimeUnacknowledged = errors.New("unknownRealtimeFlag requires acknowledgeUnknownRealtime=true")
)

// DevicePossessionProof proves possession of a device's Ed25519 private key on register/resume (§1.4).
type DevicePossessionProof struct {
	ServerFingerprint        SHA256Fingerprint `json:"serverFingerprint"`
	UserID                   string            `json:"userId"`
	NodeID                   NodeID            `json:"nodeId"`
	CandidateOnlineSessionID OnlineSessionID   `json:"candidateOnlineSessionId"`
	OperationID              OperationID       `json:"operationId"`
	SignedAtUnix             int64             `json:"signedAtUnix"`
	Signature                string            `json:"signature"`
}

func (p DevicePossessionProof) canonicalSignBytes() ([]byte, error) {
	if !p.ServerFingerprint.Valid() || !ValidImmutableUserID(p.UserID) || !p.NodeID.Valid() ||
		!p.CandidateOnlineSessionID.Valid() || !p.OperationID.Valid() || p.SignedAtUnix <= 0 {
		return nil, errors.New("incomplete or invalid device possession proof payload")
	}
	raw, err := json.Marshal(struct {
		ServerFingerprint        SHA256Fingerprint `json:"serverFingerprint"`
		UserID                   string            `json:"userId"`
		NodeID                   NodeID            `json:"nodeId"`
		CandidateOnlineSessionID OnlineSessionID   `json:"candidateOnlineSessionId"`
		OperationID              OperationID       `json:"operationId"`
		SignedAtUnix             int64             `json:"signedAtUnix"`
	}{
		ServerFingerprint:        p.ServerFingerprint,
		UserID:                   p.UserID,
		NodeID:                   p.NodeID,
		CandidateOnlineSessionID: p.CandidateOnlineSessionID,
		OperationID:              p.OperationID,
		SignedAtUnix:             p.SignedAtUnix,
	})
	if err != nil {
		return nil, err
	}
	return append([]byte("airtty-device-proof-v1:"), raw...), nil
}

// SignDevicePossessionProof signs a DevicePossessionProof using the device's Ed25519 private key.
func SignDevicePossessionProof(p DevicePossessionProof, priv ed25519.PrivateKey) (DevicePossessionProof, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return p, errors.New("invalid ed25519 private key")
	}
	msg, err := p.canonicalSignBytes()
	if err != nil {
		return p, err
	}
	out := p
	out.Signature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, msg))
	return out, nil
}

// VerifyDevicePossessionProof validates timestamp skew (±2 min), bindings, and Ed25519 signature (§1.4).
func VerifyDevicePossessionProof(p DevicePossessionProof, pub ed25519.PublicKey, expectedServerFP SHA256Fingerprint, expectedUserID string, now time.Time) error {
	if len(pub) != ed25519.PublicKeySize {
		return errors.New("invalid ed25519 public key")
	}
	if !expectedServerFP.Valid() || p.ServerFingerprint != expectedServerFP {
		return errors.New("device proof serverFingerprint mismatch")
	}
	if !ValidImmutableUserID(expectedUserID) || p.UserID != expectedUserID {
		return errors.New("device proof userId mismatch")
	}
	if err := checkProofSkew(p.SignedAtUnix, now); err != nil {
		return err
	}
	msg, err := p.canonicalSignBytes()
	if err != nil {
		return err
	}
	return verifyRawURLSig(pub, msg, p.Signature)
}

// RecoveryDeviceProof proves Ed25519 key possession for approve-by-recovery before userId is known (§1.5).
type RecoveryDeviceProof struct {
	ServerFingerprint           SHA256Fingerprint `json:"serverFingerprint"`
	NormalizedLowercaseUsername string            `json:"normalizedLowercaseUsername"`
	NodeID                      NodeID            `json:"nodeId"`
	PublicKeyFingerprint        SHA256Fingerprint `json:"publicKeyFingerprint"`
	CandidateOnlineSessionID    OnlineSessionID   `json:"candidateOnlineSessionId"`
	OperationID                 OperationID       `json:"operationId"`
	SignedAtUnix                int64             `json:"signedAtUnix"`
	Signature                   string            `json:"signature"`
}

func (p RecoveryDeviceProof) canonicalSignBytes() ([]byte, error) {
	norm := NormalizeUsername(p.NormalizedLowercaseUsername)
	if norm == "" || norm != p.NormalizedLowercaseUsername || !ValidImmutableUserID(norm) {
		return nil, errors.New("recoveryDeviceProof requires normalized lowercase username without whitespace or control chars")
	}
	if !p.ServerFingerprint.Valid() || !p.NodeID.Valid() || !p.PublicKeyFingerprint.Valid() ||
		!p.CandidateOnlineSessionID.Valid() || !p.OperationID.Valid() || p.SignedAtUnix <= 0 {
		return nil, errors.New("incomplete or invalid recoveryDeviceProof payload")
	}
	raw, err := json.Marshal(struct {
		ServerFingerprint           SHA256Fingerprint `json:"serverFingerprint"`
		NormalizedLowercaseUsername string            `json:"normalizedLowercaseUsername"`
		NodeID                      NodeID            `json:"nodeId"`
		PublicKeyFingerprint        SHA256Fingerprint `json:"publicKeyFingerprint"`
		CandidateOnlineSessionID    OnlineSessionID   `json:"candidateOnlineSessionId"`
		OperationID                 OperationID       `json:"operationId"`
		SignedAtUnix                int64             `json:"signedAtUnix"`
	}{
		ServerFingerprint:           p.ServerFingerprint,
		NormalizedLowercaseUsername: p.NormalizedLowercaseUsername,
		NodeID:                      p.NodeID,
		PublicKeyFingerprint:        p.PublicKeyFingerprint,
		CandidateOnlineSessionID:    p.CandidateOnlineSessionID,
		OperationID:                 p.OperationID,
		SignedAtUnix:                p.SignedAtUnix,
	})
	if err != nil {
		return nil, err
	}
	return append([]byte("airtty-recovery-device-proof-v1:"), raw...), nil
}

// SignRecoveryDeviceProof normalizes username, computes publicKeyFingerprint from priv, and signs the proof (§1.5).
func SignRecoveryDeviceProof(p RecoveryDeviceProof, priv ed25519.PrivateKey) (RecoveryDeviceProof, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return p, errors.New("invalid ed25519 private key")
	}
	pubFP, err := Ed25519PublicKeySHA256(priv.Public().(ed25519.PublicKey))
	if err != nil {
		return p, err
	}
	out := p
	out.NormalizedLowercaseUsername = NormalizeUsername(p.NormalizedLowercaseUsername)
	if out.PublicKeyFingerprint == "" {
		out.PublicKeyFingerprint = pubFP
	} else if out.PublicKeyFingerprint != pubFP {
		return p, errors.New("recoveryDeviceProof publicKeyFingerprint does not match private key")
	}
	msg, err := out.canonicalSignBytes()
	if err != nil {
		return p, err
	}
	out.Signature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, msg))
	return out, nil
}

// VerifyRecoveryDeviceProof verifies key fingerprint, server fingerprint, normalized username, ±2m skew, and Ed25519 signature (§1.5).
func VerifyRecoveryDeviceProof(p RecoveryDeviceProof, pub ed25519.PublicKey, expectedServerFP SHA256Fingerprint, rawUsername string, now time.Time) error {
	pubFP, err := Ed25519PublicKeySHA256(pub)
	if err != nil {
		return err
	}
	if p.PublicKeyFingerprint != pubFP {
		return errors.New("recoveryDeviceProof publicKeyFingerprint mismatch")
	}
	if !expectedServerFP.Valid() || p.ServerFingerprint != expectedServerFP {
		return errors.New("recoveryDeviceProof serverFingerprint mismatch")
	}
	wantUser := NormalizeUsername(rawUsername)
	if wantUser == "" || p.NormalizedLowercaseUsername != wantUser {
		return errors.New("recoveryDeviceProof username mismatch")
	}
	if err := checkProofSkew(p.SignedAtUnix, now); err != nil {
		return err
	}
	msg, err := p.canonicalSignBytes()
	if err != nil {
		return err
	}
	return verifyRawURLSig(pub, msg, p.Signature)
}

func checkProofSkew(signedAtUnix int64, now time.Time) error {
	if signedAtUnix <= 0 {
		return errors.New("missing proof signedAtUnix")
	}
	skew := now.Unix() - signedAtUnix
	if skew < 0 {
		skew = -skew
	}
	if skew > int64(MaxDeviceProofSkew/time.Second) {
		return errors.New("device proof timestamp outside ±2 minute window")
	}
	return nil
}

func verifyRawURLSig(pub ed25519.PublicKey, msg []byte, sigB64 string) error {
	sig, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(sigB64))
	if err != nil || len(sig) != ed25519.SignatureSize {
		return errors.New("malformed device proof signature")
	}
	if !ed25519.Verify(pub, msg, sig) {
		return errors.New("invalid device proof signature")
	}
	return nil
}

// RemovalPlanVersionInput carries the exact impact set hashed into RemovalPlan.PlanVersion (§2.8 #5).
type RemovalPlanVersionInput struct {
	DeviceState              DeviceIdentityState
	InvalidatedShareIDs      []ShareID
	ActiveRecipientIDs       []string
	KnownActiveAccessIDs     []AccessID
	AffectedActiveSessionIDs []string
	UnknownRealtimeFlag      bool
}

// ComputeRemovalPlanVersion deterministically hashes the sorted user-confirmed impact set,
// including sortedAffectedActiveSessionIds so adding a session under an existing Access advances planVersion (§2.8 #5).
func ComputeRemovalPlanVersion(in RemovalPlanVersionInput) (SHA256Fingerprint, error) {
	if !in.DeviceState.Valid() {
		return "", fmt.Errorf("invalid removal deviceState %q", in.DeviceState)
	}
	shares := make([]string, 0, len(in.InvalidatedShareIDs))
	for _, id := range in.InvalidatedShareIDs {
		if !id.Valid() {
			return "", fmt.Errorf("invalid invalidated shareId %q", id)
		}
		shares = append(shares, string(id))
	}
	accesses := make([]string, 0, len(in.KnownActiveAccessIDs))
	for _, id := range in.KnownActiveAccessIDs {
		if !id.Valid() {
			return "", fmt.Errorf("invalid active accessId %q", id)
		}
		accesses = append(accesses, string(id))
	}
	recipients, err := sortUniqueNonEmpty(in.ActiveRecipientIDs, "activeRecipientId")
	if err != nil {
		return "", err
	}
	sessions, err := sortUniqueNonEmpty(in.AffectedActiveSessionIDs, "affectedActiveSessionId")
	if err != nil {
		return "", err
	}
	sortedShares, _ := sortUniqueNonEmpty(shares, "shareId")
	sortedAccesses, _ := sortUniqueNonEmpty(accesses, "accessId")
	payload, err := json.Marshal(struct {
		DeviceState                    DeviceIdentityState `json:"deviceState"`
		SortedInvalidatedShareIDs      []string            `json:"sortedInvalidatedShareIds"`
		SortedActiveRecipientIDs       []string            `json:"sortedActiveRecipientIds"`
		SortedKnownActiveAccessIDs     []string            `json:"sortedKnownActiveAccessIds"`
		SortedAffectedActiveSessionIDs []string            `json:"sortedAffectedActiveSessionIds"`
		UnknownRealtimeFlag            bool                `json:"unknownRealtimeFlag"`
	}{
		DeviceState:                    in.DeviceState,
		SortedInvalidatedShareIDs:      sortedShares,
		SortedActiveRecipientIDs:       recipients,
		SortedKnownActiveAccessIDs:     sortedAccesses,
		SortedAffectedActiveSessionIDs: sessions,
		UnknownRealtimeFlag:            in.UnknownRealtimeFlag,
	})
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(append([]byte("airtty-removal-plan-v1:"), payload...))
	return SHA256Fingerprint("sha256:" + hex.EncodeToString(sum[:])), nil
}

func sortUniqueNonEmpty(items []string, label string) ([]string, error) {
	if len(items) == 0 {
		return []string{}, nil
	}
	seen := make(map[string]struct{}, len(items))
	out := make([]string, 0, len(items))
	for _, raw := range items {
		if strings.TrimSpace(raw) == "" {
			return nil, fmt.Errorf("empty %s in removal plan", label)
		}
		if _, dup := seen[raw]; !dup {
			seen[raw] = struct{}{}
			out = append(out, raw)
		}
	}
	sort.Strings(out)
	return out, nil
}

// RemovalPlan is returned by POST /api/v1/nodes/{nodeId}/removal-plan (§2.8 #5).
type RemovalPlan struct {
	PlanVersion            string            `json:"planVersion"`
	NodeID                 NodeID            `json:"nodeId"`
	PublicKeyFingerprint   SHA256Fingerprint `json:"publicKeyFingerprint"`
	InvalidatedShares      []ShareID         `json:"invalidatedShares"`
	ActiveRecipientCount   int               `json:"activeRecipientCount"`
	ActiveAccessCount      int               `json:"activeAccessCount"`
	AffectedActiveSessions []string          `json:"affectedActiveSessions"`
	RetainedLocalWorkNote  string            `json:"retainedLocalWorkNote"`
	UnknownRealtimeFlag    bool              `json:"unknownRealtimeFlag"`
}

func (p RemovalPlan) Validate() error {
	if strings.TrimSpace(p.PlanVersion) == "" {
		return errors.New("removal planVersion is required")
	}
	if !p.NodeID.Valid() {
		return fmt.Errorf("invalid removal nodeId %q", p.NodeID)
	}
	if !p.PublicKeyFingerprint.Valid() {
		return fmt.Errorf("invalid removal publicKeyFingerprint %q", p.PublicKeyFingerprint)
	}
	for i, sh := range p.InvalidatedShares {
		if !sh.Valid() {
			return fmt.Errorf("invalidatedShares[%d]: invalid shareId %q", i, sh)
		}
	}
	if p.ActiveRecipientCount < 0 || p.ActiveAccessCount < 0 {
		return errors.New("removal counts must be >= 0")
	}
	for i, sid := range p.AffectedActiveSessions {
		if strings.TrimSpace(sid) == "" {
			return fmt.Errorf("affectedActiveSessions[%d] must be non-empty", i)
		}
	}
	return nil
}

// RemovalConfirmRequest is sent to DELETE /api/v1/nodes/{nodeId} (§2.8 #5).
type RemovalConfirmRequest struct {
	PlanVersion                string `json:"planVersion"`
	AcknowledgeUnknownRealtime bool   `json:"acknowledgeUnknownRealtime"`
}

// ValidateRemovalConfirm enforces planVersion matching and unknownRealtimeFlag acknowledgement (§2.8 #5).
func ValidateRemovalConfirm(req RemovalConfirmRequest, plan RemovalPlan) error {
	if err := plan.Validate(); err != nil {
		return err
	}
	if strings.TrimSpace(req.PlanVersion) == "" || req.PlanVersion != plan.PlanVersion {
		return ErrRemovalImpactChanged
	}
	if plan.UnknownRealtimeFlag && !req.AcknowledgeUnknownRealtime {
		return ErrUnknownRealtimeUnacknowledged
	}
	return nil
}

// CoordinatorHello is the side-effect-free response of GET /api/v1/hello (§3.1).
type CoordinatorHello struct {
	CoordinatorProtocolVersion string            `json:"coordinatorProtocolVersion"`
	MinClientProtocolVersion   string            `json:"minClientProtocolVersion"`
	Capabilities               []string          `json:"capabilities"`
	ServerPublicKeyFingerprint SHA256Fingerprint `json:"serverPublicKeyFingerprint"`
}

func (h CoordinatorHello) Validate() error {
	hs := ProtocolHandshake{
		ProtocolVersion:    h.CoordinatorProtocolVersion,
		MinProtocolVersion: h.MinClientProtocolVersion,
	}
	if err := hs.Validate(); err != nil {
		return err
	}
	if !h.ServerPublicKeyFingerprint.Valid() {
		return fmt.Errorf("invalid serverPublicKeyFingerprint %q", h.ServerPublicKeyFingerprint)
	}
	return nil
}
