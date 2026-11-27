package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/uuid"

	"sshmon/mesh/proto"
)

func doRawAuthLogin(t *testing.T, srv *Server, req proto.AuthRequest) (int, []byte) {
	t.Helper()
	rawBody, err := json.Marshal(req)
	if err != nil {
		t.Fatalf("marshal AuthRequest: %v", err)
	}
	httpReq := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", bytes.NewReader(rawBody))
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.RemoteAddr = "198.51.100.12:51000"
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httpReq)
	return rec.Code, rec.Body.Bytes()
}

func TestHandleAuthLogin_CaseInsensitiveFallbackAndAmbiguityGuard(t *testing.T) {
	env := newTestEnv(t)

	// 1. Register lowercase "admin" and single-character "y"
	var adminReg proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "admin",
		Password: "AdminStrongPassword#1",
	}, &adminReg); code != http.StatusOK {
		t.Fatalf("register admin failed: %d", code)
	}

	var shortReg proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "y",
		Password: "ShortUserPass#2026",
	}, &shortReg); code != http.StatusOK {
		t.Fatalf("register y failed: %d", code)
	}

	// 2. Accidental iOS/macOS auto-capitalization ("Admin", "ADMIN", "Y") succeeds when unambiguous
	for _, variant := range []string{"admin", "Admin", "ADMIN", "  Admin  "} {
		code, body := doRawAuthLogin(t, env.srv, proto.AuthRequest{
			Username: variant,
			Password: "AdminStrongPassword#1",
		})
		if code != http.StatusOK {
			t.Fatalf("login with %q expected 200, got %d: %s", variant, code, string(body))
		}
		var got proto.AuthResponse
		if err := json.Unmarshal(body, &got); err != nil {
			t.Fatalf("unmarshal login response for %q: %v", variant, err)
		}
		if got.User.Username != "admin" {
			t.Fatalf("expected canonical username 'admin', got %q", got.User.Username)
		}
	}

	codeY, bodyY := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "Y",
		Password: "ShortUserPass#2026",
	})
	if codeY != http.StatusOK {
		t.Fatalf("login with 'Y' expected 200, got %d: %s", codeY, string(bodyY))
	}

	// 3. Ambiguity guard (Limit(2)): if two distinct-case legacy accounts exist ("TwinUser" and "twinuser"),
	// exact match works for each, while non-exact "TWINUSER" is rejected safely!
	hashUpper, err := HashPassword("UpperTwinPass#1")
	if err != nil {
		t.Fatal(err)
	}
	hashLower, err := HashPassword("LowerTwinPass#2")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	for _, u := range []UserModel{
		{
			ID:           uuid.NewString(),
			Username:     "TwinUser",
			PasswordHash: hashUpper,
			Role:         proto.RoleUser,
			TokenVersion: 1,
			CreatedAt:    now,
			UpdatedAt:    now,
		},
		{
			ID:           uuid.NewString(),
			Username:     "twinuser",
			PasswordHash: hashLower,
			Role:         proto.RoleUser,
			TokenVersion: 1,
			CreatedAt:    now,
			UpdatedAt:    now,
		},
	} {
		if err := env.srv.db.Create(&u).Error; err != nil {
			t.Fatalf("seed twin user %q: %v", u.Username, err)
		}
	}

	// Exact "TwinUser" hits primary WHERE username = ? and succeeds
	if code, _ := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TwinUser",
		Password: "UpperTwinPass#1",
	}); code != http.StatusOK {
		t.Fatalf("expected exact TwinUser login to succeed, got %d", code)
	}
	// Exact "twinuser" hits primary WHERE username = ? and succeeds
	if code, _ := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "twinuser",
		Password: "LowerTwinPass#2",
	}); code != http.StatusOK {
		t.Fatalf("expected exact twinuser login to succeed, got %d", code)
	}
	// Ambiguous "TWINUSER" misses exact match and matches 2 rows in LOWER(username) -> rejected with 401!
	if code, _ := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TWINUSER",
		Password: "UpperTwinPass#1",
	}); code != http.StatusUnauthorized {
		t.Fatalf("expected ambiguous TWINUSER login to fail with 401, got %d", code)
	}
}

func TestHandleAuthLogin_StructuredTOTPRequiredContract(t *testing.T) {
	env := newTestEnv(t)

	var regResp proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "totpuser",
		Password: "TotpPassword#2026",
	}, &regResp); code != http.StatusOK {
		t.Fatalf("register totpuser failed: %d", code)
	}

	var setup proto.TOTPSetupResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/totp/setup", regResp.AccessToken, nil, &setup); code != http.StatusOK {
		t.Fatalf("totp setup failed: %d", code)
	}
	otp, err := ComputeTOTPCode(setup.Secret, time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	var enableResp proto.TOTPEnableResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/totp/enable", regResp.AccessToken, map[string]string{
		"password": "TotpPassword#2026",
		"code":     otp,
	}, &enableResp); code != http.StatusOK || !enableResp.OK {
		t.Fatalf("totp enable failed: %d", code)
	}

	// Wrong password MUST NOT set totpRequired=true (prevents 2FA enumeration on bad password)
	codeWrongPW, bodyWrongPW := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TotpUser",
		Password: "WrongPassword#000",
	})
	if codeWrongPW != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong password, got %d", codeWrongPW)
	}
	var wrongPWEnv struct {
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal(bodyWrongPW, &wrongPWEnv); err != nil {
		t.Fatal(err)
	}
	if wrongPWEnv.TOTPRequired {
		t.Fatal("totpRequired must be false when password verification fails")
	}

	// Correct password (with capitalized username) + empty TOTP -> 401 + totpRequired=true
	codeMissing, bodyMissing := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TotpUser",
		Password: "TotpPassword#2026",
	})
	if codeMissing != http.StatusUnauthorized {
		t.Fatalf("expected 401 for missing TOTP, got %d", codeMissing)
	}
	var missingEnv struct {
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal(bodyMissing, &missingEnv); err != nil {
		t.Fatal(err)
	}
	if !missingEnv.TOTPRequired || missingEnv.Error == "" {
		t.Fatalf("expected totpRequired=true and error message, got %+v", missingEnv)
	}

	// Correct password + wrong TOTP -> 401 + totpRequired=true
	codeInvalid, bodyInvalid := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TotpUser",
		Password: "TotpPassword#2026",
		TOTPCode: "000000",
	})
	if codeInvalid != http.StatusUnauthorized {
		t.Fatalf("expected 401 for invalid TOTP, got %d", codeInvalid)
	}
	var invalidEnv struct {
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal(bodyInvalid, &invalidEnv); err != nil {
		t.Fatal(err)
	}
	if !invalidEnv.TOTPRequired || invalidEnv.Error == "" {
		t.Fatalf("expected totpRequired=true on invalid TOTP, got %+v", invalidEnv)
	}

	// Correct password + valid TOTP + capitalized username -> 200 OK
	freshOTP, _ := ComputeTOTPCode(setup.Secret, time.Now().UTC())
	codeOK, bodyOK := doRawAuthLogin(t, env.srv, proto.AuthRequest{
		Username: "TotpUser",
		Password: "TotpPassword#2026",
		TOTPCode: freshOTP,
	})
	if codeOK != http.StatusOK {
		t.Fatalf("expected 200 with valid TOTP, got %d: %s", codeOK, string(bodyOK))
	}
}
