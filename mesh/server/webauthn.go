package server

import (
	"crypto"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
)

const (
	COSEAlgES256 = -7   // ECDSA w/ SHA-256 on NIST P-256
	COSEAlgEdDSA = -8   // PureEdDSA on Ed25519
	COSEAlgRS256 = -257 // RSASSA-PKCS1-v1_5 w/ SHA-256

	coseKtyOKP = 1
	coseKtyEC2 = 2
	coseKtyRSA = 3

	coseCrvP256    = 1
	coseCrvEd25519 = 6

	authDataFlagUP byte = 0x01 // User Present
	authDataFlagUV byte = 0x04 // User Verified
	authDataFlagBE byte = 0x08 // Backup Eligibility
	authDataFlagBS byte = 0x10 // Backup State
	authDataFlagAT byte = 0x40 // Attested Credential Data included
	authDataFlagED byte = 0x80 // Extension Data included

	webAuthnCeremonyRegister = "register"
	webAuthnCeremonyLogin    = "login"

	webAuthnChallengeBytes      = 32
	webAuthnChallengeTTL        = 2 * time.Minute
	maxActiveWebAuthnChallenges = 4096
	maxPasskeyBeginPerIP        = 60

	maxWebAuthnCBORBytes     = 64 * 1024
	maxCBORDepth             = 16
	maxCBORItemBudget        = 4096
	maxCBORCollectionEntries = 1024

	defaultPasskeyDisplayName = "通行密钥"
	maxPasskeyNameRunes       = 64
	maxPasskeyNameBytes       = 128
)

var (
	errWebAuthnOriginNotAllowed = errors.New("browser origin is not allowed for WebAuthn")
	errWebAuthnClonedCredential = errors.New("passkey authenticator signCount regression detected (possible cloned credential)")
)

// ============================================================================
// WebAuthn Wire Protocol Payloads (Locked Frontend Contract)
// ============================================================================

type PasskeyRPInfo struct {
	Name string `json:"name"`
	ID   string `json:"id"`
}

type PasskeyUserEntity struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	DisplayName string `json:"displayName"`
}

type PasskeyCredParam struct {
	Type string `json:"type"`
	Alg  int    `json:"alg"`
}

type PasskeyAuthenticatorSelection struct {
	ResidentKey        string `json:"residentKey"`
	RequireResidentKey bool   `json:"requireResidentKey"`
	UserVerification   string `json:"userVerification"`
}

type PasskeyCredentialDescriptor struct {
	Type       string   `json:"type"`
	ID         string   `json:"id"`
	Transports []string `json:"transports,omitempty"`
}

type PasskeyCreationPublicKeyOptions struct {
	RP                     PasskeyRPInfo                 `json:"rp"`
	User                   PasskeyUserEntity             `json:"user"`
	Challenge              string                        `json:"challenge"`
	PubKeyCredParams       []PasskeyCredParam            `json:"pubKeyCredParams"`
	Timeout                int                           `json:"timeout"`
	Attestation            string                        `json:"attestation"`
	AuthenticatorSelection PasskeyAuthenticatorSelection `json:"authenticatorSelection"`
	ExcludeCredentials     []PasskeyCredentialDescriptor `json:"excludeCredentials"`
}

type PasskeyRegisterBeginResponse struct {
	ChallengeID string                          `json:"challengeId"`
	PublicKey   PasskeyCreationPublicKeyOptions `json:"publicKey"`
}

type PasskeyRequestPublicKeyOptions struct {
	Challenge        string                        `json:"challenge"`
	RPID             string                        `json:"rpId"`
	Timeout          int                           `json:"timeout"`
	UserVerification string                        `json:"userVerification"`
	AllowCredentials []PasskeyCredentialDescriptor `json:"allowCredentials,omitempty"`
}

type PasskeyLoginBeginResponse struct {
	ChallengeID string                         `json:"challengeId"`
	PublicKey   PasskeyRequestPublicKeyOptions `json:"publicKey"`
}

type collectedClientData struct {
	Type        string `json:"type"`
	Challenge   string `json:"challenge"`
	Origin      string `json:"origin"`
	CrossOrigin bool   `json:"crossOrigin,omitempty"`
}

// ============================================================================
// Thread-Safe Single-Use Challenge Store (2m TTL + Auto Pruning)
// ============================================================================

type webAuthnChallenge struct {
	ID            string
	Ceremony      string
	Challenge     []byte
	RPID          string
	UserID        string
	SuggestedName string
	ExpiresAt     time.Time
}

type WebAuthnChallengeStore struct {
	mu        sync.Mutex
	items     map[string]webAuthnChallenge
	beginIP   map[string]windowCounter
	lastPrune time.Time
}

func NewWebAuthnChallengeStore() *WebAuthnChallengeStore {
	return &WebAuthnChallengeStore{
		items:   make(map[string]webAuthnChallenge),
		beginIP: make(map[string]windowCounter),
	}
}

