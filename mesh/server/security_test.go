package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"net/http"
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
			Code: fmt.Sprintf("SM-BAD%d-XXXX", i),
		}, nil)
		if st != http.StatusNotFound {
			t.Fatalf("redeem attempt %d expected 404, got %d", i, st)
		}
	}
	if redeemLocked := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", pwChangeResp.AccessToken, proto.RedeemShareRequest{
		Code: "SM-MORE-GUESS",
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
