package server

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

// ============================================================================
// Spec-Compliant CBOR / COSE / WebAuthn Authenticator Simulator for Tests
// ============================================================================

func cborHead(major byte, arg uint64) []byte {
	prefix := major << 5
	switch {
	case arg < 24:
		return []byte{prefix | byte(arg)}
	case arg <= 0xff:
		return []byte{prefix | 24, byte(arg)}
	case arg <= 0xffff:
		var b [3]byte
		b[0] = prefix | 25
		binary.BigEndian.PutUint16(b[1:], uint16(arg))
		return b[:]
	case arg <= 0xffffffff:
		var b [5]byte
		b[0] = prefix | 26
		binary.BigEndian.PutUint32(b[1:], uint32(arg))
		return b[:]
	default:
		var b [9]byte
		b[0] = prefix | 27
		binary.BigEndian.PutUint64(b[1:], arg)
		return b[:]
	}
}

func cborEncodeInt(v int64) []byte {
	if v >= 0 {
		return cborHead(0, uint64(v))
	}
	return cborHead(1, uint64(-1-v))
}

func cborEncodeBytes(b []byte) []byte {
	out := cborHead(2, uint64(len(b)))
	return append(out, b...)
}

func cborEncodeText(s string) []byte {
	out := cborHead(3, uint64(len(s)))
	return append(out, []byte(s)...)
}

type testCBOREntry struct {
	key []byte
	val []byte
}

func cborEncodeMap(entries []testCBOREntry) []byte {
	out := cborHead(5, uint64(len(entries)))
	for _, e := range entries {
		out = append(out, e.key...)
		out = append(out, e.val...)
	}
	return out
}

func pad32(b []byte) []byte {
	out := make([]byte, 32)
	copy(out[32-len(b):], b)
	return out
}

func encodeCOSEKeyES256(pub *ecdsa.PublicKey) []byte {
	return cborEncodeMap([]testCBOREntry{
		{cborEncodeInt(1), cborEncodeInt(coseKtyEC2)},
		{cborEncodeInt(3), cborEncodeInt(COSEAlgES256)},
		{cborEncodeInt(-1), cborEncodeInt(coseCrvP256)},
		{cborEncodeInt(-2), cborEncodeBytes(pad32(pub.X.Bytes()))},
		{cborEncodeInt(-3), cborEncodeBytes(pad32(pub.Y.Bytes()))},
	})
}

func encodeCOSEKeyEd25519(pub ed25519.PublicKey) []byte {
	return cborEncodeMap([]testCBOREntry{
		{cborEncodeInt(1), cborEncodeInt(coseKtyOKP)},
		{cborEncodeInt(3), cborEncodeInt(COSEAlgEdDSA)},
		{cborEncodeInt(-1), cborEncodeInt(coseCrvEd25519)},
		{cborEncodeInt(-2), cborEncodeBytes(pub)},
	})
}

func encodeCOSEKeyRS256(pub *rsa.PublicKey) []byte {
	eBuf := make([]byte, 4)
	binary.BigEndian.PutUint32(eBuf, uint32(pub.E))
	eTrim := bytes.TrimLeft(eBuf, "\x00")
	return cborEncodeMap([]testCBOREntry{
		{cborEncodeInt(1), cborEncodeInt(coseKtyRSA)},
		{cborEncodeInt(3), cborEncodeInt(COSEAlgRS256)},
		{cborEncodeInt(-1), cborEncodeBytes(pub.N.Bytes())},
		{cborEncodeInt(-2), cborEncodeBytes(eTrim)},
	})
}

func buildAttestationObject(rpID string, flags byte, signCount uint32, aaguidHex string, rawCredID, coseKeyCBOR, extCBOR []byte) string {
	rpHash := sha256.Sum256([]byte(rpID))
	var authData []byte
	authData = append(authData, rpHash[:]...)
	authData = append(authData, flags)
	var sc [4]byte
	binary.BigEndian.PutUint32(sc[:], signCount)
	authData = append(authData, sc[:]...)

	aaguidBytes, err := hex.DecodeString(aaguidHex)
	if err != nil || len(aaguidBytes) != 16 {
		aaguidBytes = make([]byte, 16)
	}
	authData = append(authData, aaguidBytes...)

	var credLen [2]byte
	binary.BigEndian.PutUint16(credLen[:], uint16(len(rawCredID)))
	authData = append(authData, credLen[:]...)
	authData = append(authData, rawCredID...)
	authData = append(authData, coseKeyCBOR...)
	if len(extCBOR) > 0 {
		authData = append(authData, extCBOR...)
	}

	attObj := cborEncodeMap([]testCBOREntry{
		{cborEncodeText("fmt"), cborEncodeText("none")},
		{cborEncodeText("attStmt"), cborEncodeMap(nil)},
		{cborEncodeText("authData"), cborEncodeBytes(authData)},
	})
	return base64.RawURLEncoding.EncodeToString(attObj)
}

