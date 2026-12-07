package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestSecurityHardening_PasswordPolicyBruteForceTOTPAndSessionRevocation(t *testing.T) {
	env := newTestEnv(t)

	// 1. Verify SQLite file permissions are tightened to 0600
	if st, err := os.Stat(env.dbPath); err != nil {
		t.Fatalf("stat sqlite db: %v", err)
	} else if st.Mode().Perm() != 0600 {
		t.Fatalf("expected sqlite db perm 0600, got %04o", st.Mode().Perm())
	}

	// 2. Weak password (< 8 chars) rejected on register
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "secuser",
		Password: "short",
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for short password, got %d", code)
	}

	var authResp proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "secuser",
		Password: "StrongPass#2026",
	}, &authResp); code != http.StatusOK {
		t.Fatalf("register secuser failed: %d", code)
	}

	// 3. TOTP 2FA setup, enable, login challenge, recovery code single-use, and disable
	var setup proto.TOTPSetupResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/totp/setup", authResp.AccessToken, nil, &setup); code != http.StatusOK {
		t.Fatalf("totp setup failed: %d", code)
	}
	if setup.Secret == "" || !strings.HasPrefix(setup.OTPAuthURL, "otpauth://totp/") {
		t.Fatalf("unexpected totp setup response: %+v", setup)
	}

	validOTP, err := ComputeTOTPCode(setup.Secret, time.Now().UTC())
	if err != nil {
		t.Fatalf("ComputeTOTPCode: %v", err)
	}

	var enableResp proto.TOTPEnableResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/totp/enable", authResp.AccessToken, map[string]string{
		"password": "StrongPass#2026",
		"code":     validOTP,
	}, &enableResp); code != http.StatusOK || !enableResp.OK || len(enableResp.RecoveryCodes) != 8 {
		t.Fatalf("totp enable failed: code=%d resp=%+v", code, enableResp)
	}

	// Login with password ONLY must now be rejected with 401 totpRequired=true!
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "secuser",
		Password: "StrongPass#2026",
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when TOTP code omitted on 2FA account, got %d", code)
	}

	// Login with password + valid TOTP succeeds
	var totpLogin proto.AuthResponse
	freshOTP, _ := ComputeTOTPCode(setup.Secret, time.Now().UTC())
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "secuser",
		Password: "StrongPass#2026",
		TOTPCode: freshOTP,
	}, &totpLogin); code != http.StatusOK {
		t.Fatalf("expected 200 with valid TOTP, got %d", code)
	}
	if !totpLogin.User.TOTPEnabled {
		t.Fatalf("expected User.TOTPEnabled=true")
	}

	// Login with single-use Recovery Code succeeds once, then fails on replay!
	recoveryCode := enableResp.RecoveryCodes[0]
	var recLogin proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "secuser",
		Password: "StrongPass#2026",
		TOTPCode: recoveryCode,
	}, &recLogin); code != http.StatusOK {
		t.Fatalf("expected 200 with unused recovery code, got %d", code)
	}
	if replay := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "secuser",
		Password: "StrongPass#2026",
		TOTPCode: recoveryCode,
	}, nil); replay != http.StatusUnauthorized {
		t.Fatalf("expected 401 replaying consumed recovery code, got %d", replay)
	}

	// 4. Logout revokes refresh token server-side
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/logout", "", map[string]string{
		"refreshToken": recLogin.RefreshToken,
	}, nil); code != http.StatusOK {
		t.Fatalf("logout failed: %d", code)
	}
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/refresh", "", map[string]string{
		"refreshToken": recLogin.RefreshToken,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("expected 401 refreshing logged-out token, got %d", code)
	}

	// 5. Password change immediately invalidates ALL previously issued JWTs and RefreshTokens!
	oldAccessToken := totpLogin.AccessToken
	oldRefreshToken := totpLogin.RefreshToken

	var pwChangeResp struct {
		OK          bool   `json:"ok"`
		AccessToken string `json:"accessToken"`
	}
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/password", oldAccessToken, map[string]string{
		"currentPassword": "StrongPass#2026",
		"newPassword":     "RotatedPass#2027",
	}, &pwChangeResp); code != http.StatusOK || !pwChangeResp.OK || pwChangeResp.AccessToken == "" {
		t.Fatalf("password change failed: code=%d resp=%+v", code, pwChangeResp)
	}

	// Old JWT must be rejected immediately due to TokenVersion bump!
	if code := env.doJSON(http.MethodGet, "/api/v1/auth/me", oldAccessToken, nil, nil); code != http.StatusUnauthorized {
		t.Fatalf("SECURITY FAILURE: old JWT still accepted after password change (%d)", code)
	}
	// Old RefreshToken must also be revoked!
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/refresh", "", map[string]string{
		"refreshToken": oldRefreshToken,
	}, nil); code != http.StatusUnauthorized {
		t.Fatalf("SECURITY FAILURE: old RefreshToken still accepted after password change (%d)", code)
	}
	// Newly issued token from password change works seamlessly!
	if code := env.doJSON(http.MethodGet, "/api/v1/auth/me", pwChangeResp.AccessToken, nil, nil); code != http.StatusOK {
		t.Fatalf("expected fresh token returned by password change to succeed, got %d", code)
	}

	// 6. Brute-force login rate limiter triggers 429 Too Many Requests and emits Security Alert!
	// Note: 1 failed attempt was already recorded above when replaying the consumed recovery code.
	for i := 0; i < maxLoginFailuresUserIP-1; i++ {
		st := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
			Username: "secuser",
			Password: fmt.Sprintf("WrongGuess#%d", i),
		}, nil)
		if st != http.StatusUnauthorized {
			t.Fatalf("attempt %d expected 401, got %d", i, st)
		}
	}
	if locked := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "secuser",
		Password: "RotatedPass#2027",
	}, nil); locked != http.StatusTooManyRequests {
		t.Fatalf("expected 429 Too Many Requests after brute-force threshold, got %d", locked)
	}

	// 7. Share code redemption brute-force rate limiter triggers 429 Too Many Requests!
	for i := 0; i < maxRedeemFailuresKey; i++ {
		st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", pwChangeResp.AccessToken, proto.RedeemShareRequest{
			Code: fmt.Sprintf("%sBAD%d-XXXX", proto.ShareCodePrefix, i),
		}, nil)
		if st != http.StatusNotFound {
			t.Fatalf("redeem attempt %d expected 404, got %d", i, st)
		}
	}
	if redeemLocked := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", pwChangeResp.AccessToken, proto.RedeemShareRequest{
		Code: proto.ShareCodePrefix + "MORE-GUESS",
	}, nil); redeemLocked != http.StatusTooManyRequests {
		t.Fatalf("expected 429 Too Many Requests on share code brute-force, got %d", redeemLocked)
	}

	var eventsResp struct {
		Events []proto.AlertEventInfo `json:"events"`
	}
	if code := env.doJSON(http.MethodGet, "/api/v1/alerts/events", pwChangeResp.AccessToken, nil, &eventsResp); code != http.StatusOK {
		t.Fatalf("list alert events failed: %d", code)
	}
	foundBruteAlert := false
	for _, ev := range eventsResp.Events {
		if ev.Metric == AlertMetricSecurity && strings.Contains(ev.Message, "密码验证失败") {
			foundBruteAlert = true
			break
		}
	}
	if !foundBruteAlert {
		t.Fatalf("expected brute-force security alert event in %+v", eventsResp.Events)
	}
}

