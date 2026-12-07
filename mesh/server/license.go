package server

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	// LicenseTierFreePersonal is the default closed-source self-hosted tier (capped at 5 nodes).
	LicenseTierFreePersonal = "free_personal"
	LicenseTierTeam         = "team"
	LicenseTierEnterprise   = "enterprise"

	LicenseStateFreeDefault   = "free_default"
	LicenseStateActive        = "active"
	LicenseStateExpiredGrace  = "expired_grace"
	LicenseStateExpiredCapped = "expired_capped"
	LicenseStateInvalid       = "invalid"

	// DefaultFreePersonalMaxNodes is the maximum active nodes allowed without a paid license
	// or once an expired commercial license passes its 14-day warning window.
	DefaultFreePersonalMaxNodes = 5

	// LicenseExpiryGracePeriod gives expired commercial deployments 14 days of warning before
	// capping new node registrations to DefaultFreePersonalMaxNodes (never deleting data).
	LicenseExpiryGracePeriod = 14 * 24 * time.Hour

	licenseSigningDomainPrefix = "airtty-license-v1:"
	maxLicenseTokenBytes       = 16 * 1024
)

// ErrLicenseNodeQuotaExceeded is returned when registering a new node would exceed the active
// server license's effective node limit.
var ErrLicenseNodeQuotaExceeded = errors.New("license node quota reached")

// LicensePayload is the signed JSON body inside an AirTTY offline Ed25519 license key (N5).
type LicensePayload struct {
	LicenseID     string   `json:"licenseId"`
	Tier          string   `json:"tier"` // "free_personal" | "team" | "enterprise"
	Subject       string   `json:"subject"`
	MaxNodes      int      `json:"maxNodes"`
	IssuedAtUnix  int64    `json:"issuedAtUnix"`
	ExpiresAtUnix int64    `json:"expiresAtUnix"` // 0 = no expiration
	Features      []string `json:"features,omitempty"`
}

// Validate checks schema invariants for a decoded LicensePayload.
func (p LicensePayload) Validate() error {
	id := strings.TrimSpace(p.LicenseID)
	if id == "" || len(id) > 128 {
		return errors.New("licenseId must be 1 to 128 characters")
	}
	switch p.Tier {
	case LicenseTierFreePersonal, LicenseTierTeam, LicenseTierEnterprise:
	default:
		return fmt.Errorf("invalid license tier %q", p.Tier)
	}
	subj := strings.TrimSpace(p.Subject)
	if subj == "" || len(subj) > 256 {
		return errors.New("subject must be 1 to 256 characters")
	}
	if p.MaxNodes < 1 {
		return fmt.Errorf("maxNodes must be >= 1, got %d", p.MaxNodes)
	}
	if p.IssuedAtUnix <= 0 {
		return errors.New("issuedAtUnix must be positive")
	}
	if p.ExpiresAtUnix < 0 {
		return errors.New("expiresAtUnix cannot be negative")
	}
	if p.ExpiresAtUnix > 0 && p.ExpiresAtUnix < p.IssuedAtUnix {
		return errors.New("expiresAtUnix cannot precede issuedAtUnix")
	}
	return nil
}

// LicenseStatus summarizes the evaluated offline license state for quota checks and admin inspection.
type LicenseStatus struct {
	Configured         bool     `json:"configured"`
	Valid              bool     `json:"valid"`
	State              string   `json:"state"`
	Tier               string   `json:"tier"`
	LicenseID          string   `json:"licenseId,omitempty"`
	Subject            string   `json:"subject,omitempty"`
	LicensedMaxNodes   int      `json:"licensedMaxNodes"`
	EffectiveMaxNodes  int      `json:"effectiveMaxNodes"`
	ActiveNodes        int      `json:"activeNodes"`
	RemainingNodes     int      `json:"remainingNodes"`
	IssuedAtUnix       int64    `json:"issuedAtUnix,omitempty"`
	ExpiresAtUnix      int64    `json:"expiresAtUnix,omitempty"`
	GraceActive        bool     `json:"graceActive"`
	GraceEndsAtUnix    int64    `json:"graceEndsAtUnix,omitempty"`
	GraceDaysRemaining int      `json:"graceDaysRemaining,omitempty"`
	Features           []string `json:"features,omitempty"`
	Warning            string   `json:"warning,omitempty"`
	Error              string   `json:"error,omitempty"`
}