func buildAssertionAuthData(rpID string, flags byte, signCount uint32) []byte {
	rpHash := sha256.Sum256([]byte(rpID))
	out := make([]byte, 37)
	copy(out[0:32], rpHash[:])
	out[32] = flags
	binary.BigEndian.PutUint32(out[33:37], signCount)
	return out
}

func buildClientDataJSONB64(typ, challengeB64, origin string) (string, []byte) {
	raw, _ := json.Marshal(map[string]any{
		"type":        typ,
		"challenge":   challengeB64,
		"origin":      origin,
		"crossOrigin": false,
	})
	return base64.RawURLEncoding.EncodeToString(raw), raw
}

func (e *testEnv) doJSONWithOrigin(method, urlStr, origin, token string, reqBody any, dst any) int {
	e.t.Helper()
	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			e.t.Fatalf("marshal request body: %v", err)
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, urlStr, bodyReader)
	if err != nil {
		e.t.Fatalf("new request: %v", err)
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := e.httpCli.Do(req)
	if err != nil {
		e.t.Fatalf("http %s %s: %v", method, urlStr, err)
	}
	defer resp.Body.Close()
	rawResp, _ := io.ReadAll(resp.Body)
	if dst != nil && len(rawResp) > 0 && resp.StatusCode >= 200 && resp.StatusCode < 300 {
		if err := json.Unmarshal(rawResp, dst); err != nil {
			e.t.Fatalf("unmarshal %s %s (%d): %v (body=%s)", method, urlStr, resp.StatusCode, err, string(rawResp))
		}
	}
	return resp.StatusCode
}

// ============================================================================
// End-to-End WebAuthn Passkeys & Admin 2FA Rescue Tests
// ============================================================================

