package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (fn roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return fn(req)
}

func newHandlerOnlyTestDaemon(t *testing.T, upstream http.Handler) *Daemon {
	t.Helper()
	stateDir := t.TempDir()
	id, pub, priv, err := loadOrCreateIdentity(stateDir)
	if err != nil {
		t.Fatalf("loadOrCreateIdentity: %v", err)
	}
	sess, err := loadSession(stateDir)
	if err != nil {
		t.Fatalf("loadSession: %v", err)
	}
	tlsCert, err := BuildNodeTLSCertificate(priv, id.NodeID)
	if err != nil {
		t.Fatalf("BuildNodeTLSCertificate: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	// Cancel context immediately after constructing so background signal loop exits cleanly without dialing
	d := &Daemon{
		cfg: Config{
			StateDir:              stateDir,
			MetricsInterval:       time.Second,
			SignalMetricsInterval: 15 * time.Second,
			SandboxInProcess:      true,
		},
		metricsInterval:     time.Second,
		ctx:                 ctx,
		cancel:              cancel,
		shutdownCh:          make(chan struct{}),
		identity:            id,
		pubKey:              pub,
		privKey:             priv,
		tlsCert:             tlsCert,
		session:             sess,
		selfNAT:             proto.NATUnknown,
		netPrefs:            loadNetPreferences(stateDir),
		peers:               make(map[string]proto.NodeInfo),
		punchPeers:          make(map[string]proto.NodeInfo),
		peerMeta:            make(map[string]*peerRuntimeMeta),
		knownPeerKeys:       make(map[string]string),
		peerLatestKeys:      make(map[string]string),
		peerKeyConflict:     make(map[string]bool),
		myShares:            []proto.ShareCodeInfo{},
		receivedGrants:      []proto.ShareGrantInfo{},
		activeConns:         make(map[string]*peerConnEntry),
		dialLocks:           make(map[string]*sync.Mutex),
		upgradingPeers:      make(map[string]*directUpgradeFlight),
		directUpgradeSubs:   make(map[string][]chan struct{}),
		revokedGrants:       make(map[string]persistedRevocationEntry),
		revokedShares:       make(map[string]persistedRevocationEntry),
		grantStreams:        make(map[uint64]*activeGrantStream),
		signalMetricsWakeCh: make(chan struct{}, 1),
		httpClient: &http.Client{
			Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
				rec := httptest.NewRecorder()
				upstream.ServeHTTP(rec, req)
				return rec.Result(), nil
			}),
		},
		wsDialer: &websocket.Dialer{
			NetDialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return nil, errors.New("ws disabled in unit test")
			},
		},
	}
	t.Cleanup(func() {
		_ = d.Close()
	})
	return d
}