func licenseSigningBytes(payloadJSON []byte) []byte {
	out := make([]byte, len(licenseSigningDomainPrefix)+len(payloadJSON))
	copy(out, licenseSigningDomainPrefix)
	copy(out[len(licenseSigningDomainPrefix):], payloadJSON)
	return out
}

func decodeBase64URLFlexible(raw string) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, errors.New("empty base64url segment")
	}
	if b, err := base64.RawURLEncoding.DecodeString(s); err == nil {
		return b, nil
	}
	return base64.URLEncoding.DecodeString(s)
}

// SignLicense encodes and signs a LicensePayload with Ed25519 under domain prefix "airtty-license-v1:".
// The wire format is `<base64url(payloadJSON)>.<base64url(ed25519Signature)>`.
func SignLicense(payload LicensePayload, priv ed25519.PrivateKey) (string, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return "", errors.New("invalid Ed25519 private key size")
	}
	if err := payload.Validate(); err != nil {
		return "", err
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", fmt.Errorf("marshal license payload: %w", err)
	}
	sig := ed25519.Sign(priv, licenseSigningBytes(raw))
	return base64.RawURLEncoding.EncodeToString(raw) + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

// VerifyLicense parses a base64url signed JSON license and verifies its Ed25519 signature against pub
// using domain prefix "airtty-license-v1:". Expiry policy (including the 14-day grace window) is
// applied separately by EvaluateLicenseStatus.
func VerifyLicense(token string, pub ed25519.PublicKey) (LicensePayload, error) {
	if len(pub) != ed25519.PublicKeySize {
		return LicensePayload{}, errors.New("license verifier public key is not configured or invalid")
	}
	cleaned := strings.TrimSpace(token)
	if len(cleaned) > maxLicenseTokenBytes {
		return LicensePayload{}, errors.New("license key exceeds maximum allowed length")
	}
	parts := strings.Split(cleaned, ".")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return LicensePayload{}, errors.New("malformed license key (expected payload.signature)")
	}
	rawPayload, err := decodeBase64URLFlexible(parts[0])
	if err != nil {
		return LicensePayload{}, fmt.Errorf("decode license payload: %w", err)
	}
	sig, err := decodeBase64URLFlexible(parts[1])
	if err != nil || len(sig) != ed25519.SignatureSize {
		return LicensePayload{}, errors.New("invalid license Ed25519 signature encoding")
	}
	if !ed25519.Verify(pub, licenseSigningBytes(rawPayload), sig) {
		return LicensePayload{}, errors.New("invalid license Ed25519 signature")
	}

	var payload LicensePayload
	if err := json.Unmarshal(rawPayload, &payload); err != nil {
		return LicensePayload{}, fmt.Errorf("unmarshal license payload: %w", err)
	}
	if err := payload.Validate(); err != nil {
		return LicensePayload{}, err
	}
	return payload, nil
}