func (s *WebAuthnChallengeStore) pruneLocked(now time.Time, force bool) {
	if !force && !s.lastPrune.IsZero() && now.Sub(s.lastPrune) < 15*time.Second && len(s.items) < maxActiveWebAuthnChallenges {
		return
	}
	s.lastPrune = now
	for id, ch := range s.items {
		if !now.Before(ch.ExpiresAt) {
			delete(s.items, id)
		}
	}
	for ip, wc := range s.beginIP {
		if !now.Before(wc.resetAt) {
			delete(s.beginIP, ip)
		}
	}
}

func (s *WebAuthnChallengeStore) AllowBegin(ip string, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(now, false)
	if isExceededLocked(s.beginIP, ip, maxPasskeyBeginPerIP, now) {
		return false
	}
	incrementLocked(s.beginIP, ip, loginWindowDuration, now)
	return true
}

func (s *WebAuthnChallengeStore) Issue(ceremony, rpID, userID, suggestedName string, now time.Time) (string, string, error) {
	raw := make([]byte, webAuthnChallengeBytes)
	if _, err := rand.Read(raw); err != nil {
		return "", "", fmt.Errorf("generate WebAuthn challenge: %w", err)
	}
	id := uuid.NewString()
	entry := webAuthnChallenge{
		ID:            id,
		Ceremony:      ceremony,
		Challenge:     raw,
		RPID:          rpID,
		UserID:        userID,
		SuggestedName: strings.TrimSpace(suggestedName),
		ExpiresAt:     now.Add(webAuthnChallengeTTL),
	}

	s.mu.Lock()
	s.pruneLocked(now, false)
	if len(s.items) >= maxActiveWebAuthnChallenges {
		s.pruneLocked(now, true)
		if len(s.items) >= maxActiveWebAuthnChallenges {
			var oldestID string
			var oldestExp time.Time
			for k, v := range s.items {
				if oldestID == "" || v.ExpiresAt.Before(oldestExp) {
					oldestID = k
					oldestExp = v.ExpiresAt
				}
			}
			if oldestID != "" {
				delete(s.items, oldestID)
			}
		}
	}
	s.items[id] = entry
	s.mu.Unlock()

	return id, base64.RawURLEncoding.EncodeToString(raw), nil
}

// Consume atomically retrieves and deletes a challenge so it can never be replayed.
func (s *WebAuthnChallengeStore) Consume(challengeID, expectedCeremony string, now time.Time) (webAuthnChallenge, error) {
	cid := strings.TrimSpace(challengeID)
	if cid == "" {
		return webAuthnChallenge{}, errors.New("missing challengeId")
	}

	s.mu.Lock()
	ch, ok := s.items[cid]
	if ok {
		delete(s.items, cid)
	}
	s.pruneLocked(now, false)
	s.mu.Unlock()

	if !ok {
		return webAuthnChallenge{}, errors.New("invalid or already consumed WebAuthn challenge")
	}
	if !now.Before(ch.ExpiresAt) {
		return webAuthnChallenge{}, errors.New("WebAuthn challenge expired")
	}
	if ch.Ceremony != expectedCeremony {
		return webAuthnChallenge{}, errors.New("WebAuthn challenge ceremony mismatch")
	}
	return ch, nil
}

// ============================================================================
// Origin Validation, RP ID Derivation & Helpers
// ============================================================================

func decodeOptionalJSONBody(r *http.Request, dst any) error {
	if r == nil || r.Body == nil {
		return nil
	}
	defer r.Body.Close()
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20))
	if err := dec.Decode(dst); err != nil {
		if errors.Is(err, io.EOF) {
			return nil
		}
		return fmt.Errorf("invalid json request body: %w", err)
	}
	return nil
}

func decodeWebAuthnB64(raw string) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, errors.New("empty base64url field")
	}
	encodings := []*base64.Encoding{
		base64.RawURLEncoding,
		base64.URLEncoding,
		base64.RawStdEncoding,
		base64.StdEncoding,
	}
	for _, enc := range encodings {
		if b, err := enc.DecodeString(s); err == nil {
			return b, nil
		}
	}
	return nil, errors.New("invalid base64url encoding")
}

func extractCleanHostname(hostport string) string {
	s := strings.TrimSpace(hostport)
	if s == "" {
		return ""
	}
	if strings.Contains(s, "://") {
		if u, err := url.Parse(s); err == nil && u.Hostname() != "" {
			return strings.ToLower(u.Hostname())
		}
	}
	if u, err := url.Parse("http://" + s); err == nil && u.Hostname() != "" {
		return strings.ToLower(u.Hostname())
	}
	if h, _, err := net.SplitHostPort(s); err == nil && h != "" {
		return strings.ToLower(strings.Trim(h, "[]"))
	}
	return strings.ToLower(strings.Trim(s, "[]"))
}

// deriveWebAuthnRPID validates the HTTP Origin header and derives the relying party ID
// from the validated Origin hostname (if present) or r.Host hostname (stripping port).
func deriveWebAuthnRPID(r *http.Request, publicServerURL string, allowedOrigins ...string) (string, error) {
	if !IsAllowedBrowserOrigin(r, publicServerURL, allowedOrigins...) {
		return "", errWebAuthnOriginNotAllowed
	}
	if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" {
		ou, err := url.Parse(origin)
		if err != nil || ou.Hostname() == "" {
			return "", errWebAuthnOriginNotAllowed
		}
		return strings.ToLower(ou.Hostname()), nil
	}
	if r != nil {
		if h := extractCleanHostname(r.Host); h != "" {
			return h, nil
		}
	}
	if h := extractCleanHostname(publicServerURL); h != "" {
		return h, nil
	}
	return "localhost", nil
}