func TestSecurityHardening_SignedNodePolicyAntiEscalationAndQuarantine(t *testing.T) {
	env := newTestEnv(t)

	var ownerAuth proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "alice",
		Password: "AliceSecure#2026",
	}, &ownerAuth); code != http.StatusOK {
		t.Fatalf("register alice: %d", code)
	}

	// Enable RequireNodeApproval on Alice's account
	var updatedUser proto.UserInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/auth/security", ownerAuth.AccessToken, map[string]bool{
		"requireNodeApproval": true,
	}, &updatedUser); code != http.StatusOK || !updatedUser.RequireNodeApproval {
		t.Fatalf("enable requireNodeApproval failed: %d %+v", code, updatedUser)
	}

	// 1. Register primary Mac with Ed25519 Proof-of-Possession signature
	pub1, priv1, _ := ed25519.GenerateKey(rand.Reader)
	pub1B64 := base64.StdEncoding.EncodeToString(pub1)
	nowUnix := time.Now().Unix()
	initPol, err := proto.SignNodeSelfPolicy("node-mac-primary", proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, nowUnix, priv1)
	if err != nil {
		t.Fatal(err)
	}
	regReq1, err := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "node-mac-primary",
		Name:      "Primary-MacBook",
		OSType:    "darwin",
		PublicKey: pub1B64,
		Policy:    initPol,
	}, nowUnix, priv1)
	if err != nil {
		t.Fatal(err)
	}

	var node1 proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, regReq1, &node1); code != http.StatusOK {
		t.Fatalf("register primary node failed: %d", code)
	}
	if !node1.KeyVerified || node1.PendingApproval || !strings.HasPrefix(node1.KeyFingerprint, "SHA256:") {
		t.Fatalf("unexpected primary node security metadata: %+v", node1)
	}

	// 2. Attempting to overwrite node1's Ed25519 PublicKey MUST fail with 403!
	roguePub, roguePriv, _ := ed25519.GenerateKey(rand.Reader)
	rogueSwapReq, _ := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "node-mac-primary",
		Name:      "Hijacked-Mac",
		PublicKey: base64.StdEncoding.EncodeToString(roguePub),
	}, nowUnix, roguePriv)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, rogueSwapReq, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 when attempting to overwrite node publicKey, got %d", code)
	}

	// 3. Attempting to remotely escalate AllowHostPTY=true without node1's private key signature MUST fail with 403!
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+node1.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on unsigned remote AllowHostPTY escalation, got %d", code)
	}

	// 4. Enabling AllowHostPTY WITH valid node1 Ed25519 signature succeeds, AND remote emergency revoke (true -> false) WITHOUT signature succeeds!
	signedEnablePTY, _ := proto.SignNodeSelfPolicy(node1.ID, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), priv1)
	var afterEnable proto.NodeInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+node1.ID+"/policy", ownerAuth.AccessToken, signedEnablePTY, &afterEnable); code != http.StatusOK || !afterEnable.AllowHostPTY {
		t.Fatalf("expected signed local AllowHostPTY enable to succeed, got %d", code)
	}

	var afterEmergencyDisable proto.NodeInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+node1.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, &afterEmergencyDisable); code != http.StatusOK || afterEmergencyDisable.AllowHostPTY {
		t.Fatalf("expected unsigned remote emergency AllowHostPTY disable to succeed, got %d", code)
	}

	// 5. Second brand-new device registered with stolen credentials enters PendingApproval quarantine!
	pub2, priv2, _ := ed25519.GenerateKey(rand.Reader)
	regReq2, _ := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "node-stranger-laptop",
		Name:      "Stranger-Laptop",
		OSType:    "linux",
		PublicKey: base64.StdEncoding.EncodeToString(pub2),
	}, time.Now().Unix(), priv2)
	var node2 proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, regReq2, &node2); code != http.StatusOK {
		t.Fatalf("register second node failed: %d", code)
	}
	if !node2.PendingApproval {
		t.Fatalf("SECURITY FAILURE: expected new device to be quarantined (PendingApproval=true)")
	}

	// Quarantined node MUST be blocked from /relay and excluded from primary node's /ws/signal peers_snapshot!
	if _, relayResp, rerr := env.wsDialer.Dial(fmt.Sprintf("%s/relay?nodeId=%s", env.wsBase, node2.ID), http.Header{
		"Authorization": []string{"Bearer " + ownerAuth.AccessToken},
	}); rerr == nil || relayResp == nil || relayResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected quarantined node /relay dial to fail with 403, err=%v resp=%+v", rerr, relayResp)
	}

	ws1, _, werr := env.wsDialer.Dial(fmt.Sprintf("%s/ws/signal?nodeId=%s", env.wsBase, node1.ID), http.Header{
		"Authorization": []string{"Bearer " + ownerAuth.AccessToken},
	})
	if werr != nil {
		t.Fatalf("dial primary node signal: %v", werr)
	}
	defer ws1.Close()
	var snap proto.SignalEnvelope
	_ = ws1.SetReadDeadline(time.Now().Add(3 * time.Second))
	if err := ws1.ReadJSON(&snap); err != nil {
		t.Fatal(err)
	}
	for _, p := range snap.Peers {
		if p.ID == node2.ID {
			t.Fatalf("SECURITY FAILURE: quarantined node %s leaked into approved sibling peers_snapshot", node2.ID)
		}
	}

	// Owner explicitly approves node2 -> now authorized!
	var approvedNode proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/"+node2.ID+"/approve", ownerAuth.AccessToken, map[string]bool{
		"approved": true,
	}, &approvedNode); code != http.StatusOK || approvedNode.PendingApproval {
		t.Fatalf("approve node2 failed: %d %+v", code, approvedNode)
	}

	// 6. CORS & Untrusted Browser Origin Protection + Security Headers
	evilReq, _ := http.NewRequest(http.MethodOptions, env.baseURL+"/api/v1/nodes", nil)
	evilReq.Header.Set("Origin", "https://evil-attacker.example")
	evilResp, err := env.httpCli.Do(evilReq)
	if err != nil {
		t.Fatal(err)
	}
	_ = evilResp.Body.Close()
	if evilResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 preflight for untrusted Origin, got %d", evilResp.StatusCode)
	}
	if evilResp.Header.Get("X-Frame-Options") != "DENY" || evilResp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing security headers: %+v", evilResp.Header)
	}
}