func TestWebAuthnPasskeys_ES256_EdDSA_RS256_iCloudZeroSignCount_DiscoverableAndSecurity(t *testing.T) {
	env := newTestEnv(t)

	// 1. Register admin ("alice") and regular user ("bob")
	var aliceAuth, bobAuth proto.AuthResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "alice",
		Password: "Alice#Password2026",
	}, &aliceAuth); st != http.StatusOK {
		t.Fatalf("register alice failed: %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "bob",
		Password: "Bob#Password2026",
	}, &bobAuth); st != http.StatusOK {
		t.Fatalf("register bob failed: %d", st)
	}
	if bobAuth.User.PasskeyCount != 0 {
		t.Fatalf("expected initial passkeyCount=0, got %d", bobAuth.User.PasskeyCount)
	}

	// 2. Register Passkey #1 for Bob: Apple iCloud Keychain (ES256 P-256, signCount=0, BE=1, BS=1) on localhost:5173
	localOrigin := "http://localhost:5173"
	var regBeginES PasskeyRegisterBeginResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/begin",
		localOrigin,
		bobAuth.AccessToken,
		nil, // empty body must succeed!
		&regBeginES,
	); st != http.StatusOK {
		t.Fatalf("register/begin ES256 failed: %d", st)
	}
	if regBeginES.PublicKey.RP.ID != "localhost" || regBeginES.PublicKey.RP.Name != "SSH Mon" {
		t.Fatalf("unexpected RP info for localhost:5173: %+v", regBeginES.PublicKey.RP)
	}
	if regBeginES.PublicKey.AuthenticatorSelection.ResidentKey != "required" || !regBeginES.PublicKey.AuthenticatorSelection.RequireResidentKey {
		t.Fatalf("expected residentKey=required, got %+v", regBeginES.PublicKey.AuthenticatorSelection)
	}

	ecPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate P-256 key: %v", err)
	}
	credIDES := []byte("icloud-passkey-cred-es256-0001")
	credIDESB64 := base64.RawURLEncoding.EncodeToString(credIDES)
	// Include authenticator extension CBOR (ED flag 0x80) like credProps {rk: true} to test trailing extension parsing!
	extCBOR := cborEncodeMap([]testCBOREntry{
		{cborEncodeText("credProps"), cborEncodeMap([]testCBOREntry{
			{cborEncodeText("rk"), []byte{0xf5}}, // CBOR true
		})},
	})
	iCloudFlags := authDataFlagUP | authDataFlagUV | authDataFlagBE | authDataFlagBS | authDataFlagAT | authDataFlagED
	// Apple iCloud Keychain AAGUID: fbfc3007-154e-4ecc-8c0b-6e020557d7bd
	attES := buildAttestationObject("localhost", iCloudFlags, 0, "fbfc3007154e4ecc8c0b6e020557d7bd", credIDES, encodeCOSEKeyES256(&ecPriv.PublicKey), extCBOR)
	cdRegESB64, _ := buildClientDataJSONB64("webauthn.create", regBeginES.PublicKey.Challenge, localOrigin)

	var createdES proto.PasskeyInfo
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/finish",
		localOrigin,
		bobAuth.AccessToken,
		map[string]any{
			"challengeId": regBeginES.ChallengeID,
			"name":        "", // blank -> defaults to "通行密钥"
			"credential": map[string]any{
				"id":    credIDESB64,
				"rawId": credIDESB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdRegESB64,
					"attestationObject": attES,
					"transports":        []string{"internal", "hybrid"},
				},
			},
		},
		&createdES,
	); st != http.StatusOK {
		t.Fatalf("register/finish ES256 failed: %d", st)
	}
	if createdES.Name != "通行密钥" {
		t.Fatalf("expected default name '通行密钥', got %q", createdES.Name)
	}
	if createdES.AAGUID != "fbfc3007-154e-4ecc-8c0b-6e020557d7bd" {
		t.Fatalf("unexpected AAGUID: %q", createdES.AAGUID)
	}
	if !createdES.BackupEligible || !createdES.BackupState {
		t.Fatalf("expected BE=true BS=true, got BE=%v BS=%v", createdES.BackupEligible, createdES.BackupState)
	}

	// Replaying the exact same registration challengeId must be rejected!
	if replaySt := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/finish",
		localOrigin,
		bobAuth.AccessToken,
		map[string]any{
			"challengeId": regBeginES.ChallengeID,
			"name":        "Replay",
			"credential": map[string]any{
				"id":    credIDESB64,
				"rawId": credIDESB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdRegESB64,
					"attestationObject": attES,
				},
			},
		},
		nil,
	); replaySt == http.StatusOK {
		t.Fatalf("SECURITY FAILURE: registration challenge replay succeeded")
	}

	// 3. Register Passkey #2 for Bob: YubiKey Hardware Key (EdDSA Ed25519, signCount=10, BE=0, BS=0)
	var regBeginEd PasskeyRegisterBeginResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/begin",
		localOrigin,
		bobAuth.AccessToken,
		map[string]string{"name": "YubiKey 5C NFC"},
		&regBeginEd,
	); st != http.StatusOK {
		t.Fatalf("register/begin EdDSA failed: %d", st)
	}
	// ExcludeCredentials must include Passkey #1
	if len(regBeginEd.PublicKey.ExcludeCredentials) != 1 || regBeginEd.PublicKey.ExcludeCredentials[0].ID != credIDESB64 {
		t.Fatalf("expected excludeCredentials to contain first passkey, got %+v", regBeginEd.PublicKey.ExcludeCredentials)
	}

	edPub, edPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate Ed25519 key: %v", err)
	}
	credIDEd := []byte("yubikey-cred-ed25519-0002")
	credIDEdB64 := base64.RawURLEncoding.EncodeToString(credIDEd)
	hwFlags := authDataFlagUP | authDataFlagUV | authDataFlagAT
	attEd := buildAttestationObject("localhost", hwFlags, 10, "2fc0579f811347eab116bb5a8db9202a", credIDEd, encodeCOSEKeyEd25519(edPub), nil)
	cdRegEdB64, _ := buildClientDataJSONB64("webauthn.create", regBeginEd.PublicKey.Challenge, localOrigin)

	var createdEd proto.PasskeyInfo
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/finish",
		localOrigin,
		bobAuth.AccessToken,
		map[string]any{
			"challengeId": regBeginEd.ChallengeID,
			"name":        "YubiKey 5C NFC",
			"credential": map[string]any{
				"id":    credIDEdB64,
				"rawId": credIDEdB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdRegEdB64,
					"attestationObject": attEd,
					"transports":        []string{"usb", "nfc"},
				},
			},
		},
		&createdEd,
	); st != http.StatusOK {
		t.Fatalf("register/finish EdDSA failed: %d", st)
	}

	// 4. Verify passkeyCount == 2 on /auth/me, /auth/security, /admin/users, and GET /auth/passkeys
	var me proto.UserInfo
	if st := env.doJSON(http.MethodGet, "/api/v1/auth/me", bobAuth.AccessToken, nil, &me); st != http.StatusOK || me.PasskeyCount != 2 {
		t.Fatalf("expected /auth/me passkeyCount=2, got st=%d me=%+v", st, me)
	}
	var secUpdated proto.UserInfo
	if st := env.doJSON(http.MethodPut, "/api/v1/auth/security", bobAuth.AccessToken, map[string]bool{
		"requireNodeApproval": true,
	}, &secUpdated); st != http.StatusOK || secUpdated.PasskeyCount != 2 || !secUpdated.RequireNodeApproval {
		t.Fatalf("expected /auth/security passkeyCount=2, got st=%d user=%+v", st, secUpdated)
	}

	var listResp struct {
		Passkeys []proto.PasskeyInfo `json:"passkeys"`
	}
	if st := env.doJSON(http.MethodGet, "/api/v1/auth/passkeys", bobAuth.AccessToken, nil, &listResp); st != http.StatusOK || len(listResp.Passkeys) != 2 {
		t.Fatalf("expected 2 passkeys in GET /auth/passkeys, got st=%d %+v", st, listResp)
	}

	var adminUsersResp struct {
		Users []proto.UserInfo `json:"users"`
	}
	if st := env.doJSON(http.MethodGet, "/api/v1/admin/users", aliceAuth.AccessToken, nil, &adminUsersResp); st != http.StatusOK {
		t.Fatalf("GET /admin/users failed: %d", st)
	}
	foundBob := false
	for _, u := range adminUsersResp.Users {
		if u.ID == bobAuth.User.ID {
			foundBob = true
			if u.PasskeyCount != 2 {
				t.Fatalf("expected /admin/users passkeyCount=2 for bob, got %d", u.PasskeyCount)
			}
		}
	}
	if !foundBob {
		t.Fatalf("bob not found in /admin/users")
	}

	// 5. Discoverable (usernameless) Login with empty JSON `{}` using ES256 iCloud Passkey (signCount=0 repeated twice!)
	for attempt := 0; attempt < 2; attempt++ {
		var loginBegin PasskeyLoginBeginResponse
		if st := env.doJSONWithOrigin(
			http.MethodPost,
			env.baseURL+"/api/v1/auth/passkeys/login/begin",
			localOrigin,
			"",
			map[string]any{},
			&loginBegin,
		); st != http.StatusOK {
			t.Fatalf("discoverable login/begin failed on attempt %d: %d", attempt, st)
		}
		if len(loginBegin.PublicKey.AllowCredentials) != 0 {
			t.Fatalf("expected allowCredentials omitted on usernameless login, got %+v", loginBegin.PublicKey.AllowCredentials)
		}

		cdGetB64, cdGetRaw := buildClientDataJSONB64("webauthn.get", loginBegin.PublicKey.Challenge, localOrigin)
		authData := buildAssertionAuthData("localhost", authDataFlagUP|authDataFlagUV|authDataFlagBE|authDataFlagBS, 0)
		clientHash := sha256.Sum256(cdGetRaw)
		sigInput := append(append([]byte(nil), authData...), clientHash[:]...)
		digest := sha256.Sum256(sigInput)
		derSig, err := ecdsa.SignASN1(rand.Reader, ecPriv, digest[:])
		if err != nil {
			t.Fatalf("ecdsa.SignASN1: %v", err)
		}

		var passkeyLoginResp proto.AuthResponse
		if st := env.doJSONWithOrigin(
			http.MethodPost,
			env.baseURL+"/api/v1/auth/passkeys/login/finish",
			localOrigin,
			"",
			map[string]any{
				"challengeId": loginBegin.ChallengeID,
				"credential": map[string]any{
					"id":    credIDESB64,
					"rawId": credIDESB64,
					"type":  "public-key",
					"response": map[string]any{
						"clientDataJSON":    cdGetB64,
						"authenticatorData": base64.RawURLEncoding.EncodeToString(authData),
						"signature":         base64.RawURLEncoding.EncodeToString(derSig),
						"userHandle":        base64.RawURLEncoding.EncodeToString([]byte(bobAuth.User.ID)),
					},
				},
			},
			&passkeyLoginResp,
		); st != http.StatusOK {
			t.Fatalf("discoverable ES256 login/finish failed on attempt %d: %d", attempt, st)
		}
		if passkeyLoginResp.User.Username != "bob" || passkeyLoginResp.User.PasskeyCount != 2 || passkeyLoginResp.AccessToken == "" {
			t.Fatalf("unexpected passkey login response: %+v", passkeyLoginResp)
		}
	}

	// 6. Username-scoped Login with Ed25519 YubiKey (signCount advances 10 -> 11, then cloned regression signCount=11 MUST fail!)
	var edLoginBegin PasskeyLoginBeginResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/begin",
		localOrigin,
		"",
		map[string]string{"username": "bob"},
		&edLoginBegin,
	); st != http.StatusOK {
		t.Fatalf("username-scoped login/begin failed: %d", st)
	}
	if len(edLoginBegin.PublicKey.AllowCredentials) != 2 {
		t.Fatalf("expected 2 allowCredentials for bob, got %d", len(edLoginBegin.PublicKey.AllowCredentials))
	}

	cdEdGetB64, cdEdGetRaw := buildClientDataJSONB64("webauthn.get", edLoginBegin.PublicKey.Challenge, localOrigin)
	authDataEd11 := buildAssertionAuthData("localhost", authDataFlagUP|authDataFlagUV, 11)
	edClientHash := sha256.Sum256(cdEdGetRaw)
	edSigInput := append(append([]byte(nil), authDataEd11...), edClientHash[:]...)
	edSig := ed25519.Sign(edPriv, edSigInput)

	var edAuthResp proto.AuthResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		localOrigin,
		"",
		map[string]any{
			"challengeId": edLoginBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDEdB64,
				"rawId": credIDEdB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdEdGetB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(authDataEd11),
					"signature":         base64.RawURLEncoding.EncodeToString(edSig),
					"userHandle":        "", // hardware non-discoverable assertion may omit userHandle
				},
			},
		},
		&edAuthResp,
	); st != http.StatusOK {
		t.Fatalf("Ed25519 login/finish failed: %d", st)
	}

	// Replaying the consumed login challengeId MUST fail!
	if replaySt := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		localOrigin,
		"",
		map[string]any{
			"challengeId": edLoginBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDEdB64,
				"rawId": credIDEdB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdEdGetB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(authDataEd11),
					"signature":         base64.RawURLEncoding.EncodeToString(edSig),
				},
			},
		},
		nil,
	); replaySt != http.StatusUnauthorized {
		t.Fatalf("expected 401 replaying login challenge, got %d", replaySt)
	}

	// Cloned hardware authenticator with stale signCount <= 11 MUST fail!
	var cloneBegin PasskeyLoginBeginResponse
	_ = env.doJSONWithOrigin(http.MethodPost, env.baseURL+"/api/v1/auth/passkeys/login/begin", localOrigin, "", nil, &cloneBegin)
	cdCloneB64, cdCloneRaw := buildClientDataJSONB64("webauthn.get", cloneBegin.PublicKey.Challenge, localOrigin)
	authDataClone := buildAssertionAuthData("localhost", authDataFlagUP|authDataFlagUV, 11) // <= stored 11!
	cloneHash := sha256.Sum256(cdCloneRaw)
	cloneSig := ed25519.Sign(edPriv, append(append([]byte(nil), authDataClone...), cloneHash[:]...))
	if cloneSt := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		localOrigin,
		"",
		map[string]any{
			"challengeId": cloneBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDEdB64,
				"rawId": credIDEdB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdCloneB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(authDataClone),
					"signature":         base64.RawURLEncoding.EncodeToString(cloneSig),
				},
			},
		},
		nil,
	); cloneSt != http.StatusUnauthorized {
		t.Fatalf("expected 401 for cloned hardware signCount regression, got %d", cloneSt)
	}

	// 7. Evil phishing origin rejection (both on login/begin and forged clientDataJSON.origin on login/finish)
	if evilBegin := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/begin",
		"https://evil-phishing.example.org",
		"",
		nil,
		nil,
	); evilBegin != http.StatusForbidden {
		t.Fatalf("expected 403 for disallowed Origin on login/begin, got %d", evilBegin)
	}

	var phishBegin PasskeyLoginBeginResponse
	_ = env.doJSONWithOrigin(http.MethodPost, env.baseURL+"/api/v1/auth/passkeys/login/begin", localOrigin, "", nil, &phishBegin)
	cdPhishB64, cdPhishRaw := buildClientDataJSONB64("webauthn.get", phishBegin.PublicKey.Challenge, "https://evil-phishing.example.org")
	authDataPhish := buildAssertionAuthData("localhost", authDataFlagUP|authDataFlagUV, 0)
	phishHash := sha256.Sum256(cdPhishRaw)
	phishDigest := sha256.Sum256(append(append([]byte(nil), authDataPhish...), phishHash[:]...))
	phishSig, _ := ecdsa.SignASN1(rand.Reader, ecPriv, phishDigest[:])
	if phishSt := env.doJSON(
		http.MethodPost,
		"/api/v1/auth/passkeys/login/finish",
		"",
		map[string]any{
			"challengeId": phishBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDESB64,
				"rawId": credIDESB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdPhishB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(authDataPhish),
					"signature":         base64.RawURLEncoding.EncodeToString(phishSig),
				},
			},
		},
		nil,
	); phishSt != http.StatusForbidden {
		t.Fatalf("expected 403 for forged phishing clientDataJSON.origin, got %d", phishSt)
	}

	// 8. Rename & Delete Passkeys + Cross-User IDOR Prevention
	var renamed proto.PasskeyInfo
	if st := env.doJSON(http.MethodPatch, "/api/v1/auth/passkeys/"+createdES.ID, bobAuth.AccessToken, map[string]string{
		"name": "iPhone 16 Pro · iOS 密码",
	}, &renamed); st != http.StatusOK || renamed.Name != "iPhone 16 Pro · iOS 密码" {
		t.Fatalf("rename passkey failed: st=%d renamed=%+v", st, renamed)
	}
	if renamed.LastUsedAt == nil || renamed.LastUsedIP == "" {
		t.Fatalf("expected lastUsedAt and lastUsedIP to be recorded after login, got %+v", renamed)
	}

	// Alice cannot rename or delete Bob's passkey via /api/v1/auth/passkeys/{id}
	if idorSt := env.doJSON(http.MethodDelete, "/api/v1/auth/passkeys/"+createdES.ID, aliceAuth.AccessToken, nil, nil); idorSt != http.StatusNotFound {
		t.Fatalf("expected 404 when another user attempts to delete Bob's passkey, got %d", idorSt)
	}

	if delSt := env.doJSON(http.MethodDelete, "/api/v1/auth/passkeys/"+createdEd.ID, bobAuth.AccessToken, nil, nil); delSt != http.StatusOK {
		t.Fatalf("delete passkey failed: %d", delSt)
	}
	if st := env.doJSON(http.MethodGet, "/api/v1/auth/me", bobAuth.AccessToken, nil, &me); st != http.StatusOK || me.PasskeyCount != 1 {
		t.Fatalf("expected passkeyCount=1 after deleting one passkey, got %d", me.PasskeyCount)
	}
}