// verifyWebAuthnClientOrigin validates clientDataJSON.origin against IsAllowedBrowserOrigin
// and confirms RP ID domain compatibility.
func verifyWebAuthnClientOrigin(r *http.Request, clientOrigin, expectedRPID, publicServerURL string, allowedOrigins ...string) error {
	if !IsAllowedBrowserOrigin(r, publicServerURL, allowedOrigins...) {
		return errWebAuthnOriginNotAllowed
	}
	co := strings.TrimSpace(clientOrigin)
	if co == "" {
		return errWebAuthnOriginNotAllowed
	}
	ou, err := url.Parse(co)
	if err != nil || ou.Host == "" || ou.Hostname() == "" {
		return errWebAuthnOriginNotAllowed
	}
	scheme := strings.ToLower(ou.Scheme)
	if scheme != "https" && scheme != "http" {
		return errWebAuthnOriginNotAllowed
	}

	syntheticReq := &http.Request{
		Host:   "",
		Header: http.Header{"Origin": []string{co}},
	}
	if r != nil {
		syntheticReq.Host = r.Host
		if hdrOrigin := strings.TrimSpace(r.Header.Get("Origin")); hdrOrigin != "" {
			hu, herr := url.Parse(hdrOrigin)
			if herr != nil || !strings.EqualFold(hu.Scheme, ou.Scheme) || !strings.EqualFold(hu.Host, ou.Host) {
				return errWebAuthnOriginNotAllowed
			}
		}
	}
	if !IsAllowedBrowserOrigin(syntheticReq, publicServerURL, allowedOrigins...) {
		return errWebAuthnOriginNotAllowed
	}

	originHost := strings.ToLower(ou.Hostname())
	rpID := strings.ToLower(strings.TrimSpace(expectedRPID))
	if rpID == "" {
		return errors.New("missing expected rpId")
	}
	if originHost != rpID && !strings.HasSuffix(originHost, "."+rpID) {
		return fmt.Errorf("clientDataJSON origin host %q does not match rpId %q", originHost, rpID)
	}
	return nil
}

func normalizePasskeyName(name, fallback string) (string, error) {
	s := strings.TrimSpace(name)
	if s == "" {
		s = strings.TrimSpace(fallback)
	}
	if s == "" {
		s = defaultPasskeyDisplayName
	}
	if len(s) > maxPasskeyNameBytes || utf8.RuneCountInString(s) > maxPasskeyNameRunes {
		return "", fmt.Errorf("通行密钥名称不能超过 %d 个字符", maxPasskeyNameRunes)
	}
	return s, nil
}

func sanitizeTransports(raw []string) []string {
	if len(raw) == 0 {
		return nil
	}
	allowed := map[string]bool{
		"internal":   true,
		"hybrid":     true,
		"usb":        true,
		"nfc":        true,
		"ble":        true,
		"cable":      true,
		"smart-card": true,
	}
	out := make([]string, 0, len(raw))
	seen := make(map[string]struct{}, len(raw))
	for _, item := range raw {
		t := strings.ToLower(strings.TrimSpace(item))
		if t == "" || !allowed[t] {
			continue
		}
		if _, dup := seen[t]; !dup {
			seen[t] = struct{}{}
			out = append(out, t)
		}
		if len(out) >= 8 {
			break
		}
	}
	return out
}