func TestExtractClientIP_TrustedProxiesAndXFF(t *testing.T) {
	defaultTrusted := parseTrustedProxies([]string{"127.0.0.1/32", "::1/128"})
	multiHopTrusted := parseTrustedProxies([]string{"127.0.0.1/32", "10.0.0.0/8", "::1/128"})

	t.Run("default empty trusted proxies ignores XFF even from loopback", func(t *testing.T) {
		req, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		req.RemoteAddr = "127.0.0.1:41234"
		req.Header.Set("X-Forwarded-For", "203.0.113.10")
		req.Header.Set("X-Real-IP", "203.0.113.11")
		if got := extractClientIP(req, nil); got != "127.0.0.1" {
			t.Fatalf("expected 127.0.0.1 when trustedProxies empty, got %q", got)
		}
	})

	t.Run("trusted proxy with single XFF", func(t *testing.T) {
		req, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		req.RemoteAddr = "127.0.0.1:41234"
		req.Header.Set("X-Forwarded-For", "203.0.113.10")
		if got := extractClientIP(req, defaultTrusted); got != "203.0.113.10" {
			t.Fatalf("expected 203.0.113.10, got %q", got)
		}
	})

	t.Run("untrusted source spoofing XFF and X-Real-IP is ignored", func(t *testing.T) {
		req, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		req.RemoteAddr = "198.51.100.77:55555"
		req.Header.Set("X-Forwarded-For", "1.2.3.4")
		req.Header.Set("X-Real-IP", "5.6.7.8")
		if got := extractClientIP(req, defaultTrusted); got != "198.51.100.77" {
			t.Fatalf("expected direct RemoteAddr 198.51.100.77, got %q", got)
		}
	})

	t.Run("multi-hop XFF picks rightmost non-trusted address and defeats spoofing", func(t *testing.T) {
		req, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		req.RemoteAddr = "127.0.0.1:41234"
		req.Header.Set("X-Forwarded-For", "8.8.8.8, 203.0.113.42, 10.20.30.40")
		if got := extractClientIP(req, multiHopTrusted); got != "203.0.113.42" {
			t.Fatalf("expected rightmost non-trusted 203.0.113.42, got %q", got)
		}
	})

	t.Run("trusted proxy falls back to X-Real-IP when XFF absent or all trusted", func(t *testing.T) {
		reqNoXFF, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		reqNoXFF.RemoteAddr = "127.0.0.1:41234"
		reqNoXFF.Header.Set("X-Real-IP", "203.0.113.99")
		if got := extractClientIP(reqNoXFF, defaultTrusted); got != "203.0.113.99" {
			t.Fatalf("expected X-Real-IP 203.0.113.99, got %q", got)
		}

		reqAllTrusted, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		reqAllTrusted.RemoteAddr = "127.0.0.1:41234"
		reqAllTrusted.Header.Set("X-Forwarded-For", "10.0.0.2, 127.0.0.1")
		reqAllTrusted.Header.Set("X-Real-IP", "203.0.113.100")
		if got := extractClientIP(reqAllTrusted, multiHopTrusted); got != "203.0.113.100" {
			t.Fatalf("expected X-Real-IP 203.0.113.100 when XFF only has trusted proxies, got %q", got)
		}
	})

	t.Run("IPv6 trusted proxy and IPv6 client IP", func(t *testing.T) {
		req, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		req.RemoteAddr = "[::1]:54321"
		req.Header.Set("X-Forwarded-For", "2001:db8::42")
		if got := extractClientIP(req, defaultTrusted); got != "2001:db8::42" {
			t.Fatalf("expected IPv6 client 2001:db8::42, got %q", got)
		}

		reqMapped, _ := http.NewRequest(http.MethodPost, "/api/v1/auth/login", nil)
		reqMapped.RemoteAddr = "[::ffff:127.0.0.1]:54321"
		reqMapped.Header.Set("X-Forwarded-For", "2001:db8::99, ::1")
		if got := extractClientIP(reqMapped, defaultTrusted); got != "2001:db8::99" {
			t.Fatalf("expected IPv6 client 2001:db8::99 via IPv4-mapped loopback, got %q", got)
		}
	})

	t.Run("DefaultConfig reads SSHMON_TRUSTED_PROXIES env", func(t *testing.T) {
		t.Setenv("SSHMON_TRUSTED_PROXIES", "127.0.0.1/32, ::1/128")
		cfg := DefaultConfig()
		if len(cfg.TrustedProxies) != 2 || cfg.TrustedProxies[0] != "127.0.0.1/32" || cfg.TrustedProxies[1] != "::1/128" {
			t.Fatalf("unexpected TrustedProxies parsed from env: %+v", cfg.TrustedProxies)
		}
	})

	t.Run("AuthRateLimiter isolates clients behind trusted reverse proxy", func(t *testing.T) {
		env := newTestEnv(t)
		env.srv.trustedProxies = defaultTrusted

		if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
			Username: "proxyuser",
			Password: "ProxyUser#2026",
		}, nil); code != http.StatusOK {
			t.Fatalf("register proxyuser failed: %d", code)
		}

		doProxiedLogin := func(remoteAddr, xff, password string) int {
			body := fmt.Sprintf(`{"username":"proxyuser","password":%q}`, password)
			req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", strings.NewReader(body))
			req.RemoteAddr = remoteAddr
			req.Header.Set("Content-Type", "application/json")
			if xff != "" {
				req.Header.Set("X-Forwarded-For", xff)
			}
			rec := httptest.NewRecorder()
			env.srv.Handler().ServeHTTP(rec, req)
			return rec.Code
		}

		// Exhaust per-user+IP limit from attacker IP 203.0.113.50 via loopback reverse proxy
		for i := 0; i < maxLoginFailuresUserIP; i++ {
			if code := doProxiedLogin("127.0.0.1:41234", "203.0.113.50", fmt.Sprintf("Wrong#%d", i)); code != http.StatusUnauthorized {
				t.Fatalf("attacker attempt %d expected 401, got %d", i, code)
			}
		}

		// Attacker IP is now rate-limited with 429
		if code := doProxiedLogin("127.0.0.1:41234", "203.0.113.50", "ProxyUser#2026"); code != http.StatusTooManyRequests {
			t.Fatalf("expected attacker IP to be locked with 429, got %d", code)
		}

		// Legitimate client from a different XFF IP behind the same reverse proxy can still log in!
		if code := doProxiedLogin("127.0.0.1:41234", "198.51.100.25", "ProxyUser#2026"); code != http.StatusOK {
			t.Fatalf("expected distinct client IP behind proxy to login with 200, got %d", code)
		}

		// Untrusted direct client spoofing XFF cannot bypass its own IP rate-limit
		for i := 0; i < maxLoginFailuresUserIP; i++ {
			if code := doProxiedLogin("198.51.100.88:51000", fmt.Sprintf("192.0.2.%d", i+1), fmt.Sprintf("SpoofWrong#%d", i)); code != http.StatusUnauthorized {
				t.Fatalf("spoofed attempt %d expected 401, got %d", i, code)
			}
		}
		if code := doProxiedLogin("198.51.100.88:51000", "192.0.2.99", "ProxyUser#2026"); code != http.StatusTooManyRequests {
			t.Fatalf("expected untrusted direct client spoofing XFF to be locked with 429, got %d", code)
		}
	})
}