// EvaluateLicenseStatus computes the effective license tier, node cap, and grace-period status at now.
// Missing keys default cleanly to Free Personal (MaxNodes = 5). Invalid/tampered keys fail closed to
// Free Personal (MaxNodes = 5). Expired keys enter a 14-day warning grace window before capping new
// node registrations to 5 (existing nodes and data are never deleted).
func EvaluateLicenseStatus(token string, pub ed25519.PublicKey, now time.Time) LicenseStatus {
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}
	trimmed := strings.TrimSpace(token)
	if trimmed == "" {
		return LicenseStatus{
			Configured:        false,
			Valid:             true,
			State:             LicenseStateFreeDefault,
			Tier:              LicenseTierFreePersonal,
			LicensedMaxNodes:  DefaultFreePersonalMaxNodes,
			EffectiveMaxNodes: DefaultFreePersonalMaxNodes,
		}
	}

	payload, err := VerifyLicense(trimmed, pub)
	if err != nil {
		return LicenseStatus{
			Configured:        true,
			Valid:             false,
			State:             LicenseStateInvalid,
			Tier:              LicenseTierFreePersonal,
			LicensedMaxNodes:  DefaultFreePersonalMaxNodes,
			EffectiveMaxNodes: DefaultFreePersonalMaxNodes,
			Warning:           "configured license key is invalid; falling back to Free Personal limit (5 nodes)",
			Error:             err.Error(),
		}
	}

	var features []string
	if len(payload.Features) > 0 {
		features = append([]string(nil), payload.Features...)
	}

	st := LicenseStatus{
		Configured:        true,
		Valid:             true,
		State:             LicenseStateActive,
		Tier:              payload.Tier,
		LicenseID:         strings.TrimSpace(payload.LicenseID),
		Subject:           strings.TrimSpace(payload.Subject),
		LicensedMaxNodes:  payload.MaxNodes,
		EffectiveMaxNodes: payload.MaxNodes,
		IssuedAtUnix:      payload.IssuedAtUnix,
		ExpiresAtUnix:     payload.ExpiresAtUnix,
		Features:          features,
	}

	if payload.ExpiresAtUnix > 0 {
		nowUnix := now.Unix()
		if nowUnix >= payload.ExpiresAtUnix {
			graceSec := int64(LicenseExpiryGracePeriod.Seconds())
			graceEnds := int64(math.MaxInt64)
			if payload.ExpiresAtUnix <= math.MaxInt64-graceSec {
				graceEnds = payload.ExpiresAtUnix + graceSec
			}
			st.GraceEndsAtUnix = graceEnds
			if nowUnix < graceEnds {
				remainingSec := graceEnds - nowUnix
				daysLeft := int(math.Ceil(float64(remainingSec) / 86400.0))
				if daysLeft < 1 {
					daysLeft = 1
				}
				st.State = LicenseStateExpiredGrace
				st.GraceActive = true
				st.GraceDaysRemaining = daysLeft
				st.Warning = fmt.Sprintf(
					"license expired; %d day(s) remaining in 14-day grace period before new node registrations are capped at %d",
					daysLeft, DefaultFreePersonalMaxNodes,
				)
			} else {
				capped := DefaultFreePersonalMaxNodes
				if payload.MaxNodes < capped {
					capped = payload.MaxNodes
				}
				st.Valid = false
				st.State = LicenseStateExpiredCapped
				st.GraceActive = false
				st.EffectiveMaxNodes = capped
				st.Warning = fmt.Sprintf(
					"license expired beyond 14-day grace window; existing data is preserved, new node registrations are capped at %d",
					capped,
				)
			}
		}
	}

	return st
}

// LicenseVerifier holds the active offline license key and Ed25519 verification public key.
type LicenseVerifier struct {
	mu       sync.RWMutex
	rawKey   string
	pubKey   ed25519.PublicKey
	nowFn    func() time.Time
	pubError string
}

// NewLicenseVerifier creates a LicenseVerifier from raw base64url license key and optional base64 Ed25519 pubkey.
func NewLicenseVerifier(rawKey, pubKeyB64 string) *LicenseVerifier {
	v := &LicenseVerifier{
		rawKey: strings.TrimSpace(rawKey),
		nowFn:  func() time.Time { return time.Now().UTC() },
	}
	if pkStr := strings.TrimSpace(pubKeyB64); pkStr != "" {
		if pk, _, err := DecodeNodeEd25519PublicKey(pkStr); err == nil {
			v.pubKey = pk
		} else {
			v.pubError = "invalid license verifier Ed25519 public key"
		}
	}
	return v
}

// SetLicense atomically updates the configured license key and optional verification public key.
func (v *LicenseVerifier) SetLicense(rawKey string, pub ed25519.PublicKey) {
	v.mu.Lock()
	v.rawKey = strings.TrimSpace(rawKey)
	if len(pub) == ed25519.PublicKeySize {
		cp := make(ed25519.PublicKey, ed25519.PublicKeySize)
		copy(cp, pub)
		v.pubKey = cp
		v.pubError = ""
	} else if pub == nil {
		v.pubKey = nil
		v.pubError = ""
	} else {
		v.pubKey = nil
		v.pubError = "invalid license verifier Ed25519 public key"
	}
	v.mu.Unlock()
}