func formatAAGUID(b []byte) string {
	if len(b) != 16 {
		return ""
	}
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func matchesWebAuthnUserHandle(userHandleRaw, userID string) bool {
	uh := strings.TrimSpace(userHandleRaw)
	if uh == "" {
		return true
	}
	expectedB64 := base64.RawURLEncoding.EncodeToString([]byte(userID))
	if subtle.ConstantTimeCompare([]byte(uh), []byte(expectedB64)) == 1 {
		return true
	}
	if subtle.ConstantTimeCompare([]byte(uh), []byte(userID)) == 1 {
		return true
	}
	if decoded, err := decodeWebAuthnB64(uh); err == nil {
		if subtle.ConstantTimeCompare(decoded, []byte(userID)) == 1 {
			return true
		}
		if subtle.ConstantTimeCompare(decoded, []byte(expectedB64)) == 1 {
			return true
		}
	}
	return false
}

// ============================================================================
// Registration & Assertion Verification
// ============================================================================

type verifiedRegistration struct {
	CredentialID   string
	Algorithm      int
	PublicKeyB64   string
	SignCount      uint32
	AAGUID         string
	BackupEligible bool
	BackupState    bool
}

type verifiedAssertion struct {
	NewSignCount   uint32
	BackupEligible bool
	BackupState    bool
}

func verifyClientDataJSON(rawB64, expectedType string, expectedChallenge []byte, expectedRPID string, r *http.Request, publicServerURL string, allowedOrigins ...string) ([]byte, error) {
	clientBytes, err := decodeWebAuthnB64(rawB64)
	if err != nil {
		return nil, fmt.Errorf("invalid clientDataJSON encoding: %w", err)
	}
	if len(clientBytes) == 0 || len(clientBytes) > 16*1024 {
		return nil, errors.New("invalid clientDataJSON size")
	}

	var cd collectedClientData
	if err := json.Unmarshal(clientBytes, &cd); err != nil {
		return nil, fmt.Errorf("malformed clientDataJSON: %w", err)
	}
	if cd.Type != expectedType {
		return nil, fmt.Errorf("unexpected clientDataJSON.type %q", cd.Type)
	}
	if cd.CrossOrigin {
		return nil, errors.New("cross-origin WebAuthn ceremonies are not allowed")
	}

	gotChallenge, err := decodeWebAuthnB64(cd.Challenge)
	if err != nil || subtle.ConstantTimeCompare(gotChallenge, expectedChallenge) != 1 {
		return nil, errors.New("WebAuthn challenge mismatch")
	}

	if err := verifyWebAuthnClientOrigin(r, cd.Origin, expectedRPID, publicServerURL, allowedOrigins...); err != nil {
		return nil, err
	}

	return clientBytes, nil
}

func verifyRegistrationCeremony(
	ch webAuthnChallenge,
	credIDField, rawIDField, credType, clientDataB64, attestationObjB64 string,
	r *http.Request,
	publicServerURL string,
	allowedOrigins ...string,
) (*verifiedRegistration, error) {
	if credType != "" && credType != "public-key" {
		return nil, errors.New("unsupported credential type")
	}

	if _, err := verifyClientDataJSON(clientDataB64, "webauthn.create", ch.Challenge, ch.RPID, r, publicServerURL, allowedOrigins...); err != nil {
		return nil, err
	}

	attBytes, err := decodeWebAuthnB64(attestationObjB64)
	if err != nil {
		return nil, fmt.Errorf("invalid attestationObject encoding: %w", err)
	}
	attVal, err := decodeCBORExact(attBytes)
	if err != nil || attVal.kind != cborMap {
		return nil, errors.New("malformed CBOR attestationObject")
	}

	authDataVal, ok := attVal.mapGetText("authData")
	if !ok || authDataVal.kind != cborBytes {
		return nil, errors.New("attestationObject missing authData byte string")
	}
	authData := authDataVal.bytes
	if len(authData) < 55 {
		return nil, errors.New("authenticatorData too short for attested credential")
	}

	expectedRPHash := sha256.Sum256([]byte(strings.ToLower(ch.RPID)))
	if subtle.ConstantTimeCompare(authData[0:32], expectedRPHash[:]) != 1 {
		return nil, errors.New("authenticatorData rpIdHash mismatch")
	}

	flags := authData[32]
	if (flags & authDataFlagUP) == 0 {
		return nil, errors.New("authenticatorData missing User Present (UP) flag")
	}
	if (flags & authDataFlagAT) == 0 {
		return nil, errors.New("authenticatorData missing Attested Credential Data (AT) flag")
	}
	backupEligible := (flags & authDataFlagBE) != 0
	backupState := (flags & authDataFlagBS) != 0
	signCount := binary.BigEndian.Uint32(authData[33:37])
	aaguid := formatAAGUID(authData[37:53])

	credIDLen := int(binary.BigEndian.Uint16(authData[53:55]))
	if credIDLen <= 0 || credIDLen > 1023 || 55+credIDLen >= len(authData) {
		return nil, errors.New("invalid attested credentialId length")
	}
	rawCredID := authData[55 : 55+credIDLen]

	if strings.TrimSpace(credIDField) != "" {
		b, derr := decodeWebAuthnB64(credIDField)
		if derr != nil || subtle.ConstantTimeCompare(b, rawCredID) != 1 {
			return nil, errors.New("credential.id does not match attested credentialId")
		}
	}
	if strings.TrimSpace(rawIDField) != "" {
		b, derr := decodeWebAuthnB64(rawIDField)
		if derr != nil || subtle.ConstantTimeCompare(b, rawCredID) != 1 {
			return nil, errors.New("credential.rawId does not match attested credentialId")
		}
	}

	canonicalCredID := base64.RawURLEncoding.EncodeToString(rawCredID)
	if len(canonicalCredID) > 512 {
		return nil, errors.New("credentialId exceeds maximum supported length")
	}

	coseVal, nextOffset, err := decodeCBORFirst(authData, 55+credIDLen)
	if err != nil || coseVal.kind != cborMap {
		return nil, errors.New("malformed COSE_Key in authenticatorData")
	}
	if (flags & authDataFlagED) != 0 {
		if nextOffset < len(authData) {
			extVal, endOffset, extErr := decodeCBORFirst(authData, nextOffset)
			if extErr != nil || extVal.kind != cborMap || endOffset != len(authData) {
				return nil, errors.New("malformed authenticatorData extensions")
			}
		}
	} else if nextOffset != len(authData) {
		return nil, errors.New("unexpected trailing bytes in authenticatorData")
	}

	alg, pubKeyB64, err := parseAndEncodeCOSEPublicKey(coseVal)
	if err != nil {
		return nil, err
	}

	return &verifiedRegistration{
		CredentialID:   canonicalCredID,
		Algorithm:      alg,
		PublicKeyB64:   pubKeyB64,
		SignCount:      signCount,
		AAGUID:         aaguid,
		BackupEligible: backupEligible,
		BackupState:    backupState,
	}, nil
}

func verifyAssertionCeremony(
	ch webAuthnChallenge,
	storedAlg int,
	storedPubKeyB64 string,
	storedSignCount uint32,
	clientDataB64, authDataB64, sigB64 string,
	r *http.Request,
	publicServerURL string,
	allowedOrigins ...string,
) (*verifiedAssertion, error) {
	clientBytes, err := verifyClientDataJSON(clientDataB64, "webauthn.get", ch.Challenge, ch.RPID, r, publicServerURL, allowedOrigins...)
	if err != nil {
		return nil, err
	}

	authData, err := decodeWebAuthnB64(authDataB64)
	if err != nil || len(authData) < 37 || len(authData) > 16*1024 {
		return nil, errors.New("invalid authenticatorData")
	}

	expectedRPHash := sha256.Sum256([]byte(strings.ToLower(ch.RPID)))
	if subtle.ConstantTimeCompare(authData[0:32], expectedRPHash[:]) != 1 {
		return nil, errors.New("authenticatorData rpIdHash mismatch")
	}

	flags := authData[32]
	if (flags & authDataFlagUP) == 0 {
		return nil, errors.New("authenticatorData missing User Present (UP) flag")
	}
	backupEligible := (flags & authDataFlagBE) != 0
	backupState := (flags & authDataFlagBS) != 0
	newSignCount := binary.BigEndian.Uint32(authData[33:37])

	// iCloud Keychain synced passkeys regularly report signCount = 0; only reject as cloned
	// when both storedSignCount > 0 and newSignCount > 0 and newSignCount <= storedSignCount.
	if storedSignCount > 0 && newSignCount > 0 && newSignCount <= storedSignCount {
		return nil, errWebAuthnClonedCredential
	}

	sigBytes, err := decodeWebAuthnB64(sigB64)
	if err != nil || len(sigBytes) == 0 || len(sigBytes) > 2048 {
		return nil, errors.New("invalid WebAuthn signature encoding")
	}

	clientHash := sha256.Sum256(clientBytes)
	verificationData := make([]byte, 0, len(authData)+sha256.Size)
	verificationData = append(verificationData, authData...)
	verificationData = append(verificationData, clientHash[:]...)

	if err := verifyWebAuthnSignature(storedAlg, storedPubKeyB64, verificationData, sigBytes); err != nil {
		return nil, err
	}

	nextSignCount := storedSignCount
	if newSignCount > storedSignCount {
		nextSignCount = newSignCount
	}

	return &verifiedAssertion{
		NewSignCount:   nextSignCount,
		BackupEligible: backupEligible,
		BackupState:    backupState,
	}, nil
}

// ============================================================================
// COSE_Key Parsing & Cryptographic Signature Verification (ES256, EdDSA, RS256)
// ============================================================================

func parseAndEncodeCOSEPublicKey(m cborValue) (int, string, error) {
	ktyVal, ok1 := m.mapGetInt(1)
	algVal, ok3 := m.mapGetInt(3)
	if !ok1 || !ok3 {
		return 0, "", errors.New("COSE_Key missing kty or alg")
	}
	kty, okKty := ktyVal.asInt64()
	alg, okAlg := algVal.asInt64()
	if !okKty || !okAlg {
		return 0, "", errors.New("COSE_Key invalid kty or alg integer")
	}

	switch alg {
	case COSEAlgES256:
		if kty != coseKtyEC2 {
			return 0, "", errors.New("COSE_Key ES256 requires kty=2 (EC2)")
		}
		crvVal, okCrv := m.mapGetInt(-1)
		xVal, okX := m.mapGetInt(-2)
		yVal, okY := m.mapGetInt(-3)
		if !okCrv || !okX || !okY || xVal.kind != cborBytes || yVal.kind != cborBytes {
			return 0, "", errors.New("COSE_Key ES256 missing crv/x/y")
		}
		crv, okCrvInt := crvVal.asInt64()
		if !okCrvInt || crv != coseCrvP256 {
			return 0, "", errors.New("COSE_Key ES256 requires P-256 curve (crv=1)")
		}
		if len(xVal.bytes) != 32 || len(yVal.bytes) != 32 {
			return 0, "", errors.New("COSE_Key ES256 requires 32-byte x and y coordinates")
		}
		uncompressed := make([]byte, 65)
		uncompressed[0] = 0x04
		copy(uncompressed[1:33], xVal.bytes)
		copy(uncompressed[33:65], yVal.bytes)
		if _, err := ecdh.P256().NewPublicKey(uncompressed); err != nil {
			return 0, "", errors.New("COSE_Key ES256 point is not on P-256 curve")
		}
		ecPub := &ecdsa.PublicKey{
			Curve: elliptic.P256(),
			X:     new(big.Int).SetBytes(xVal.bytes),
			Y:     new(big.Int).SetBytes(yVal.bytes),
		}
		der, err := x509.MarshalPKIXPublicKey(ecPub)
		if err != nil {
			return 0, "", fmt.Errorf("marshal P-256 public key: %w", err)
		}
		return COSEAlgES256, base64.RawURLEncoding.EncodeToString(der), nil

	case COSEAlgEdDSA:
		if kty != coseKtyOKP {
			return 0, "", errors.New("COSE_Key EdDSA requires kty=1 (OKP)")
		}
		crvVal, okCrv := m.mapGetInt(-1)
		xVal, okX := m.mapGetInt(-2)
		if !okCrv || !okX || xVal.kind != cborBytes {
			return 0, "", errors.New("COSE_Key EdDSA missing crv/x")
		}
		crv, okCrvInt := crvVal.asInt64()
		if !okCrvInt || crv != coseCrvEd25519 {
			return 0, "", errors.New("COSE_Key EdDSA requires Ed25519 curve (crv=6)")
		}
		if len(xVal.bytes) != ed25519.PublicKeySize {
			return 0, "", errors.New("COSE_Key EdDSA requires 32-byte Ed25519 public key")
		}
		edPub := ed25519.PublicKey(append([]byte(nil), xVal.bytes...))
		der, err := x509.MarshalPKIXPublicKey(edPub)
		if err != nil {
			return 0, "", fmt.Errorf("marshal Ed25519 public key: %w", err)
		}
		return COSEAlgEdDSA, base64.RawURLEncoding.EncodeToString(der), nil

	case COSEAlgRS256:
		if kty != coseKtyRSA {
			return 0, "", errors.New("COSE_Key RS256 requires kty=3 (RSA)")
		}
		nVal, okN := m.mapGetInt(-1)
		eVal, okE := m.mapGetInt(-2)
		if !okN || !okE || nVal.kind != cborBytes || eVal.kind != cborBytes {
			return 0, "", errors.New("COSE_Key RS256 missing modulus n or exponent e")
		}
		n := new(big.Int).SetBytes(nVal.bytes)
		eBig := new(big.Int).SetBytes(eVal.bytes)
		if n.BitLen() < 2048 || n.BitLen() > 8192 || n.Bit(0) != 1 {
			return 0, "", errors.New("COSE_Key RS256 modulus must be an odd 2048..8192-bit integer")
		}
		if !eBig.IsInt64() || eBig.BitLen() > 31 {
			return 0, "", errors.New("COSE_Key RS256 exponent out of range")
		}
		e := int(eBig.Int64())
		if e < 3 || e%2 == 0 {
			return 0, "", errors.New("COSE_Key RS256 exponent must be an odd integer >= 3")
		}
		rsaPub := &rsa.PublicKey{N: n, E: e}
		der, err := x509.MarshalPKIXPublicKey(rsaPub)
		if err != nil {
			return 0, "", fmt.Errorf("marshal RSA public key: %w", err)
		}
		return COSEAlgRS256, base64.RawURLEncoding.EncodeToString(der), nil

	default:
		return 0, "", fmt.Errorf("unsupported COSE algorithm %d", alg)
	}
}

func verifyWebAuthnSignature(alg int, pubKeyB64 string, verificationData, signature []byte) error {
	der, err := decodeWebAuthnB64(pubKeyB64)
	if err != nil {
		return errors.New("corrupted stored passkey public key")
	}
	parsedPub, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return errors.New("failed to parse stored passkey public key")
	}

	switch alg {
	case COSEAlgES256:
		ecPub, ok := parsedPub.(*ecdsa.PublicKey)
		if !ok || ecPub.Curve != elliptic.P256() {
			return errors.New("stored passkey public key type mismatch for ES256")
		}
		sum := sha256.Sum256(verificationData)
		if !ecdsa.VerifyASN1(ecPub, sum[:], signature) {
			return errors.New("ES256 passkey signature verification failed")
		}
		return nil

	case COSEAlgEdDSA:
		edPub, ok := parsedPub.(ed25519.PublicKey)
		if !ok || len(edPub) != ed25519.PublicKeySize {
			return errors.New("stored passkey public key type mismatch for EdDSA")
		}
		if len(signature) != ed25519.SignatureSize || !ed25519.Verify(edPub, verificationData, signature) {
			return errors.New("EdDSA passkey signature verification failed")
		}
		return nil

	case COSEAlgRS256:
		rsaPub, ok := parsedPub.(*rsa.PublicKey)
		if !ok {
			return errors.New("stored passkey public key type mismatch for RS256")
		}
		sum := sha256.Sum256(verificationData)
		if err := rsa.VerifyPKCS1v15(rsaPub, crypto.SHA256, sum[:], signature); err != nil {
			return errors.New("RS256 passkey signature verification failed")
		}
		return nil

	default:
		return fmt.Errorf("unsupported passkey algorithm %d", alg)
	}
}