func TestIsAllowedBrowserOrigin_SplitDomainAllowedOrigins(t *testing.T) {
	allowed := []string{"https://sshmon.com", "https://www.sshmon.com"}

	makeReq := func(host, origin string) *http.Request {
		req := httptest.NewRequest(http.MethodOptions, "https://"+host+"/api/v1/auth/login", nil)
		req.Host = host
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		return req
	}

	if !IsAllowedBrowserOrigin(makeReq("api.sshmon.com", "https://sshmon.com"), "https://api.sshmon.com", allowed...) {
		t.Fatal("expected https://sshmon.com to be allowed via AllowedOrigins")
	}
	if !IsAllowedBrowserOrigin(makeReq("api.sshmon.com", "https://www.sshmon.com"), "https://api.sshmon.com", allowed...) {
		t.Fatal("expected https://www.sshmon.com to be allowed via AllowedOrigins")
	}
	if IsAllowedBrowserOrigin(makeReq("api.sshmon.com", "http://sshmon.com"), "https://api.sshmon.com", allowed...) {
		t.Fatal("expected scheme mismatch http://sshmon.com to be rejected")
	}
	if IsAllowedBrowserOrigin(makeReq("api.sshmon.com", "https://evil-sshmon.com"), "https://api.sshmon.com", allowed...) {
		t.Fatal("expected untrusted lookalike origin to be rejected")
	}
	if IsAllowedBrowserOrigin(makeReq("api.sshmon.com", "https://anything.example"), "https://api.sshmon.com", "*") {
		t.Fatal("expected wildcard * in AllowedOrigins to be ignored")
	}

	t.Setenv("SSHMON_ALLOWED_ORIGINS", "https://sshmon.com, https://www.sshmon.com")
	parsedCfg := DefaultConfig()
	if len(parsedCfg.AllowedOrigins) != 2 || parsedCfg.AllowedOrigins[0] != "https://sshmon.com" || parsedCfg.AllowedOrigins[1] != "https://www.sshmon.com" {
		t.Fatalf("unexpected AllowedOrigins parsed from env: %+v", parsedCfg.AllowedOrigins)
	}

	// End-to-end middleware preflight verification
	env := newTestEnv(t)
	env.srv.cfg.PublicServerURL = "https://api.sshmon.com"
	env.srv.cfg.AllowedOrigins = []string{"https://sshmon.com", "https://www.sshmon.com"}

	req := httptest.NewRequest(http.MethodOptions, "/api/v1/auth/login", nil)
	req.Host = "api.sshmon.com"
	req.Header.Set("Origin", "https://sshmon.com")
	rec := httptest.NewRecorder()
	env.srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("expected 204 preflight for allowed split-domain origin, got %d", rec.Code)
	}
	if got := rec.Header().Get("Access-Control-Allow-Origin"); got != "https://sshmon.com" {
		t.Fatalf("expected Access-Control-Allow-Origin https://sshmon.com, got %q", got)
	}

	evilReq := httptest.NewRequest(http.MethodOptions, "/api/v1/auth/login", nil)
	evilReq.Host = "api.sshmon.com"
	evilReq.Header.Set("Origin", "https://sshmon.com.evil.example")
	evilRec := httptest.NewRecorder()
	env.srv.Handler().ServeHTTP(evilRec, evilReq)
	if evilRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 preflight for evil origin, got %d", evilRec.Code)
	}
}

