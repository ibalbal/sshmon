package mobile

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

type mobileRoundTripFunc func(*http.Request) (*http.Response, error)

func (fn mobileRoundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return fn(req)
}

func TestMobileAuth_PasswordNewlineStrippingAndStructuredTOTPRequired(t *testing.T) {
	var seenPasswords []string

	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/auth/login", func(w http.ResponseWriter, r *http.Request) {
		var req proto.AuthRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "bad json"})
			return
		}
		seenPasswords = append(seenPasswords, req.Password)

		if req.Username != "iosuser" || req.Password != "MobilePass#2026" {
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "invalid username or password"})
			return
		}
		if req.TOTPCode == "" {
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"error":        "该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码",
				"totpRequired": true,
			})
			return
		}
		if req.TOTPCode != "123456" {
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"error":        "两步验证码或恢复码无效",
				"totpRequired": true,
			})
			return
		}
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(proto.AuthResponse{
			AccessToken:  "mob-access-1",
			RefreshToken: "mob-refresh-1",
			ExpiresAt:    time.Now().Add(time.Hour).Unix(),
			User: proto.UserInfo{
				ID:          "u-ios-1",
				Username:    "iosuser",
				Role:        proto.RoleUser,
				TOTPEnabled: true,
			},
		})
	})
	mux.HandleFunc("/api/v1/nodes/register", func(w http.ResponseWriter, r *http.Request) {
		var req proto.RegisterNodeRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		_ = json.NewEncoder(w).Encode(proto.NodeInfo{
			ID:          req.NodeID,
			OwnerUserID: "u-ios-1",
			Name:        req.Name,
		})
	})
	mux.HandleFunc("/api/v1/nodes", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"nodes": []proto.NodeInfo{}})
	})
	mux.HandleFunc("/api/v1/shares", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"created":        []proto.ShareCodeInfo{},
			"grantsGiven":    []proto.ShareGrantInfo{},
			"grantsReceived": []proto.ShareGrantInfo{},
		})
	})

	mockHTTP := &http.Client{
		Transport: mobileRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			mux.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}
	eng, err := mgr.getEngine()
	if err != nil {
		t.Fatal(err)
	}
	eng.httpClient = mockHTTP
	t.Cleanup(func() {
		_ = eng.Close()
	})

	// 1. Password containing ONLY \r\n is rejected locally as empty password
	onlyNewlines := mgr.MeshCall(`{"action":"login","serverUrl":"https://api.sshmon.com","username":"iosuser","password":"\r\n"}`)
	var emptyResp struct {
		OK           bool   `json:"ok"`
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal([]byte(onlyNewlines), &emptyResp); err != nil {
		t.Fatal(err)
	}
	if emptyResp.OK || emptyResp.TOTPRequired || emptyResp.Error == "" {
		t.Fatalf("expected local empty password error without totpRequired, got %+v", emptyResp)
	}

	// 2. Wrong password returns ok=false without totpRequired
	wrongPW := mgr.MeshCall(`{"action":"login","serverUrl":"https://api.sshmon.com","username":"iosuser","password":"BadPassword"}`)
	var wrongResp struct {
		OK           bool   `json:"ok"`
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal([]byte(wrongPW), &wrongResp); err != nil {
		t.Fatal(err)
	}
	if wrongResp.OK || wrongResp.TOTPRequired || wrongResp.Error != "invalid username or password" {
		t.Fatalf("unexpected wrong password response: %+v", wrongResp)
	}

	// 3. Correct password with trailing \r\n (Step 1, no totpCode):
	//    - Engine.LoginWithTOTP returns typed *ServerAPIError{StatusCode: 401, TOTPRequired: true}
	//    - MeshCall("login") emits {"ok": false, "error": ..., "totpRequired": true}
	_, directErr := eng.Login(t.Context(), "https://api.sshmon.com", "iosuser", "MobilePass#2026\r\n", "iPhone-Test")
	var typedErr *ServerAPIError
	if !errors.As(directErr, &typedErr) || typedErr == nil || typedErr.StatusCode != http.StatusUnauthorized || !typedErr.TOTPRequired {
		t.Fatalf("expected *ServerAPIError{StatusCode:401, TOTPRequired:true}, got err=%v typed=%+v", directErr, typedErr)
	}

	step1Raw := mgr.MeshCall(`{"action":"login","serverUrl":"https://api.sshmon.com","username":"iosuser","password":"MobilePass#2026\r\n","deviceName":"iPhone-Test"}`)
	var step1Resp struct {
		OK           bool   `json:"ok"`
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal([]byte(step1Raw), &step1Resp); err != nil {
		t.Fatal(err)
	}
	if step1Resp.OK || !step1Resp.TOTPRequired || step1Resp.Error == "" {
		t.Fatalf("expected MeshCall login Step 1 to emit totpRequired=true, got %s", step1Raw)
	}

	// 4. Invalid TOTP code (Step 2) still emits totpRequired=true
	badTOTPRaw := mgr.MeshCall(`{"action":"login","serverUrl":"https://api.sshmon.com","username":"iosuser","password":"MobilePass#2026\n","totpCode":"000000","deviceName":"iPhone-Test"}`)
	var badTOTPResp struct {
		OK           bool   `json:"ok"`
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal([]byte(badTOTPRaw), &badTOTPResp); err != nil {
		t.Fatal(err)
	}
	if badTOTPResp.OK || !badTOTPResp.TOTPRequired || badTOTPResp.Error == "" {
		t.Fatalf("expected invalid TOTP to emit totpRequired=true, got %s", badTOTPRaw)
	}

	// 5. meshControl envelope forwarding for macOS InProcessMeshIPCClient:
	//    Ensure embedded daemon uses mockHTTP and verify statusCode=401 + outer & inner totpRequired=true!
	d, derr := eng.EnsureDaemon()
	if derr != nil {
		t.Fatalf("EnsureDaemon failed: %v", derr)
	}
	d.SetHTTPClientForTest(mockHTTP)

	mcWrong := mgr.MeshCall(`{"action":"meshControl","method":"POST","path":"/v1/auth/login","body":{"serverUrl":"https://api.sshmon.com","username":"iosuser","password":"WrongPassword","deviceName":"Mac-InProcess"}}`)
	var mcWrongEnv map[string]any
	if err := json.Unmarshal([]byte(mcWrong), &mcWrongEnv); err != nil {
		t.Fatalf("unmarshal meshControl wrong password response: %v", err)
	}
	if mcWrongEnv["ok"] != false || int(mcWrongEnv["statusCode"].(float64)) != http.StatusUnauthorized {
		t.Fatalf("expected meshControl 401 on wrong password, got %s", mcWrong)
	}
	if _, hasTOTP := mcWrongEnv["totpRequired"]; hasTOTP {
		t.Fatalf("did not expect outer totpRequired on wrong password: %s", mcWrong)
	}

	mcStep1 := mgr.MeshCall(`{"action":"meshControl","method":"POST","path":"/v1/auth/login","body":{"serverUrl":"https://api.sshmon.com","username":"iosuser","password":"MobilePass#2026\r\n","deviceName":"Mac-InProcess"}}`)
	var mcEnv struct {
		OK           bool   `json:"ok"`
		StatusCode   int    `json:"statusCode"`
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
		Body         struct {
			Error        string `json:"error"`
			TOTPRequired bool   `json:"totpRequired"`
		} `json:"body"`
	}
	if err := json.Unmarshal([]byte(mcStep1), &mcEnv); err != nil {
		t.Fatalf("unmarshal meshControl response: %v (%s)", err, mcStep1)
	}
	if mcEnv.OK || mcEnv.StatusCode != http.StatusUnauthorized || !mcEnv.TOTPRequired || !mcEnv.Body.TOTPRequired {
		t.Fatalf("expected meshControl 401 with outer+inner totpRequired=true, got %s", mcStep1)
	}

	// Note: LoginWithTOTP restarts daemon on success; verify direct Engine.authenticate + bundle via mockHTTP
	step2Raw := mgr.MeshCall(`{"action":"login","serverUrl":"https://api.sshmon.com","username":"iosuser","password":"\rMobilePass#2026\n","totpCode":"123456","deviceName":"iPhone-Test"}`)
	var step2Resp struct {
		OK     bool              `json:"ok"`
		Error  string            `json:"error"`
		Bundle AuthSessionBundle `json:"bundle"`
	}
	if err := json.Unmarshal([]byte(step2Raw), &step2Resp); err != nil {
		t.Fatalf("unmarshal login success: %v (%s)", err, step2Raw)
	}
	if !step2Resp.OK || step2Resp.Bundle.User.Username != "iosuser" {
		t.Fatalf("expected login success with valid TOTP, got %s", step2Raw)
	}

	if len(seenPasswords) < 2 || seenPasswords[len(seenPasswords)-1] != "MobilePass#2026" {
		t.Fatalf("expected newline-stripped password 'MobilePass#2026', got %v", seenPasswords)
	}
}