// ============================================================================
// Safe, Bounded RFC 8949 CBOR Decoder
// ============================================================================

type cborKind uint8

const (
	cborUint cborKind = iota
	cborNeg
	cborBytes
	cborText
	cborArray
	cborMap
	cborSimple
)

type cborPair struct {
	key cborValue
	val cborValue
}

type cborValue struct {
	kind  cborKind
	u64   uint64
	bytes []byte
	str   string
	array []cborValue
	pairs []cborPair
}

func (v cborValue) asInt64() (int64, bool) {
	switch v.kind {
	case cborUint:
		if v.u64 > math.MaxInt64 {
			return 0, false
		}
		return int64(v.u64), true
	case cborNeg:
		if v.u64 > math.MaxInt64 {
			return 0, false
		}
		return -1 - int64(v.u64), true
	default:
		return 0, false
	}
}

func (v cborValue) mapGetText(key string) (cborValue, bool) {
	if v.kind != cborMap {
		return cborValue{}, false
	}
	for _, p := range v.pairs {
		if p.key.kind == cborText && p.key.str == key {
			return p.val, true
		}
	}
	return cborValue{}, false
}

func (v cborValue) mapGetInt(key int64) (cborValue, bool) {
	if v.kind != cborMap {
		return cborValue{}, false
	}
	for _, p := range v.pairs {
		if k, ok := p.key.asInt64(); ok && k == key {
			return p.val, true
		}
	}
	return cborValue{}, false
}