func TestGrantTicketFiniteShortTTLAndSnapshotRevocations(t *testing.T) {
	env := newTestEnv(t)

	var ownerAuth, granteeAuth proto.AuthResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "ttl_owner", Password: "OwnerPass#123!"}, &ownerAuth); st != http.StatusOK {
		t.Fatalf("register ttl_owner: %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "ttl_grantee", Password: "GranteePass#123!"}, &granteeAuth); st != http.StatusOK {
		t.Fatalf("register ttl_grantee: %d", st)
	}

	var ownerNode proto.NodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, proto.RegisterNodeRequest{
		Name:      "Owner-Mac",
		OSType:    "darwin",
		PublicKey: genNodePubKeyB64(t),
	}, &ownerNode); st != http.StatusOK {
		t.Fatalf("register owner node: %d", st)
	}
	var granteeNode proto.NodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/nodes/register", granteeAuth.AccessToken, proto.RegisterNodeRequest{
		Name:      "Grantee-Mac",
		OSType:    "darwin",
		PublicKey: genNodePubKeyB64(t),
	}, &granteeNode); st != http.StatusOK {
		t.Fatalf("register grantee node: %d", st)
	}

	serverPubBytes, err := base64.StdEncoding.DecodeString(granteeAuth.ServerPublicKey)
	if err != nil {
		t.Fatalf("decode serverPublicKey: %v", err)
	}
	serverPub := ed25519.PublicKey(serverPubBytes)

	// 1. Share with ExpiresInSeconds=0 (grant.ExpiresAt == nil) MUST still issue a finite 12h ticket (never 0, <= 24h).
	var unlimitedShare proto.ShareCodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		AllowHostMetrics: true,
		ExpiresInSeconds: 0,
	}, &unlimitedShare); st != http.StatusOK {
		t.Fatalf("create unlimited share: %d", st)
	}
	if unlimitedShare.ExpiresAt != nil {
		t.Fatalf("expected underlying share ExpiresAt=nil, got %v", unlimitedShare.ExpiresAt)
	}
	var grant proto.ShareGrantInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: unlimitedShare.Code,
	}, &grant); st != http.StatusOK {
		t.Fatalf("redeem unlimited share: %d", st)
	}
	if grant.ExpiresAt != nil {
		t.Fatalf("expected underlying grant ExpiresAt=nil, got %v", grant.ExpiresAt)
	}
	now := time.Now().UTC()
	verified, err := proto.VerifyGrantTicket(grant.GrantTicket, serverPub, now)
	if err != nil {
		t.Fatalf("VerifyGrantTicket: %v", err)
	}
	if verified.ExpiresAt <= 0 {
		t.Fatalf("SECURITY FAILURE: fresh GrantTicket issued with non-positive ExpiresAt=%d", verified.ExpiresAt)
	}
	ttl := time.Duration(verified.ExpiresAt-verified.IssuedAt) * time.Second
	if ttl != proto.DefaultGrantTicketTTL || ttl > proto.MaxGrantTicketTTL {
		t.Fatalf("expected default finite TTL %v (<= %v), got %v", proto.DefaultGrantTicketTTL, proto.MaxGrantTicketTTL, ttl)
	}
	// Expired check on offline verification after TTL elapses.
	if _, err := proto.VerifyGrantTicket(grant.GrantTicket, serverPub, time.Unix(verified.ExpiresAt, 0)); err == nil {
		t.Fatal("SECURITY FAILURE: expired GrantTicket passed offline VerifyGrantTicket")
	}

	// 2. Direct signing TTL policy: config > 24h is hard-capped at 24h; shorter grant.ExpiresAt wins; longer is capped; past fails.
	baseNow := time.Unix(1750000000, 0).UTC()
	sampleGrant := &ShareGrantModel{
		ID:            "g-cap-test",
		ShareCodeID:   "s-cap-test",
		NodeID:        ownerNode.ID,
		OwnerUserID:   ownerAuth.User.ID,
		GranteeUserID: granteeAuth.User.ID,
		ExpiresAt:     nil,
	}
	prevTTL := env.srv.cfg.GrantTicketTTL
	t.Cleanup(func() { env.srv.cfg.GrantTicketTTL = prevTTL })
	env.srv.cfg.GrantTicketTTL = 72 * time.Hour

	cappedTok, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow)
	if err != nil {
		t.Fatalf("signGrantTicketForGrant capped: %v", err)
	}
	cappedPayload, err := proto.VerifyGrantTicket(cappedTok, serverPub, baseNow)
	if err != nil {
		t.Fatalf("verify capped ticket: %v", err)
	}
	if got := time.Duration(cappedPayload.ExpiresAt-cappedPayload.IssuedAt) * time.Second; got != proto.MaxGrantTicketTTL {
		t.Fatalf("expected TTL hard-capped at %v, got %v", proto.MaxGrantTicketTTL, got)
	}

	env.srv.cfg.GrantTicketTTL = proto.DefaultGrantTicketTTL
	shortExp := baseNow.Add(30 * time.Minute)
	sampleGrant.ExpiresAt = &shortExp
	shortTok, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow)
	if err != nil {
		t.Fatalf("signGrantTicketForGrant short: %v", err)
	}
	shortPayload, err := proto.VerifyGrantTicket(shortTok, serverPub, baseNow)
	if err != nil {
		t.Fatalf("verify short ticket: %v", err)
	}
	if shortPayload.ExpiresAt != shortExp.Unix() {
		t.Fatalf("expected shorter grant.ExpiresAt %d, got %d", shortExp.Unix(), shortPayload.ExpiresAt)
	}

	longExp := baseNow.Add(7 * 24 * time.Hour)
	sampleGrant.ExpiresAt = &longExp
	longTok, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow)
	if err != nil {
		t.Fatalf("signGrantTicketForGrant long: %v", err)
	}
	longPayload, err := proto.VerifyGrantTicket(longTok, serverPub, baseNow)
	if err != nil {
		t.Fatalf("verify long ticket: %v", err)
	}
	if got := time.Duration(longPayload.ExpiresAt-longPayload.IssuedAt) * time.Second; got != proto.DefaultGrantTicketTTL {
		t.Fatalf("expected 7d grant ticket capped at %v, got %v", proto.DefaultGrantTicketTTL, got)
	}

	pastExp := baseNow.Add(-time.Second)
	sampleGrant.ExpiresAt = &pastExp
	if _, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow); err == nil {
		t.Fatal("expected error signing GrantTicket for already-expired grant")
	}

	// Negative GrantTicketTTL defaults safely to 12h; sub-second positive TTL clamps to 1s (no spurious expiry).
	sampleGrant.ExpiresAt = nil
	env.srv.cfg.GrantTicketTTL = -10 * time.Minute
	negTok, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow)
	if err != nil {
		t.Fatalf("signGrantTicketForGrant negative TTL: %v", err)
	}
	negPayload, err := proto.VerifyGrantTicket(negTok, serverPub, baseNow)
	if err != nil {
		t.Fatalf("verify negative-TTL ticket: %v", err)
	}
	if got := time.Duration(negPayload.ExpiresAt-negPayload.IssuedAt) * time.Second; got != proto.DefaultGrantTicketTTL {
		t.Fatalf("expected negative TTL to fall back to %v, got %v", proto.DefaultGrantTicketTTL, got)
	}
	env.srv.cfg.GrantTicketTTL = 250 * time.Millisecond
	subSecTok, err := env.srv.signGrantTicketForGrant(sampleGrant, []string{granteeNode.PublicKey}, baseNow)
	if err != nil {
		t.Fatalf("signGrantTicketForGrant sub-second TTL: %v", err)
	}
	subSecPayload, err := proto.VerifyGrantTicket(subSecTok, serverPub, baseNow)
	if err != nil {
		t.Fatalf("verify sub-second-TTL ticket: %v", err)
	}
	if got := time.Duration(subSecPayload.ExpiresAt-subSecPayload.IssuedAt) * time.Second; got != time.Second {
		t.Fatalf("expected sub-second TTL clamped to 1s, got %v", got)
	}
	env.srv.cfg.GrantTicketTTL = proto.DefaultGrantTicketTTL

	// 3. Revoke grant + share while owner's node is OFFLINE; reconnecting /ws/signal peers_snapshot MUST carry them.
	if st := env.doJSON(http.MethodPost, "/api/v1/grants/"+grant.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke grant: %d", st)
	}
	var shareOnly proto.ShareCodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		AllowHostMetrics: true,
	}, &shareOnly); st != http.StatusOK {
		t.Fatalf("create second share: %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/"+shareOnly.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke second share: %d", st)
	}

	ownerWS, _, err := env.wsDialer.Dial(
		fmt.Sprintf("%s/ws/signal?token=%s&nodeId=%s", env.wsBase, ownerAuth.AccessToken, ownerNode.ID), nil)
	if err != nil {
		t.Fatalf("dial owner signal ws: %v", err)
	}
	defer ownerWS.Close()
	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	var snap proto.SignalEnvelope
	if err := ownerWS.ReadJSON(&snap); err != nil || snap.Type != "peers_snapshot" {
		t.Fatalf("expected initial peers_snapshot, got err=%v env=%+v", err, snap)
	}
	foundGrant := false
	for _, rec := range snap.RevokedGrants {
		if rec.ID == grant.ID && rec.ExpiresAt > time.Now().Unix() {
			foundGrant = true
		}
	}
	if !foundGrant {
		t.Fatalf("expected revoked grant %s with future expiresAt in peers_snapshot, got %+v", grant.ID, snap.RevokedGrants)
	}
	foundShare := false
	for _, rec := range snap.RevokedShares {
		if rec.ID == shareOnly.ID && rec.ExpiresAt > time.Now().Unix() {
			foundShare = true
		}
	}
	if !foundShare {
		t.Fatalf("expected revoked share %s with future expiresAt in peers_snapshot, got %+v", shareOnly.ID, snap.RevokedShares)
	}

	// 4. Multi-use share: single-grant revoke sets ShareRevoked=false (preserving ShareID metadata for compat),
	// re-redeem allocates a brand-new grant ID leaving old grant revoked, and share revoke sets ShareRevoked=true.
	var multiShare proto.ShareCodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		AllowHostMetrics: true,
		MaxUses:          5,
	}, &multiShare); st != http.StatusOK {
		t.Fatalf("create multi-use share: %d", st)
	}
	var firstGrant proto.ShareGrantInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: multiShare.Code,
	}, &firstGrant); st != http.StatusOK {
		t.Fatalf("redeem multi-use share #1: %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/grants/"+firstGrant.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke firstGrant: %d", st)
	}
	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	var singleRev proto.SignalEnvelope
	for {
		if err := ownerWS.ReadJSON(&singleRev); err != nil {
			t.Fatalf("read single-grant grant_revoked: %v", err)
		}
		if singleRev.Type == "grant_revoked" && singleRev.GrantID == firstGrant.ID {
			break
		}
	}
	if singleRev.ShareID != multiShare.ID || singleRev.ShareRevoked || singleRev.RevokedExpiresAt <= time.Now().Unix() {
		t.Fatalf("unexpected single-grant revoke envelope: %+v", singleRev)
	}

	var reGrant proto.ShareGrantInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: multiShare.Code,
	}, &reGrant); st != http.StatusOK {
		t.Fatalf("re-redeem multi-use share #2: %d", st)
	}
	if reGrant.ID == firstGrant.ID {
		t.Fatalf("expected re-redeem after revocation to allocate a fresh grant ID, reused %s", reGrant.ID)
	}

	if st := env.doJSON(http.MethodPost, "/api/v1/shares/"+multiShare.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke multiShare: %d", st)
	}
	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	var cascadeRev proto.SignalEnvelope
	for {
		if err := ownerWS.ReadJSON(&cascadeRev); err != nil {
			t.Fatalf("read cascade grant_revoked: %v", err)
		}
		if cascadeRev.Type == "grant_revoked" && cascadeRev.GrantID == reGrant.ID {
			break
		}
	}
	if cascadeRev.ShareID != multiShare.ID || !cascadeRev.ShareRevoked || cascadeRev.RevokedExpiresAt <= time.Now().Unix() {
		t.Fatalf("expected cascade revoke with ShareRevoked=true and future RevokedExpiresAt, got %+v", cascadeRev)
	}
}