func TestControlLogin_PasswordNewlineStrippingStatusPreservationAndTOTPRequired(t *testing.T) {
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

		switch req.Username {
		case "rate-limited":
			w.WriteHeader(http.StatusTooManyRequests)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "登录尝试过于频繁，请稍后再试"})
		case "disabled-user":
			w.WriteHeader(http.StatusForbidden)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "account is disabled"})
		case "server-explode":
			w.WriteHeader(http.StatusInternalServerError)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "database offline"})
		case "alice":
			if req.Password != "CorrectPass#2026" {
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
			if req.TOTPCode != "654321" {
				w.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"error":        "两步验证码或恢复码无效",
					"totpRequired": true,
				})
				return
			}
			w.WriteHeader(http.StatusOK)
			_ = json.NewEncoder(w).Encode(proto.AuthResponse{
				AccessToken:  "jwt-alice-1",
				RefreshToken: "refresh-alice-1",
				ExpiresAt:    time.Now().Add(time.Hour).Unix(),
				User: proto.UserInfo{
					ID:          "u-alice",
					Username:    "alice",
					Role:        proto.RoleAdmin,
					TOTPEnabled: true,
				},
			})
		default:
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "invalid username or password"})
		}
	})
	mux.HandleFunc("/api/v1/nodes/register", func(w http.ResponseWriter, r *http.Request) {
		var req proto.RegisterNodeRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		_ = json.NewEncoder(w).Encode(proto.NodeInfo{
			ID:          req.NodeID,
			OwnerUserID: "u-alice",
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

	d := newHandlerOnlyTestDaemon(t, mux)
	ctrl := d.ControlHandler()

	postControlLogin := func(payload map[string]any) (int, []byte) {
		raw, _ := json.Marshal(payload)
		req := httptest.NewRequest(http.MethodPost, "http://inprocess/v1/auth/login", bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		ctrl.ServeHTTP(rec, req)
		body, _ := io.ReadAll(rec.Result().Body)
		return rec.Code, body
	}

	// 1. Bad credentials -> preserves 401 without totpRequired
	code, body := postControlLogin(map[string]any{
		"serverUrl": "https://api.sshmon.com",
		"username":  "alice",
		"password":  "WrongPass",
	})
	if code != http.StatusUnauthorized {
		t.Fatalf("expected 401 on wrong password, got %d: %s", code, string(body))
	}
	var badCredEnv map[string]any
	_ = json.Unmarshal(body, &badCredEnv)
	if badCredEnv["totpRequired"] == true {
		t.Fatalf("did not expect totpRequired on wrong password: %s", string(body))
	}

	// 2. Upstream 429 & 403 preserved; upstream 500 & local validation fallback to 400
	if code429, _ := postControlLogin(map[string]any{
		"serverUrl": "https://api.sshmon.com",
		"username":  "rate-limited",
		"password":  "any",
	}); code429 != http.StatusTooManyRequests {
		t.Fatalf("expected 429 preserved, got %d", code429)
	}
	if code403, _ := postControlLogin(map[string]any{
		"serverUrl": "https://api.sshmon.com",
		"username":  "disabled-user",
		"password":  "any",
	}); code403 != http.StatusForbidden {
		t.Fatalf("expected 403 preserved, got %d", code403)
	}
	if codeFallback, _ := postControlLogin(map[string]any{
		"serverUrl": "https://api.sshmon.com",
		"username":  "server-explode",
		"password":  "any",
	}); codeFallback != http.StatusBadRequest {
		t.Fatalf("expected fallback 400 on upstream 500, got %d", codeFallback)
	}
	if codeCleartext, _ := postControlLogin(map[string]any{
		"serverUrl": "http://public.example.com",
		"username":  "alice",
		"password":  "CorrectPass#2026",
	}); codeCleartext != http.StatusBadRequest {
		t.Fatalf("expected 400 on blocked cleartext serverUrl, got %d", codeCleartext)
	}

	// 3. Step 1 login with pasted \r\n password & no TOTP -> strips \r\n so password passes, returns 401 + totpRequired=true!
	codeChallenge, bodyChallenge := postControlLogin(map[string]any{
		"serverUrl": "https://api.sshmon.com",
		"username":  "alice",
		"password":  "CorrectPass#2026\r\n",
	})
	if codeChallenge != http.StatusUnauthorized {
		t.Fatalf("expected 401 TOTP challenge, got %d: %s", codeChallenge, string(bodyChallenge))
	}
	var challengeEnv struct {
		Error        string `json:"error"`
		TOTPRequired bool   `json:"totpRequired"`
	}
	if err := json.Unmarshal(bodyChallenge, &challengeEnv); err != nil {
		t.Fatal(err)
	}
	if !challengeEnv.TOTPRequired || challengeEnv.Error == "" {
		t.Fatalf("expected totpRequired=true and error message, got %+v", challengeEnv)
	}

	// 4. Step 2 login with pasted \r\n password + valid TOTP -> 200 OK DaemonStatus!
	codeOK, bodyOK := postControlLogin(map[string]any{
		"serverUrl":  "https://api.sshmon.com",
		"username":   "alice",
		"password":   "\nCorrectPass#2026\r\n",
		"totpCode":   " 654321 ",
		"deviceName": "MacBook-Pro",
	})
	if codeOK != http.StatusOK {
		t.Fatalf("expected 200 OK with valid TOTP, got %d: %s", codeOK, string(bodyOK))
	}
	var st proto.DaemonStatus
	if err := json.Unmarshal(bodyOK, &st); err != nil {
		t.Fatal(err)
	}
	if !st.LoggedIn || st.User == nil || st.User.Username != "alice" {
		t.Fatalf("unexpected logged-in DaemonStatus: %+v", st)
	}
	if len(seenPasswords) == 0 || seenPasswords[len(seenPasswords)-1] != "CorrectPass#2026" {
		t.Fatalf("expected stripped password 'CorrectPass#2026', got %v", seenPasswords)
	}
}