func decodeCBORExact(data []byte) (cborValue, error) {
	val, next, err := decodeCBORFirst(data, 0)
	if err != nil {
		return cborValue{}, err
	}
	if next != len(data) {
		return cborValue{}, errors.New("trailing bytes after CBOR object")
	}
	return val, nil
}

func decodeCBORFirst(data []byte, start int) (cborValue, int, error) {
	if len(data) > maxWebAuthnCBORBytes {
		return cborValue{}, 0, errors.New("CBOR payload exceeds maximum allowed size")
	}
	if start < 0 || start >= len(data) {
		return cborValue{}, 0, errors.New("CBOR offset out of bounds")
	}
	budget := maxCBORItemBudget
	return decodeCBORItem(data, start, 0, &budget)
}

func readCBORArg(data []byte, pos int, addInfo byte) (uint64, int, error) {
	switch {
	case addInfo < 24:
		return uint64(addInfo), pos, nil
	case addInfo == 24:
		if pos+1 > len(data) {
			return 0, 0, io.ErrUnexpectedEOF
		}
		return uint64(data[pos]), pos + 1, nil
	case addInfo == 25:
		if pos+2 > len(data) {
			return 0, 0, io.ErrUnexpectedEOF
		}
		return uint64(binary.BigEndian.Uint16(data[pos : pos+2])), pos + 2, nil
	case addInfo == 26:
		if pos+4 > len(data) {
			return 0, 0, io.ErrUnexpectedEOF
		}
		return uint64(binary.BigEndian.Uint32(data[pos : pos+4])), pos + 4, nil
	case addInfo == 27:
		if pos+8 > len(data) {
			return 0, 0, io.ErrUnexpectedEOF
		}
		return binary.BigEndian.Uint64(data[pos : pos+8]), pos + 8, nil
	default:
		return 0, 0, errors.New("unsupported CBOR additional info")
	}
}