func TestBuildRevocationsForNodeFiltersExpiredBeforeLimit(t *testing.T) {
	env := newTestEnv(t)
	now := time.Now().UTC()
	nodeID := "node-limit-filter"

	olderRevAt := now.Add(-2 * time.Hour)
	activeGrant := ShareGrantModel{
		ID:            "grant-active-older",
		ShareCodeID:   "share-active-older",
		Code:          "SM-ACTV-0001",
		NodeID:        nodeID,
		OwnerUserID:   "u-owner",
		GranteeUserID: "u-grantee",
		ExpiresAt:     nil,
		RevokedAt:     &olderRevAt,
		CreatedAt:     olderRevAt,
		UpdatedAt:     olderRevAt,
	}
	if err := env.srv.db.Create(&activeGrant).Error; err != nil {
		t.Fatalf("create activeGrant: %v", err)
	}
	activeShare := ShareCodeModel{
		ID:          "share-active-older",
		Code:        "SM-SHAR-ACTV",
		NodeID:      nodeID,
		OwnerUserID: "u-owner",
		ExpiresAt:   nil,
		RevokedAt:   &olderRevAt,
		CreatedAt:   olderRevAt,
		UpdatedAt:   olderRevAt,
	}
	if err := env.srv.db.Create(&activeShare).Error; err != nil {
		t.Fatalf("create activeShare: %v", err)
	}

	// Insert 1,050 newer revoked-but-already-expired grants & shares (> LIMIT 1024).
	newerRevAt := now.Add(-5 * time.Minute)
	alreadyExp := now.Add(-(proto.GrantTicketRevocationSkew + time.Minute))
	const floodCount = 1050
	expiredGrants := make([]ShareGrantModel, floodCount)
	expiredShares := make([]ShareCodeModel, floodCount)
	for i := 0; i < floodCount; i++ {
		expiredGrants[i] = ShareGrantModel{
			ID:            fmt.Sprintf("grant-exp-%04d", i),
			ShareCodeID:   fmt.Sprintf("share-exp-%04d", i),
			Code:          fmt.Sprintf("SM-EXPG-%04d", i),
			NodeID:        nodeID,
			OwnerUserID:   "u-owner",
			GranteeUserID: "u-grantee",
			ExpiresAt:     &alreadyExp,
			RevokedAt:     &newerRevAt,
			CreatedAt:     newerRevAt,
			UpdatedAt:     newerRevAt,
		}
		expiredShares[i] = ShareCodeModel{
			ID:          fmt.Sprintf("share-exp-%04d", i),
			Code:        fmt.Sprintf("SM-EXPS-%04d", i),
			NodeID:      nodeID,
			OwnerUserID: "u-owner",
			ExpiresAt:   &alreadyExp,
			RevokedAt:   &newerRevAt,
			CreatedAt:   newerRevAt,
			UpdatedAt:   newerRevAt,
		}
	}
	if err := env.srv.db.CreateInBatches(expiredGrants, 200).Error; err != nil {
		t.Fatalf("insert expired grants: %v", err)
	}
	if err := env.srv.db.CreateInBatches(expiredShares, 200).Error; err != nil {
		t.Fatalf("insert expired shares: %v", err)
	}

	grants, shares := env.srv.buildRevocationsForNode(nodeID, now)
	if len(grants) != 1 || grants[0].ID != "grant-active-older" {
		t.Fatalf("expected only grant-active-older after SQL expiry filter before LIMIT, got len=%d first=%+v", len(grants), grants)
	}
	if len(shares) != 1 || shares[0].ID != "share-active-older" {
		t.Fatalf("expected only share-active-older after SQL expiry filter before LIMIT, got len=%d first=%+v", len(shares), shares)
	}
}