// SetClockForTest overrides the clock used for license evaluation.
func (v *LicenseVerifier) SetClockForTest(fn func() time.Time) {
	v.mu.Lock()
	if fn != nil {
		v.nowFn = fn
	}
	v.mu.Unlock()
}

// Status evaluates the current license status at the verifier's current time.
func (v *LicenseVerifier) Status() LicenseStatus {
	if v == nil {
		return EvaluateLicenseStatus("", nil, time.Now().UTC())
	}
	v.mu.RLock()
	rawKey := v.rawKey
	pub := v.pubKey
	pubErr := v.pubError
	nowFn := v.nowFn
	v.mu.RUnlock()

	st := EvaluateLicenseStatus(rawKey, pub, nowFn())
	if rawKey != "" && pubErr != "" && !st.Valid {
		st.Error = pubErr
	}
	return st
}

// CheckLicenseNodeQuota verifies whether registering one additional node is permitted given activeCount.
// Existing nodes above the cap are never deleted or disconnected; only new registrations are rejected.
func (v *LicenseVerifier) CheckLicenseNodeQuota(activeCount int) error {
	st := v.Status()
	if activeCount >= st.EffectiveMaxNodes {
		return fmt.Errorf("%w: active=%d limit=%d tier=%s state=%s",
			ErrLicenseNodeQuotaExceeded, activeCount, st.EffectiveMaxNodes, st.Tier, st.State)
	}
	return nil
}

// CheckLicenseNodeQuota checks the server's configured offline license quota against activeCount.
func (s *Server) CheckLicenseNodeQuota(activeCount int) error {
	if s == nil || s.license == nil {
		return EvaluateLicenseNodeQuota(activeCount, "", nil, time.Now().UTC())
	}
	return s.license.CheckLicenseNodeQuota(activeCount)
}

// AllowsTeamFeatures reports whether the evaluated license status grants Team or Enterprise
// capabilities (2+ team seats, 2+ registered relay regions). Active licenses and expired licenses
// still inside the 14-day warning grace window return true; free, invalid, and capped licenses fail closed.
func (s LicenseStatus) AllowsTeamFeatures() bool {
	if !s.Valid {
		return false
	}
	if s.State != LicenseStateActive && s.State != LicenseStateExpiredGrace {
		return false
	}
	return s.Tier == LicenseTierTeam || s.Tier == LicenseTierEnterprise
}

// AllowsTeamFeatures reports whether the verifier's active license permits Team or Enterprise features.
func (v *LicenseVerifier) AllowsTeamFeatures() bool {
	return v.Status().AllowsTeamFeatures()
}

// AllowsTeamFeatures reports whether the server's active license permits Team or Enterprise features.
func (s *Server) AllowsTeamFeatures() bool {
	if s == nil || s.license == nil {
		return false
	}
	return s.license.AllowsTeamFeatures()
}

// EvaluateLicenseNodeQuota is a stateless helper evaluating activeCount against a license token and key.
func EvaluateLicenseNodeQuota(activeCount int, token string, pub ed25519.PublicKey, now time.Time) error {
	st := EvaluateLicenseStatus(token, pub, now)
	if activeCount >= st.EffectiveMaxNodes {
		return fmt.Errorf("%w: active=%d limit=%d tier=%s state=%s",
			ErrLicenseNodeQuotaExceeded, activeCount, st.EffectiveMaxNodes, st.Tier, st.State)
	}
	return nil
}

func (s *Server) handleGetLicenseStatus(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	st := s.license.Status()
	var activeCount int64
	if err := s.readerDB().Model(&NodeModel{}).Count(&activeCount).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to count active nodes")
		return
	}
	st.ActiveNodes = int(activeCount)
	rem := st.EffectiveMaxNodes - int(activeCount)
	if rem < 0 {
		rem = 0
	}
	st.RemainingNodes = rem
	writeJSON(w, http.StatusOK, st)
}