func decodeCBORItem(data []byte, offset, depth int, budget *int) (cborValue, int, error) {
	if depth > maxCBORDepth {
		return cborValue{}, 0, errors.New("CBOR nesting depth exceeded")
	}
	if *budget <= 0 {
		return cborValue{}, 0, errors.New("CBOR item count budget exceeded")
	}
	*budget--

	if offset >= len(data) {
		return cborValue{}, 0, io.ErrUnexpectedEOF
	}
	initial := data[offset]
	major := initial >> 5
	addInfo := initial & 0x1f
	pos := offset + 1

	switch major {
	case 0: // Unsigned integer
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		return cborValue{kind: cborUint, u64: arg}, nextPos, nil

	case 1: // Negative integer (-1 - arg)
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		return cborValue{kind: cborNeg, u64: arg}, nextPos, nil

	case 2: // Byte string
		if addInfo == 31 {
			var joined []byte
			for {
				if pos >= len(data) {
					return cborValue{}, 0, io.ErrUnexpectedEOF
				}
				if data[pos] == 0xff {
					pos++
					break
				}
				if (data[pos]>>5) != 2 || (data[pos]&0x1f) == 31 {
					return cborValue{}, 0, errors.New("invalid indefinite CBOR byte string chunk")
				}
				chunk, nextPos, err := decodeCBORItem(data, pos, depth+1, budget)
				if err != nil {
					return cborValue{}, 0, err
				}
				if len(joined)+len(chunk.bytes) > maxWebAuthnCBORBytes {
					return cborValue{}, 0, errors.New("CBOR byte string too large")
				}
				joined = append(joined, chunk.bytes...)
				pos = nextPos
			}
			return cborValue{kind: cborBytes, bytes: joined}, pos, nil
		}
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		if arg > uint64(len(data)-nextPos) {
			return cborValue{}, 0, io.ErrUnexpectedEOF
		}
		end := nextPos + int(arg)
		buf := make([]byte, int(arg))
		copy(buf, data[nextPos:end])
		return cborValue{kind: cborBytes, bytes: buf}, end, nil

	case 3: // Text string
		if addInfo == 31 {
			var sb strings.Builder
			for {
				if pos >= len(data) {
					return cborValue{}, 0, io.ErrUnexpectedEOF
				}
				if data[pos] == 0xff {
					pos++
					break
				}
				if (data[pos]>>5) != 3 || (data[pos]&0x1f) == 31 {
					return cborValue{}, 0, errors.New("invalid indefinite CBOR text string chunk")
				}
				chunk, nextPos, err := decodeCBORItem(data, pos, depth+1, budget)
				if err != nil {
					return cborValue{}, 0, err
				}
				if sb.Len()+len(chunk.str) > maxWebAuthnCBORBytes {
					return cborValue{}, 0, errors.New("CBOR text string too large")
				}
				sb.WriteString(chunk.str)
				pos = nextPos
			}
			return cborValue{kind: cborText, str: sb.String()}, pos, nil
		}
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		if arg > uint64(len(data)-nextPos) {
			return cborValue{}, 0, io.ErrUnexpectedEOF
		}
		end := nextPos + int(arg)
		s := string(data[nextPos:end])
		if !utf8.ValidString(s) {
			return cborValue{}, 0, errors.New("invalid UTF-8 in CBOR text string")
		}
		return cborValue{kind: cborText, str: s}, end, nil

	case 4: // Array
		if addInfo == 31 {
			var items []cborValue
			for {
				if pos >= len(data) {
					return cborValue{}, 0, io.ErrUnexpectedEOF
				}
				if data[pos] == 0xff {
					pos++
					break
				}
				if len(items) >= maxCBORCollectionEntries {
					return cborValue{}, 0, errors.New("CBOR array too large")
				}
				elem, nextPos, err := decodeCBORItem(data, pos, depth+1, budget)
				if err != nil {
					return cborValue{}, 0, err
				}
				items = append(items, elem)
				pos = nextPos
			}
			return cborValue{kind: cborArray, array: items}, pos, nil
		}
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		if arg > uint64(len(data)-nextPos) || arg > maxCBORCollectionEntries {
			return cborValue{}, 0, errors.New("CBOR array length out of bounds")
		}
		items := make([]cborValue, 0, int(arg))
		cur := nextPos
		for i := 0; i < int(arg); i++ {
			elem, np, err := decodeCBORItem(data, cur, depth+1, budget)
			if err != nil {
				return cborValue{}, 0, err
			}
			items = append(items, elem)
			cur = np
		}
		return cborValue{kind: cborArray, array: items}, cur, nil

	case 5: // Map
		if addInfo == 31 {
			var pairs []cborPair
			for {
				if pos >= len(data) {
					return cborValue{}, 0, io.ErrUnexpectedEOF
				}
				if data[pos] == 0xff {
					pos++
					break
				}
				if len(pairs) >= maxCBORCollectionEntries {
					return cborValue{}, 0, errors.New("CBOR map too large")
				}
				k, np1, err := decodeCBORItem(data, pos, depth+1, budget)
				if err != nil {
					return cborValue{}, 0, err
				}
				v, np2, err := decodeCBORItem(data, np1, depth+1, budget)
				if err != nil {
					return cborValue{}, 0, err
				}
				pairs = append(pairs, cborPair{key: k, val: v})
				pos = np2
			}
			return cborValue{kind: cborMap, pairs: pairs}, pos, nil
		}
		arg, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		if arg > uint64((len(data)-nextPos)/2) || arg > maxCBORCollectionEntries {
			return cborValue{}, 0, errors.New("CBOR map length out of bounds")
		}
		pairs := make([]cborPair, 0, int(arg))
		cur := nextPos
		for i := 0; i < int(arg); i++ {
			k, np1, err := decodeCBORItem(data, cur, depth+1, budget)
			if err != nil {
				return cborValue{}, 0, err
			}
			v, np2, err := decodeCBORItem(data, np1, depth+1, budget)
			if err != nil {
				return cborValue{}, 0, err
			}
			pairs = append(pairs, cborPair{key: k, val: v})
			cur = np2
		}
		return cborValue{kind: cborMap, pairs: pairs}, cur, nil

	case 6: // Semantic tag
		_, nextPos, err := readCBORArg(data, pos, addInfo)
		if err != nil {
			return cborValue{}, 0, err
		}
		return decodeCBORItem(data, nextPos, depth+1, budget)

	case 7: // Floating-point / simple values
		switch {
		case addInfo < 24:
			return cborValue{kind: cborSimple, u64: uint64(addInfo)}, pos, nil
		case addInfo == 24:
			if pos+1 > len(data) {
				return cborValue{}, 0, io.ErrUnexpectedEOF
			}
			return cborValue{kind: cborSimple, u64: uint64(data[pos])}, pos + 1, nil
		case addInfo == 25:
			if pos+2 > len(data) {
				return cborValue{}, 0, io.ErrUnexpectedEOF
			}
			return cborValue{kind: cborSimple}, pos + 2, nil
		case addInfo == 26:
			if pos+4 > len(data) {
				return cborValue{}, 0, io.ErrUnexpectedEOF
			}
			return cborValue{kind: cborSimple}, pos + 4, nil
		case addInfo == 27:
			if pos+8 > len(data) {
				return cborValue{}, 0, io.ErrUnexpectedEOF
			}
			return cborValue{kind: cborSimple}, pos + 8, nil
		default:
			return cborValue{}, 0, errors.New("unexpected CBOR simple/break byte")
		}

	default:
		return cborValue{}, 0, errors.New("invalid CBOR major type")
	}
}