func TestWebAuthnSplitDomain_RS256_AndAdminResetTOTP(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "sshmon_split.db")
	cfg := DefaultConfig()
	cfg.DBDriver = "sqlite"
	cfg.DBDSN = dbPath
	cfg.STUNPort1 = 0
	cfg.STUNPort2 = 0
	cfg.UDPRelayPort = 0
	cfg.PublicServerURL = "https://api.sshmon.com"
	cfg.AllowedOrigins = []string{"https://sshmon.com"}

	srv, err := New(cfg)
	if err != nil {
		t.Fatalf("server.New failed: %v", err)
	}
	ln := newPipeListener()
	httpSrv := &http.Server{Handler: srv.Handler()}
	go func() { _ = httpSrv.Serve(ln) }()
	httpCli := &http.Client{
		Transport: &http.Transport{DialContext: ln.DialContext},
		Timeout:   10 * time.Second,
	}
	t.Cleanup(func() {
		_ = httpSrv.Close()
		_ = ln.Close()
		_ = srv.Close()
	})

	env := &testEnv{
		t:       t,
		dbPath:  dbPath,
		srv:     srv,
		httpSrv: httpSrv,
		httpCli: httpCli,
		baseURL: "http://api.sshmon.com",
	}

	// 1. Register admin & tenant
	var adminAuth, tenantAuth proto.AuthResponse
	_ = env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "rootadmin",
		Password: "Admin#Password2026",
	}, &adminAuth)
	_ = env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "charlie",
		Password: "Charlie#Password2026",
	}, &tenantAuth)

	// 2. Split-domain Origin https://sshmon.com -> api.sshmon.com with RS256 (-257 Windows Hello TPM)
	webOrigin := "https://sshmon.com"
	var regBegin PasskeyRegisterBeginResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/begin",
		webOrigin,
		tenantAuth.AccessToken,
		map[string]string{"name": "Windows Hello Surface"},
		&regBegin,
	); st != http.StatusOK {
		t.Fatalf("split-domain register/begin failed: %d", st)
	}
	if regBegin.PublicKey.RP.ID != "sshmon.com" {
		t.Fatalf("expected split-domain rpId 'sshmon.com', got %q", regBegin.PublicKey.RP.ID)
	}

	rsaPriv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate RSA-2048 key: %v", err)
	}
	credIDRSA := []byte("winhello-rs256-cred-0001")
	credIDRSAB64 := base64.RawURLEncoding.EncodeToString(credIDRSA)
	attRSA := buildAttestationObject("sshmon.com", authDataFlagUP|authDataFlagUV|authDataFlagAT, 1, "08987058cadc4b81b6e130de50dcbe96", credIDRSA, encodeCOSEKeyRS256(&rsaPriv.PublicKey), nil)
	cdRegB64, _ := buildClientDataJSONB64("webauthn.create", regBegin.PublicKey.Challenge, webOrigin)

	var rsaInfo proto.PasskeyInfo
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/register/finish",
		webOrigin,
		tenantAuth.AccessToken,
		map[string]any{
			"challengeId": regBegin.ChallengeID,
			"name":        "Windows Hello Surface",
			"credential": map[string]any{
				"id":    credIDRSAB64,
				"rawId": credIDRSAB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdRegB64,
					"attestationObject": attRSA,
					"transports":        []string{"internal"},
				},
			},
		},
		&rsaInfo,
	); st != http.StatusOK {
		t.Fatalf("split-domain RS256 register/finish failed: %d", st)
	}

	// Authenticate via split-domain RS256 assertion
	var loginBegin PasskeyLoginBeginResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/begin",
		webOrigin,
		"",
		nil,
		&loginBegin,
	); st != http.StatusOK || loginBegin.PublicKey.RPID != "sshmon.com" {
		t.Fatalf("split-domain login/begin failed: st=%d resp=%+v", st, loginBegin)
	}
	cdGetB64, cdGetRaw := buildClientDataJSONB64("webauthn.get", loginBegin.PublicKey.Challenge, webOrigin)
	authData := buildAssertionAuthData("sshmon.com", authDataFlagUP|authDataFlagUV, 2)
	cHash := sha256.Sum256(cdGetRaw)
	sum := sha256.Sum256(append(append([]byte(nil), authData...), cHash[:]...))
	rsaSig, err := rsa.SignPKCS1v15(rand.Reader, rsaPriv, crypto.SHA256, sum[:])
	if err != nil {
		t.Fatalf("rsa.SignPKCS1v15: %v", err)
	}
	var rsaLoginResp proto.AuthResponse
	if st := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		webOrigin,
		"",
		map[string]any{
			"challengeId": loginBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDRSAB64,
				"rawId": credIDRSAB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdGetB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(authData),
					"signature":         base64.RawURLEncoding.EncodeToString(rsaSig),
					"userHandle":        tenantAuth.User.ID, // raw user.ID also accepted
				},
			},
		},
		&rsaLoginResp,
	); st != http.StatusOK || rsaLoginResp.User.PasskeyCount != 1 {
		t.Fatalf("split-domain RS256 login/finish failed: st=%d resp=%+v", st, rsaLoginResp)
	}

	// Verify userHandle mismatch is rejected
	var badUHBegin PasskeyLoginBeginResponse
	_ = env.doJSONWithOrigin(http.MethodPost, env.baseURL+"/api/v1/auth/passkeys/login/begin", webOrigin, "", nil, &badUHBegin)
	cdBadUHB64, cdBadUHRaw := buildClientDataJSONB64("webauthn.get", badUHBegin.PublicKey.Challenge, webOrigin)
	adBadUH := buildAssertionAuthData("sshmon.com", authDataFlagUP|authDataFlagUV, 3)
	uhHash := sha256.Sum256(cdBadUHRaw)
	uhSum := sha256.Sum256(append(append([]byte(nil), adBadUH...), uhHash[:]...))
	uhSig, _ := rsa.SignPKCS1v15(rand.Reader, rsaPriv, crypto.SHA256, uhSum[:])
	if badUHSt := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		webOrigin,
		"",
		map[string]any{
			"challengeId": badUHBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDRSAB64,
				"rawId": credIDRSAB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdBadUHB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(adBadUH),
					"signature":         base64.RawURLEncoding.EncodeToString(uhSig),
					"userHandle":        base64.RawURLEncoding.EncodeToString([]byte(adminAuth.User.ID)),
				},
			},
		},
		nil,
	); badUHSt != http.StatusUnauthorized {
		t.Fatalf("expected 401 on mismatched userHandle, got %d", badUHSt)
	}

	// Verify PATCH /admin/users/{id} preserves passkeyCount, and disabled user cannot log in via passkey
	var patchedUser proto.UserInfo
	if st := env.doJSON(http.MethodPatch, "/api/v1/admin/users/"+tenantAuth.User.ID, adminAuth.AccessToken, map[string]any{
		"disabled": true,
	}, &patchedUser); st != http.StatusOK || !patchedUser.Disabled || patchedUser.PasskeyCount != 1 {
		t.Fatalf("expected PATCH /admin/users/{id} to preserve passkeyCount=1, got st=%d user=%+v", st, patchedUser)
	}

	var disBegin PasskeyLoginBeginResponse
	_ = env.doJSONWithOrigin(http.MethodPost, env.baseURL+"/api/v1/auth/passkeys/login/begin", webOrigin, "", nil, &disBegin)
	cdDisB64, cdDisRaw := buildClientDataJSONB64("webauthn.get", disBegin.PublicKey.Challenge, webOrigin)
	adDis := buildAssertionAuthData("sshmon.com", authDataFlagUP|authDataFlagUV, 4)
	disHash := sha256.Sum256(cdDisRaw)
	disSum := sha256.Sum256(append(append([]byte(nil), adDis...), disHash[:]...))
	disSig, _ := rsa.SignPKCS1v15(rand.Reader, rsaPriv, crypto.SHA256, disSum[:])
	if disSt := env.doJSONWithOrigin(
		http.MethodPost,
		env.baseURL+"/api/v1/auth/passkeys/login/finish",
		webOrigin,
		"",
		map[string]any{
			"challengeId": disBegin.ChallengeID,
			"credential": map[string]any{
				"id":    credIDRSAB64,
				"rawId": credIDRSAB64,
				"type":  "public-key",
				"response": map[string]any{
					"clientDataJSON":    cdDisB64,
					"authenticatorData": base64.RawURLEncoding.EncodeToString(adDis),
					"signature":         base64.RawURLEncoding.EncodeToString(disSig),
				},
			},
		},
		nil,
	); disSt != http.StatusForbidden {
		t.Fatalf("expected 403 when disabled user logs in via passkey, got %d", disSt)
	}

	// Re-enable charlie for TOTP rescue test
	_ = env.doJSON(http.MethodPatch, "/api/v1/admin/users/"+tenantAuth.User.ID, adminAuth.AccessToken, map[string]any{
		"disabled": false,
	}, nil)

	// 3. Enable 2FA TOTP for charlie, verify password-only login fails, then test Admin 2FA Rescue (/admin/users/{id}/reset-totp)
	var totpSetup proto.TOTPSetupResponse
	_ = env.doJSON(http.MethodPost, "/api/v1/auth/totp/setup", tenantAuth.AccessToken, nil, &totpSetup)
	otp, _ := ComputeTOTPCode(totpSetup.Secret, time.Now().UTC())
	var totpEn proto.TOTPEnableResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/totp/enable", tenantAuth.AccessToken, map[string]string{
		"password": "Charlie#Password2026",
		"code":     otp,
	}, &totpEn); st != http.StatusOK || !totpEn.OK {
		t.Fatalf("enable TOTP for charlie failed: %d", st)
	}

	// Non-admin cannot call reset-totp!
	if nonAdminSt := env.doJSON(http.MethodPost, "/api/v1/admin/users/"+tenantAuth.User.ID+"/reset-totp", tenantAuth.AccessToken, nil, nil); nonAdminSt != http.StatusForbidden {
		t.Fatalf("expected 403 when non-admin calls reset-totp, got %d", nonAdminSt)
	}

	// Admin resets charlie's TOTP and gets updated UserInfo with totpEnabled=false AND passkeyCount=1!
	var rescuedUser proto.UserInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/admin/users/"+tenantAuth.User.ID+"/reset-totp", adminAuth.AccessToken, nil, &rescuedUser); st != http.StatusOK {
		t.Fatalf("admin reset-totp failed: %d", st)
	}
	if rescuedUser.TOTPEnabled {
		t.Fatalf("expected TOTPEnabled=false after admin reset-totp, got true")
	}
	if rescuedUser.PasskeyCount != 1 {
		t.Fatalf("expected PasskeyCount=1 preserved in reset-totp UserInfo, got %d", rescuedUser.PasskeyCount)
	}

	// Charlie can now log in with password alone without TOTP!
	var pwLogin proto.AuthResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "charlie",
		Password: "Charlie#Password2026",
	}, &pwLogin); st != http.StatusOK || pwLogin.User.TOTPEnabled || pwLogin.User.PasskeyCount != 1 {
		t.Fatalf("expected password login to succeed after admin 2FA reset, got st=%d resp=%+v", st, pwLogin)
	}

	// Verify security alert events were persisted for charlie (passkey registered + admin reset 2FA)
	var eventsResp struct {
		Events []proto.AlertEventInfo `json:"events"`
	}
	if st := env.doJSON(http.MethodGet, "/api/v1/alerts/events", pwLogin.AccessToken, nil, &eventsResp); st != http.StatusOK || len(eventsResp.Events) < 2 {
		t.Fatalf("expected security alert events for passkey registration and 2FA reset, got st=%d events=%+v", st, eventsResp.Events)
	}

	// 4. Cascade delete: deleting charlie removes his passkey_credentials rows
	if st := env.doJSON(http.MethodDelete, "/api/v1/admin/users/"+tenantAuth.User.ID, adminAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("admin delete charlie failed: %d", st)
	}
	var remaining int64
	_ = srv.db.Model(&PasskeyCredentialModel{}).Where("user_id = ?", tenantAuth.User.ID).Count(&remaining).Error
	if remaining != 0 {
		t.Fatalf("expected 0 passkey credentials after deleting user, got %d", remaining)
	}
}

func TestCBORDecoderBoundsSafety(t *testing.T) {
	maliciousPayloads := [][]byte{
		{},
		{0x5a, 0x7f, 0xff, 0xff, 0xff}, // 2GB claimed byte string
		{0x9a, 0x7f, 0xff, 0xff, 0xff}, // 2B claimed array
		{0xba, 0x7f, 0xff, 0xff, 0xff}, // 2B claimed map
		bytes.Repeat([]byte{0x81}, 32), // excessive array nesting depth > 16
		{0x5f, 0x42, 0x01, 0x02},       // unterminated indefinite byte string
		{0x7c},                         // invalid additional info 28
	}
	for i, raw := range maliciousPayloads {
		if _, err := decodeCBORExact(raw); err == nil {
			t.Fatalf("expected malicious CBOR payload #%d to fail decoding", i)
		}
	}
}
