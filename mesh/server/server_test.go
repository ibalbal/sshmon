package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

type pipeAddr string

func (a pipeAddr) Network() string { return "pipe" }
func (a pipeAddr) String() string  { return string(a) }

type pipeListener struct {
	conns  chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newPipeListener() *pipeListener {
	return &pipeListener{
		conns:  make(chan net.Conn, 64),
		closed: make(chan struct{}),
	}
}

func (l *pipeListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.conns:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *pipeListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *pipeListener) Addr() net.Addr { return pipeAddr("sshmon-test-pipe") }

func (l *pipeListener) DialContext(ctx context.Context, _, _ string) (net.Conn, error) {
	c1, c2 := net.Pipe()
	select {
	case l.conns <- c2:
		return c1, nil
	case <-l.closed:
		_ = c1.Close()
		_ = c2.Close()
		return nil, net.ErrClosed
	case <-ctx.Done():
		_ = c1.Close()
		_ = c2.Close()
		return nil, ctx.Err()
	}
}

type testEnv struct {
	t        *testing.T
	dbPath   string
	srv      *Server
	httpSrv  *http.Server
	httpCli  *http.Client
	wsDialer *websocket.Dialer
	baseURL  string
	wsBase   string
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "sshmon_test.db")
	cfg := DefaultConfig()
	cfg.DBDriver = "sqlite"
	cfg.DBDSN = dbPath
	cfg.STUNPort1 = 0 // ephemeral port 1
	cfg.STUNPort2 = 0 // ephemeral port 2
	cfg.PublicServerURL = "https://mesh.example.com"

	srv, err := New(cfg)
	if err != nil {
		t.Fatalf("server.New failed: %v", err)
	}

	ln := newPipeListener()
	httpSrv := &http.Server{Handler: srv.Handler()}
	go func() {
		_ = httpSrv.Serve(ln)
	}()

	httpCli := &http.Client{
		Transport: &http.Transport{
			DialContext: ln.DialContext,
		},
		Timeout: 10 * time.Second,
	}
	wsDialer := &websocket.Dialer{
		NetDialContext:   ln.DialContext,
		HandshakeTimeout: 5 * time.Second,
	}

	t.Cleanup(func() {
		_ = httpSrv.Close()
		_ = ln.Close()
		_ = srv.Close()
	})

	return &testEnv{
		t:        t,
		dbPath:   dbPath,
		srv:      srv,
		httpSrv:  httpSrv,
		httpCli:  httpCli,
		wsDialer: wsDialer,
		baseURL:  "http://sshmon.local",
		wsBase:   "ws://sshmon.local",
	}
}

func (e *testEnv) doJSON(method, path, token string, reqBody any, dst any) int {
	e.t.Helper()
	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			e.t.Fatalf("marshal request body: %v", err)
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, e.baseURL+path, bodyReader)
	if err != nil {
		e.t.Fatalf("new request: %v", err)
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := e.httpCli.Do(req)
	if err != nil {
		e.t.Fatalf("http %s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	rawResp, _ := io.ReadAll(resp.Body)
	if dst != nil && len(rawResp) > 0 && resp.StatusCode >= 200 && resp.StatusCode < 300 {
		if err := json.Unmarshal(rawResp, dst); err != nil {
			e.t.Fatalf("unmarshal %s %s (%d): %v (body=%s)", method, path, resp.StatusCode, err, string(rawResp))
		}
	}
	return resp.StatusCode
}

func genNodePubKeyB64(t *testing.T) string {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(pub)
}

func TestAuthLifecycleAndAdminBootstrap(t *testing.T) {
	env := newTestEnv(t)

	// 1. First registered user automatically gets role == "admin"
	var adminAuth proto.AuthResponse
	code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "alice",
		Password: "alice-password-123",
	}, &adminAuth)
	if code != http.StatusOK {
		t.Fatalf("expected 200 registering first user, got %d", code)
	}
	if adminAuth.User.Role != proto.RoleAdmin {
		t.Fatalf("expected first user role 'admin', got %q", adminAuth.User.Role)
	}
	if adminAuth.AccessToken == "" || adminAuth.RefreshToken == "" || adminAuth.ServerPublicKey == "" {
		t.Fatalf("missing auth response fields: %+v", adminAuth)
	}

	// 2. Second registered user gets role == "user"
	var userAuth proto.AuthResponse
	code = env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "bob",
		Password: "bob-password-123",
	}, &userAuth)
	if code != http.StatusOK {
		t.Fatalf("expected 200 registering second user, got %d", code)
	}
	if userAuth.User.Role != proto.RoleUser {
		t.Fatalf("expected second user role 'user', got %q", userAuth.User.Role)
	}

	// Duplicate username rejected with 409
	if dupCode := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "bob",
		Password: "another-password",
	}, nil); dupCode != http.StatusConflict {
		t.Fatalf("expected 409 for duplicate username, got %d", dupCode)
	}

	// 3. Login & /auth/me
	var loginResp proto.AuthResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "bob",
		Password: "bob-password-123",
	}, &loginResp); st != http.StatusOK {
		t.Fatalf("expected 200 login, got %d", st)
	}
	if bad := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "bob",
		Password: "wrong-password",
	}, nil); bad != http.StatusUnauthorized {
		t.Fatalf("expected 401 bad password, got %d", bad)
	}

	var me proto.UserInfo
	if st := env.doJSON(http.MethodGet, "/api/v1/auth/me", loginResp.AccessToken, nil, &me); st != http.StatusOK {
		t.Fatalf("expected 200 /auth/me, got %d", st)
	}
	if me.Username != "bob" || me.Role != proto.RoleUser {
		t.Fatalf("unexpected /auth/me: %+v", me)
	}

	// 4. Refresh token rotation
	var refreshed proto.AuthResponse
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/refresh", "", map[string]string{
		"refreshToken": loginResp.RefreshToken,
	}, &refreshed); st != http.StatusOK {
		t.Fatalf("expected 200 /auth/refresh, got %d", st)
	}
	if refreshed.AccessToken == "" || refreshed.RefreshToken == "" || refreshed.RefreshToken == loginResp.RefreshToken {
		t.Fatalf("expected rotated refresh token")
	}
	// Replaying old refresh token must fail
	if replay := env.doJSON(http.MethodPost, "/api/v1/auth/refresh", "", map[string]string{
		"refreshToken": loginResp.RefreshToken,
	}, nil); replay != http.StatusUnauthorized {
		t.Fatalf("expected 401 replaying old refresh token, got %d", replay)
	}

	// 5. Password change
	if badPw := env.doJSON(http.MethodPost, "/api/v1/auth/password", refreshed.AccessToken, map[string]string{
		"currentPassword": "wrong",
		"newPassword":     "new-bob-pass",
	}, nil); badPw != http.StatusUnauthorized {
		t.Fatalf("expected 401 wrong currentPassword, got %d", badPw)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/password", refreshed.AccessToken, map[string]string{
		"currentPassword": "bob-password-123",
		"newPassword":     "new-bob-pass-456",
	}, nil); st != http.StatusOK {
		t.Fatalf("expected 200 password change, got %d", st)
	}
	if oldLogin := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "bob",
		Password: "bob-password-123",
	}, nil); oldLogin != http.StatusUnauthorized {
		t.Fatalf("expected old password rejected after change, got %d", oldLogin)
	}
	if newLogin := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "bob",
		Password: "new-bob-pass-456",
	}, nil); newLogin != http.StatusOK {
		t.Fatalf("expected new password accepted, got %d", newLogin)
	}
}

func TestNodesAdminCRUDAndSettings(t *testing.T) {
	env := newTestEnv(t)

	var adminAuth, userAuth proto.AuthResponse
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "admin", Password: "AdminPassword#1"}, &adminAuth)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "user1", Password: "UserPassword#2"}, &userAuth)

	// Non-admin must be rejected on /api/v1/admin/*
	if st := env.doJSON(http.MethodGet, "/api/v1/admin/stats", userAuth.AccessToken, nil, nil); st != http.StatusForbidden {
		t.Fatalf("expected 403 for non-admin on /admin/stats, got %d", st)
	}

	// Register node & update policy + name
	pk1 := genNodePubKeyB64(t)
	var node proto.NodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/nodes/register", userAuth.AccessToken, proto.RegisterNodeRequest{
		Name:       "MacBook-Pro",
		Hostname:   "mbp.local",
		OSType:     "darwin",
		Version:    "1.0.0",
		PublicKey:  pk1,
		NATType:    proto.NATEasyCone,
		Endpoints:  []proto.CandidateEndpoint{{Addr: "192.168.1.20:51820", Kind: "lan"}},
		LANSubnets: []string{"192.168.1.0/24"},
		Policy: proto.NodeSelfPolicy{
			AllowHostMetrics: true,
		},
	}, &node); st != http.StatusOK {
		t.Fatalf("register node failed: %d", st)
	}

	// Connect WSS to verify policy_updated push
	wsURL := fmt.Sprintf("%s/ws/signal?token=%s&nodeId=%s", env.wsBase, userAuth.AccessToken, node.ID)
	ws, _, err := env.wsDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial signal ws: %v", err)
	}
	defer ws.Close()

	// Drain initial peers_snapshot
	var snap proto.SignalEnvelope
	_ = ws.SetReadDeadline(time.Now().Add(3 * time.Second))
	if err := ws.ReadJSON(&snap); err != nil || snap.Type != "peers_snapshot" {
		t.Fatalf("expected peers_snapshot, got err=%v env=%+v", err, snap)
	}

	// Update node policy -> expect updated response + policy_updated over WSS
	var updatedNode proto.NodeInfo
	if st := env.doJSON(http.MethodPut, "/api/v1/nodes/"+node.ID+"/policy", userAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   true,
		SubnetPolicy: proto.SubnetPolicy{
			Mode:         proto.SubnetCustomList,
			AllowedRules: []string{"192.168.1.50:22"},
		},
	}, &updatedNode); st != http.StatusOK {
		t.Fatalf("update policy failed: %d", st)
	}
	if !updatedNode.AllowHostPTY || !updatedNode.ActAsConnector || updatedNode.SubnetPolicy.Mode != proto.SubnetCustomList {
		t.Fatalf("policy fields not updated: %+v", updatedNode)
	}

	var polPush proto.SignalEnvelope
	_ = ws.SetReadDeadline(time.Now().Add(3 * time.Second))
	if err := ws.ReadJSON(&polPush); err != nil || polPush.Type != "policy_updated" {
		t.Fatalf("expected policy_updated over WSS, got err=%v env=%+v", err, polPush)
	}

	// Rename node
	if st := env.doJSON(http.MethodPut, "/api/v1/nodes/"+node.ID, userAuth.AccessToken, map[string]string{
		"name": "Office-Mac-Studio",
	}, &updatedNode); st != http.StatusOK || updatedNode.Name != "Office-Mac-Studio" {
		t.Fatalf("rename node failed: status=%d name=%q", st, updatedNode.Name)
	}

	// Admin Settings update: disable open registration
	var settings proto.ServerSettings
	if st := env.doJSON(http.MethodGet, "/api/v1/admin/settings", adminAuth.AccessToken, nil, &settings); st != http.StatusOK {
		t.Fatalf("get admin settings failed: %d", st)
	}
	settings.AllowOpenRegistration = false
	settings.DefaultMaxNodes = 5
	settings.DefaultRelayKbpsCap = 8192
	var savedSettings proto.ServerSettings
	if st := env.doJSON(http.MethodPut, "/api/v1/admin/settings", adminAuth.AccessToken, settings, &savedSettings); st != http.StatusOK {
		t.Fatalf("put admin settings failed: %d", st)
	}
	if savedSettings.AllowOpenRegistration || savedSettings.DefaultMaxNodes != 5 {
		t.Fatalf("settings not persisted: %+v", savedSettings)
	}

	// Open registration should now be blocked
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "outsider",
		Password: "OutsiderPass#123",
	}, nil); st != http.StatusForbidden {
		t.Fatalf("expected 403 when open registration disabled, got %d", st)
	}

	// Admin user create with maxNodes=1, verify node quota enforcement, patch, list, stats, delete
	var createdByAdmin proto.UserInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/admin/users", adminAuth.AccessToken, map[string]any{
		"username":     "charlie",
		"password":     "charlie-pw",
		"role":         "user",
		"maxNodes":     1,
		"relayKbpsCap": 2048,
	}, &createdByAdmin); st != http.StatusOK {
		t.Fatalf("admin create user failed: %d", st)
	}

	var charlieLogin proto.AuthResponse
	env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "charlie",
		Password: "charlie-pw",
	}, &charlieLogin)
	var charlieNode proto.NodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/nodes/register", charlieLogin.AccessToken, proto.RegisterNodeRequest{
		Name: "Charlie-1",
	}, &charlieNode); st != http.StatusOK {
		t.Fatalf("expected first node within maxNodes=1 to succeed, got %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/nodes/register", charlieLogin.AccessToken, proto.RegisterNodeRequest{
		Name: "Charlie-2",
	}, nil); st != http.StatusForbidden {
		t.Fatalf("expected 403 exceeding maxNodes=1, got %d", st)
	}

	var patchedUser proto.UserInfo
	if st := env.doJSON(http.MethodPatch, "/api/v1/admin/users/"+createdByAdmin.ID, adminAuth.AccessToken, map[string]any{
		"disabled": true,
		"maxNodes": 12,
	}, &patchedUser); st != http.StatusOK || !patchedUser.Disabled || patchedUser.MaxNodes != 12 {
		t.Fatalf("admin patch user failed: st=%d user=%+v", st, patchedUser)
	}

	// Disabled user cannot log in or use existing accessToken
	if st := env.doJSON(http.MethodGet, "/api/v1/auth/me", charlieLogin.AccessToken, nil, nil); st != http.StatusUnauthorized {
		t.Fatalf("expected 401 using access token of disabled user, got %d", st)
	}
	if st := env.doJSON(http.MethodPost, "/api/v1/auth/login", "", proto.AuthRequest{
		Username: "charlie",
		Password: "charlie-pw",
	}, nil); st != http.StatusForbidden {
		t.Fatalf("expected 403 logging into disabled user, got %d", st)
	}

	var stats proto.DashboardStats
	if st := env.doJSON(http.MethodGet, "/api/v1/admin/stats", adminAuth.AccessToken, nil, &stats); st != http.StatusOK {
		t.Fatalf("admin stats failed: %d", st)
	}
	if stats.TotalUsers != 3 || stats.TotalNodes != 2 || stats.OnlineNodes != 1 {
		t.Fatalf("unexpected dashboard stats: %+v", stats)
	}

	if st := env.doJSON(http.MethodDelete, "/api/v1/admin/users/"+createdByAdmin.ID, adminAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("admin delete user failed: %d", st)
	}
}

func TestShareRedeemLimitsGrantTicketsAndRevokePush(t *testing.T) {
	env := newTestEnv(t)

	var ownerAuth, granteeAuth, thirdAuth proto.AuthResponse
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "owner", Password: "OwnerPass#123"}, &ownerAuth)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "grantee", Password: "GranteePass#123"}, &granteeAuth)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "third", Password: "ThirdPass#123"}, &thirdAuth)

	ownerPub := genNodePubKeyB64(t)
	var ownerNode proto.NodeInfo
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, proto.RegisterNodeRequest{
		Name:      "Connector-Box",
		OSType:    "linux",
		PublicKey: ownerPub,
		NATType:   proto.NATEasyCone,
	}, &ownerNode)

	granteePub1 := genNodePubKeyB64(t)
	var granteeNode1 proto.NodeInfo
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", granteeAuth.AccessToken, proto.RegisterNodeRequest{
		Name:      "Grantee-Laptop-1",
		OSType:    "darwin",
		PublicKey: granteePub1,
	}, &granteeNode1)

	// Connect owner's node on /ws/signal to verify real-time grant_revoked push!
	ownerWS, _, err := env.wsDialer.Dial(
		fmt.Sprintf("%s/ws/signal?token=%s&nodeId=%s", env.wsBase, ownerAuth.AccessToken, ownerNode.ID), nil)
	if err != nil {
		t.Fatalf("dial owner signal ws: %v", err)
	}
	defer ownerWS.Close()
	// Read initial snapshot
	var initEnv proto.SignalEnvelope
	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	_ = ownerWS.ReadJSON(&initEnv)

	// 1. Create share code with maxUses=1
	var share proto.ShareCodeInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		Note:             "Prod LAN SSH",
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetCustomList, AllowedRules: []string{"10.0.0.12:22"}},
		MaxUses:          1,
		MaxSessions:      4,
		ExpiresInSeconds: 3600,
	}, &share); st != http.StatusOK {
		t.Fatalf("create share failed: %d", st)
	}
	if !strings.HasPrefix(share.Code, proto.ShareCodePrefix) || len(share.Code) != len(proto.ShareCodePrefix)+9 {
		t.Fatalf("unexpected share code format: %q", share.Code)
	}
	if !strings.HasPrefix(share.ShareURL, proto.BrandURLScheme+"://share/"+share.Code+"?server=") {
		t.Fatalf("unexpected shareUrl: %q", share.ShareURL)
	}

	// 2. Self-redeem MUST be rejected
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", ownerAuth.AccessToken, proto.RedeemShareRequest{
		Code: share.Code,
	}, nil); st != http.StatusBadRequest {
		t.Fatalf("expected 400 self-redeem rejection, got %d", st)
	}

	// 3. First redemption by grantee succeeds & returns verifiable GrantTicket
	var grant proto.ShareGrantInfo
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: share.Code,
	}, &grant); st != http.StatusOK {
		t.Fatalf("expected 200 redeeming share, got %d", st)
	}
	if grant.GrantTicket == "" {
		t.Fatalf("expected signed grantTicket in redeem response")
	}

	serverPubBytes, err := base64.StdEncoding.DecodeString(granteeAuth.ServerPublicKey)
	if err != nil {
		t.Fatalf("decode serverPublicKey: %v", err)
	}
	verified, err := proto.VerifyGrantTicket(grant.GrantTicket, ed25519.PublicKey(serverPubBytes), time.Now())
	if err != nil {
		t.Fatalf("VerifyGrantTicket failed: %v", err)
	}
	if verified.GrantID != grant.ID || verified.TargetNodeID != ownerNode.ID || !verified.AllowHostMetrics || verified.AllowHostPTY {
		t.Fatalf("unexpected GrantTicket payload: %+v", verified)
	}
	if len(verified.AllowedPubKeys) != 1 || verified.AllowedPubKeys[0] != granteePub1 {
		t.Fatalf("expected AllowedPubKeys=[%s], got %+v", granteePub1, verified.AllowedPubKeys)
	}

	// 4. Second redemption MUST fail due to maxUses=1
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", thirdAuth.AccessToken, proto.RedeemShareRequest{
		Code: share.Code,
	}, nil); st != http.StatusBadRequest {
		t.Fatalf("expected 400 when maxUses=1 exhausted, got %d", st)
	}

	// 5. Expired share code MUST be rejected
	var expShare proto.ShareCodeInfo
	env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		ExpiresInSeconds: 1,
	}, &expShare)
	past := time.Now().UTC().Add(-10 * time.Second)
	_ = env.srv.db.Model(&ShareCodeModel{}).Where("id = ?", expShare.ID).Update("expires_at", past).Error
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", thirdAuth.AccessToken, proto.RedeemShareRequest{
		Code: expShare.Code,
	}, nil); st != http.StatusBadRequest {
		t.Fatalf("expected 400 for expired share code, got %d", st)
	}

	// 6. Grantee registers a SECOND node -> GET /api/v1/nodes dynamically signs fresh grantTicket containing BOTH pubkeys!
	granteePub2 := genNodePubKeyB64(t)
	var granteeNode2 proto.NodeInfo
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", granteeAuth.AccessToken, proto.RegisterNodeRequest{
		Name:      "Grantee-iMac-2",
		OSType:    "darwin",
		PublicKey: granteePub2,
	}, &granteeNode2)

	var listResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if st := env.doJSON(http.MethodGet, "/api/v1/nodes", granteeAuth.AccessToken, nil, &listResp); st != http.StatusOK {
		t.Fatalf("GET /api/v1/nodes failed: %d", st)
	}
	var sharedView *proto.NodeInfo
	for i := range listResp.Nodes {
		if listResp.Nodes[i].ID == ownerNode.ID {
			sharedView = &listResp.Nodes[i]
			break
		}
	}
	if sharedView == nil || !sharedView.IsSharedWithMe || sharedView.GrantTicket == "" {
		t.Fatalf("expected shared node in GET /api/v1/nodes, got %+v", listResp.Nodes)
	}
	refreshedTicket, err := proto.VerifyGrantTicket(sharedView.GrantTicket, ed25519.PublicKey(serverPubBytes), time.Now())
	if err != nil {
		t.Fatalf("verify refreshed grant ticket: %v", err)
	}
	if len(refreshedTicket.AllowedPubKeys) != 2 {
		t.Fatalf("expected 2 pubkeys in refreshed GrantTicket, got %+v", refreshedTicket.AllowedPubKeys)
	}

	// 7. Revoke grant -> owner's online node MUST immediately receive grant_revoked over WSS!
	if st := env.doJSON(http.MethodPost, "/api/v1/grants/"+grant.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke grant failed: %d", st)
	}

	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	var revMsg proto.SignalEnvelope
	for {
		if err := ownerWS.ReadJSON(&revMsg); err != nil {
			t.Fatalf("expected grant_revoked over WSS, read failed: %v", err)
		}
		if revMsg.Type == "grant_revoked" {
			break
		}
	}
	if revMsg.GrantID != grant.ID || revMsg.ShareID != share.ID {
		t.Fatalf("unexpected grant_revoked payload: %+v", revMsg)
	}

	// Revoked node must no longer appear in grantee's GET /api/v1/nodes
	var afterRevoke struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	env.doJSON(http.MethodGet, "/api/v1/nodes", granteeAuth.AccessToken, nil, &afterRevoke)
	for _, n := range afterRevoke.Nodes {
		if n.ID == ownerNode.ID {
			t.Fatalf("revoked node still visible in grantee's node list")
		}
	}

	// 8. Also test revoking a ShareCode directly (/api/v1/shares/:id/revoke) cascades grant_revoked over WSS!
	var share2 proto.ShareCodeInfo
	env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           ownerNode.ID,
		AllowHostMetrics: true,
	}, &share2)
	var grant2 proto.ShareGrantInfo
	env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: share2.ShareURL, // also verifies airtty://share/... URL redemption!
	}, &grant2)
	if st := env.doJSON(http.MethodPost, "/api/v1/shares/"+share2.ID+"/revoke", ownerAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke share2 failed: %d", st)
	}
	_ = ownerWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		if err := ownerWS.ReadJSON(&revMsg); err != nil {
			t.Fatalf("expected grant_revoked on share revoke: %v", err)
		}
		if revMsg.Type == "grant_revoked" && revMsg.GrantID == grant2.ID && revMsg.ShareID == share2.ID {
			break
		}
	}
}

func TestWebSocketPunchSignalingAndUnauthorizedRejection(t *testing.T) {
	env := newTestEnv(t)

	var userA, userB, userRogue proto.AuthResponse
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "ua", Password: "UserAPass#123"}, &userA)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "ub", Password: "UserBPass#123"}, &userB)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "rogue", Password: "RoguePass#123"}, &userRogue)

	var nodeA, nodeB, nodeRogue proto.NodeInfo
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", userA.AccessToken, proto.RegisterNodeRequest{
		Name:      "NodeA",
		PublicKey: genNodePubKeyB64(t),
		NATType:   proto.NATEasyCone,
		Endpoints: []proto.CandidateEndpoint{{Addr: "203.0.113.10:41000", Kind: "stun4"}},
	}, &nodeA)
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", userB.AccessToken, proto.RegisterNodeRequest{
		Name:      "NodeB",
		PublicKey: genNodePubKeyB64(t),
		NATType:   proto.NATSequentialSymmetric,
		Endpoints: []proto.CandidateEndpoint{{Addr: "198.51.100.20:52000", Kind: "stun4", Stride: 2}},
	}, &nodeB)
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", userRogue.AccessToken, proto.RegisterNodeRequest{
		Name:      "NodeRogue",
		PublicKey: genNodePubKeyB64(t),
		Endpoints: []proto.CandidateEndpoint{{Addr: "192.0.2.99:60000", Kind: "stun4"}},
	}, &nodeRogue)

	// Share NodeA with UserB
	var sc proto.ShareCodeInfo
	env.doJSON(http.MethodPost, "/api/v1/shares", userA.AccessToken, proto.CreateShareRequest{
		NodeID:           nodeA.ID,
		AllowHostMetrics: true,
	}, &sc)
	var grant proto.ShareGrantInfo
	env.doJSON(http.MethodPost, "/api/v1/shares/redeem", userB.AccessToken, proto.RedeemShareRequest{Code: sc.Code}, &grant)

	dialSignal := func(tok, nid string) *websocket.Conn {
		c, _, err := env.wsDialer.Dial(fmt.Sprintf("%s/ws/signal?token=%s&nodeId=%s", env.wsBase, tok, nid), nil)
		if err != nil {
			t.Fatalf("dial signal %s: %v", nid, err)
		}
		var snap proto.SignalEnvelope
		_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
		if err := c.ReadJSON(&snap); err != nil || snap.Type != "peers_snapshot" {
			t.Fatalf("expected peers_snapshot for %s, got err=%v snap=%+v", nid, err, snap)
		}
		return c
	}

	wsA := dialSignal(userA.AccessToken, nodeA.ID)
	defer wsA.Close()
	wsB := dialSignal(userB.AccessToken, nodeB.ID)
	defer wsB.Close()
	wsRogue := dialSignal(userRogue.AccessToken, nodeRogue.ID)
	defer wsRogue.Close()

	// 1. Rogue sends punch_request to NodeA -> MUST be rejected (no punch_start delivered to Rogue or NodeA)
	if err := wsRogue.WriteJSON(proto.SignalEnvelope{
		Type:     "punch_request",
		ToNodeID: nodeA.ID,
	}); err != nil {
		t.Fatal(err)
	}
	if err := wsRogue.WriteJSON(proto.SignalEnvelope{Type: "ping"}); err != nil {
		t.Fatal(err)
	}
	_ = wsRogue.SetReadDeadline(time.Now().Add(2 * time.Second))
	var rogueReply proto.SignalEnvelope
	if err := wsRogue.ReadJSON(&rogueReply); err != nil {
		t.Fatalf("read rogue pong: %v", err)
	}
	if rogueReply.Type == "punch_start" {
		t.Fatalf("SECURITY FAILURE: unauthorized node received punch_start: %+v", rogueReply)
	}
	if rogueReply.Type != "pong" {
		t.Fatalf("expected pong, got %+v", rogueReply)
	}

	// 2. Authorized NodeB sends punch_request to NodeA -> BOTH NodeA and NodeB receive punch_start!
	if err := wsB.WriteJSON(proto.SignalEnvelope{
		Type:     "punch_request",
		ToNodeID: nodeA.ID,
	}); err != nil {
		t.Fatal(err)
	}

	readUntilPunchStart := func(c *websocket.Conn, label string) proto.SignalEnvelope {
		_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			var env proto.SignalEnvelope
			if err := c.ReadJSON(&env); err != nil {
				t.Fatalf("waiting for punch_start on %s: %v", label, err)
			}
			if env.Type == "punch_start" {
				return env
			}
		}
	}

	psB := readUntilPunchStart(wsB, "NodeB")
	psA := readUntilPunchStart(wsA, "NodeA")

	if psB.FromNodeID != nodeA.ID || len(psB.Endpoints) == 0 || psB.Endpoints[0].Addr != "203.0.113.10:41000" || psB.Node == nil {
		t.Fatalf("unexpected punch_start received by NodeB: %+v", psB)
	}
	if psA.FromNodeID != nodeB.ID || len(psA.Endpoints) == 0 || psA.Endpoints[0].Addr != "198.51.100.20:52000" || psA.Node == nil {
		t.Fatalf("unexpected punch_start received by NodeA: %+v", psA)
	}
}

type dgramPacket struct {
	data []byte
	addr net.Addr
}

type memPacketConn struct {
	local  *net.UDPAddr
	inCh   chan dgramPacket
	peer   *memPacketConn
	closed chan struct{}
	once   sync.Once
}

func newMemPacketPair(clientAddr, serverAddr *net.UDPAddr) (*memPacketConn, *memPacketConn) {
	c := &memPacketConn{local: clientAddr, inCh: make(chan dgramPacket, 16), closed: make(chan struct{})}
	s := &memPacketConn{local: serverAddr, inCh: make(chan dgramPacket, 16), closed: make(chan struct{})}
	c.peer = s
	s.peer = c
	return c, s
}

func (m *memPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	select {
	case <-m.closed:
		return 0, nil, net.ErrClosed
	case pkt := <-m.inCh:
		n := copy(p, pkt.data)
		return n, pkt.addr, nil
	}
}

func (m *memPacketConn) WriteTo(p []byte, _ net.Addr) (int, error) {
	select {
	case <-m.closed:
		return 0, net.ErrClosed
	default:
	}
	cp := append([]byte(nil), p...)
	select {
	case m.peer.inCh <- dgramPacket{data: cp, addr: m.local}:
		return len(p), nil
	case <-m.peer.closed:
		return 0, net.ErrClosed
	}
}

func (m *memPacketConn) Close() error {
	m.once.Do(func() { close(m.closed) })
	return nil
}

func (m *memPacketConn) LocalAddr() net.Addr                { return m.local }
func (m *memPacketConn) SetDeadline(_ time.Time) error      { return nil }
func (m *memPacketConn) SetReadDeadline(_ time.Time) error  { return nil }
func (m *memPacketConn) SetWriteDeadline(_ time.Time) error { return nil }

func TestDualPortSTUNServer(t *testing.T) {
	env := newTestEnv(t)

	// Verify real Dual-Port UDP listeners bound two distinct ports
	p1 := env.srv.STUNPort1()
	p2 := env.srv.STUNPort2()
	if p1 <= 0 || p2 <= 0 || p1 == p2 {
		t.Fatalf("expected two distinct ephemeral STUN ports, got %d and %d", p1, p2)
	}

	// Exercise the full Dual-Port STUNServer serveConn goroutines across both ports (IPv4 + IPv6)
	c1, s1 := newMemPacketPair(
		&net.UDPAddr{IP: net.ParseIP("198.51.100.77"), Port: 49152},
		&net.UDPAddr{IP: net.IPv4zero, Port: 3478},
	)
	c2, s2 := newMemPacketPair(
		&net.UDPAddr{IP: net.ParseIP("198.51.100.77"), Port: 49154},
		&net.UDPAddr{IP: net.IPv4zero, Port: 3479},
	)
	dualSTUN := StartDualSTUNFromConns([]net.PacketConn{s1, s2}, []int{3478, 3479})
	defer dualSTUN.Close()

	verifyIPv4RoundTrip := func(cli net.PacketConn, wantIP net.IP, wantPort int) {
		var req [20]byte
		binary.BigEndian.PutUint16(req[0:2], 0x0001)     // Binding Request
		binary.BigEndian.PutUint16(req[2:4], 0)          // 0 attributes
		binary.BigEndian.PutUint32(req[4:8], 0x2112A442) // Magic Cookie
		_, _ = rand.Read(req[8:20])                      // 12-byte Transaction ID

		if _, err := cli.WriteTo(req[:], &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3478}); err != nil {
			t.Fatalf("write stun request: %v", err)
		}
		buf := make([]byte, 256)
		n, _, err := cli.ReadFrom(buf)
		if err != nil {
			t.Fatalf("read stun response: %v", err)
		}
		if n != 32 {
			t.Fatalf("expected 32-byte IPv4 STUN response, got %d", n)
		}
		if binary.BigEndian.Uint16(buf[0:2]) != 0x0101 {
			t.Fatalf("expected 0x0101 Binding Success Response, got 0x%04x", binary.BigEndian.Uint16(buf[0:2]))
		}
		if !bytes.Equal(buf[8:20], req[8:20]) {
			t.Fatalf("STUN transaction ID mismatch")
		}
		if binary.BigEndian.Uint16(buf[20:22]) != 0x0020 || buf[25] != 0x01 {
			t.Fatalf("expected IPv4 XOR-MAPPED-ADDRESS (0x0020)")
		}
		gotPort := int(binary.BigEndian.Uint16(buf[26:28]) ^ 0x2112)
		if gotPort != wantPort {
			t.Fatalf("expected mapped port %d, got %d", wantPort, gotPort)
		}
		var cookie [4]byte
		binary.BigEndian.PutUint32(cookie[:], 0x2112A442)
		gotIP := net.IPv4(buf[28]^cookie[0], buf[29]^cookie[1], buf[30]^cookie[2], buf[31]^cookie[3])
		if !gotIP.Equal(wantIP.To4()) {
			t.Fatalf("expected mapped IP %s, got %s", wantIP, gotIP)
		}
	}

	verifyIPv4RoundTrip(c1, net.ParseIP("198.51.100.77"), 49152)
	verifyIPv4RoundTrip(c2, net.ParseIP("198.51.100.77"), 49154)

	// If kernel UDP loopback sendto is permitted in the current environment, also test live UDP sockets!
	if udpCli, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0}); err == nil {
		defer udpCli.Close()
		var probe [20]byte
		binary.BigEndian.PutUint16(probe[0:2], 0x0001)
		binary.BigEndian.PutUint32(probe[4:8], 0x2112A442)
		_, _ = rand.Read(probe[8:20])
		if _, wErr := udpCli.WriteToUDP(probe[:], &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: p1}); wErr == nil {
			_ = udpCli.SetReadDeadline(time.Now().Add(2 * time.Second))
			buf := make([]byte, 128)
			n, _, rErr := udpCli.ReadFromUDP(buf)
			if rErr != nil || n != 32 {
				t.Fatalf("live UDP STUN read failed: n=%d err=%v", n, rErr)
			}
		} else if !strings.Contains(wErr.Error(), "operation not permitted") && !errors.Is(wErr, os.ErrPermission) {
			t.Fatalf("unexpected UDP error: %v", wErr)
		}
	}

	// Verify IPv6 XOR-MAPPED-ADDRESS (44-byte response, cookie+txID 128-bit XOR mask)
	var req6 [20]byte
	binary.BigEndian.PutUint16(req6[0:2], 0x0001)
	binary.BigEndian.PutUint32(req6[4:8], 0x2112A442)
	_, _ = rand.Read(req6[8:20])
	ip6 := net.ParseIP("2001:db8::1234")
	resp6, ok := BuildSTUNBindingResponse(req6[:], &net.UDPAddr{IP: ip6, Port: 54321})
	if !ok || len(resp6) != 44 || resp6[25] != 0x02 {
		t.Fatalf("expected valid 44-byte IPv6 STUN response")
	}
	var mask [16]byte
	binary.BigEndian.PutUint32(mask[0:4], 0x2112A442)
	copy(mask[4:16], req6[8:20])
	decoded6 := make(net.IP, 16)
	for i := 0; i < 16; i++ {
		decoded6[i] = resp6[28+i] ^ mask[i]
	}
	if !decoded6.Equal(ip6) {
		t.Fatalf("IPv6 XOR decode mismatch: got %s, want %s", decoded6, ip6)
	}
}

func TestZeroKnowledgeRelayForwardingAndImmediateRevokeBlock(t *testing.T) {
	env := newTestEnv(t)

	var adminAuth, userB, userRogue proto.AuthResponse
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "ownerA", Password: "OwnerAPass#123"}, &adminAuth)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "granteeB", Password: "GranteeBPass#123"}, &userB)
	env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{Username: "rogueC", Password: "RogueCPass#123"}, &userRogue)

	var nodeA, nodeB, nodeC proto.NodeInfo
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", adminAuth.AccessToken, proto.RegisterNodeRequest{
		NodeID:    "node-a", // deliberately < 36 chars to verify 36-byte space/NUL padding!
		Name:      "NodeA",
		PublicKey: genNodePubKeyB64(t),
	}, &nodeA)
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", userB.AccessToken, proto.RegisterNodeRequest{
		Name:      "NodeB", // standard 36-char UUID
		PublicKey: genNodePubKeyB64(t),
	}, &nodeB)
	env.doJSON(http.MethodPost, "/api/v1/nodes/register", userRogue.AccessToken, proto.RegisterNodeRequest{
		Name:      "NodeC",
		PublicKey: genNodePubKeyB64(t),
	}, &nodeC)

	var sc proto.ShareCodeInfo
	env.doJSON(http.MethodPost, "/api/v1/shares", adminAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           nodeA.ID,
		AllowHostMetrics: true,
	}, &sc)
	var grant proto.ShareGrantInfo
	env.doJSON(http.MethodPost, "/api/v1/shares/redeem", userB.AccessToken, proto.RedeemShareRequest{Code: sc.Code}, &grant)

	dialRelay := func(tok, nid string) *websocket.Conn {
		c, _, err := env.wsDialer.Dial(fmt.Sprintf("%s/relay?token=%s&nodeId=%s", env.wsBase, tok, nid), nil)
		if err != nil {
			t.Fatalf("dial relay %s: %v", nid, err)
		}
		return c
	}

	relayA := dialRelay(adminAuth.AccessToken, nodeA.ID)
	defer relayA.Close()
	relayB := dialRelay(userB.AccessToken, nodeB.ID)
	defer relayB.Close()
	relayC := dialRelay(userRogue.AccessToken, nodeC.ID)
	defer relayC.Close()

	buildRelayFrame := func(destID string, padChar byte, payload []byte) []byte {
		frame := make([]byte, 36+len(payload))
		for i := 0; i < 36; i++ {
			frame[i] = padChar
		}
		copy(frame[:36], destID)
		copy(frame[36:], payload)
		return frame
	}

	// 1. Rogue NodeC tries sending a frame to NodeA -> MUST be dropped!
	if err := relayC.WriteMessage(websocket.BinaryMessage, buildRelayFrame(nodeA.ID, ' ', []byte("rogue-ciphertext"))); err != nil {
		t.Fatal(err)
	}

	// 2. Authorized NodeB sends NUL-padded frame to NodeA -> NodeA receives it with NodeB's 36-byte source ID!
	secretBtoA := []byte("encrypted-quic-initial-b-to-a")
	if err := relayB.WriteMessage(websocket.BinaryMessage, buildRelayFrame(nodeA.ID, 0x00, secretBtoA)); err != nil {
		t.Fatal(err)
	}

	_ = relayA.SetReadDeadline(time.Now().Add(3 * time.Second))
	mt, gotAtA, err := relayA.ReadMessage()
	if err != nil {
		t.Fatalf("relayA read failed: %v", err)
	}
	if mt != websocket.BinaryMessage || len(gotAtA) != 36+len(secretBtoA) {
		t.Fatalf("unexpected frame at relayA: mt=%d len=%d", mt, len(gotAtA))
	}
	fromAtA := strings.Trim(string(gotAtA[:36]), " \x00")
	if fromAtA != nodeB.ID || !bytes.Equal(gotAtA[36:], secretBtoA) {
		t.Fatalf("expected packet from %s (not rogue!), got from=%q payload=%q", nodeB.ID, fromAtA, string(gotAtA[36:]))
	}

	// 3. Authorized NodeA replies with space-padded frame to NodeB -> NodeB receives it!
	secretAtoB := []byte("encrypted-quic-handshake-a-to-b")
	if err := relayA.WriteMessage(websocket.BinaryMessage, buildRelayFrame(nodeB.ID, ' ', secretAtoB)); err != nil {
		t.Fatal(err)
	}

	_ = relayB.SetReadDeadline(time.Now().Add(3 * time.Second))
	mt, gotAtB, err := relayB.ReadMessage()
	if err != nil {
		t.Fatalf("relayB read failed: %v", err)
	}
	fromAtB := strings.Trim(string(gotAtB[:36]), " \x00")
	if mt != websocket.BinaryMessage || fromAtB != nodeA.ID || !bytes.Equal(gotAtB[36:], secretAtoB) {
		t.Fatalf("unexpected frame at relayB: from=%q payload=%q", fromAtB, string(gotAtB[36:]))
	}

	// 4. Verify DashboardStats reflects ActiveRelaySessions == 3 and RelayBytesForwarded == len(secretBtoA)+len(secretAtoB)
	var stats proto.DashboardStats
	env.doJSON(http.MethodGet, "/api/v1/admin/stats", adminAuth.AccessToken, nil, &stats)
	expectedBytes := int64(len(secretBtoA) + len(secretAtoB))
	if stats.ActiveRelaySessions != 3 || stats.RelayBytesForwarded != expectedBytes {
		t.Fatalf("expected ActiveRelaySessions=3 RelayBytesForwarded=%d, got %+v", expectedBytes, stats)
	}

	// 5. Revoke grant -> Relay auth cache MUST be invalidated immediately and subsequent packets MUST be blocked!
	if st := env.doJSON(http.MethodPost, "/api/v1/grants/"+grant.ID+"/revoke", adminAuth.AccessToken, nil, nil); st != http.StatusOK {
		t.Fatalf("revoke grant failed: %d", st)
	}

	if err := relayB.WriteMessage(websocket.BinaryMessage, buildRelayFrame(nodeA.ID, ' ', []byte("post-revoke-packet"))); err != nil {
		t.Fatal(err)
	}

	_ = relayA.SetReadDeadline(time.Now().Add(250 * time.Millisecond))
	if _, leaked, err := relayA.ReadMessage(); err == nil {
		t.Fatalf("SECURITY FAILURE: relay forwarded packet after grant revocation: %q", string(leaked))
	}

	// Confirm RelayBytesForwarded did NOT increase after revoke!
	env.doJSON(http.MethodGet, "/api/v1/admin/stats", adminAuth.AccessToken, nil, &stats)
	if stats.RelayBytesForwarded != expectedBytes {
		t.Fatalf("RelayBytesForwarded increased after revoke: got %d, want %d", stats.RelayBytesForwarded, expectedBytes)
	}
}

func TestServerKeyPersistenceAndBootstrapAdmin(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "persist.db")
	cfg := DefaultConfig()
	cfg.DBDriver = "sqlite"
	cfg.DBDSN = dbPath
	cfg.STUNPort1 = -1
	cfg.STUNPort2 = -1
	cfg.AdminUser = "rootadmin"
	cfg.AdminPass = "supersecret"

	srv1, err := New(cfg)
	if err != nil {
		t.Fatalf("New srv1: %v", err)
	}
	pub1 := append([]byte(nil), srv1.ServerPublicKey()...)
	_ = srv1.Close()

	// Re-open on same SQLite DB: ServerPublicKey must persist and bootstrap admin must exist
	srv2, err := New(cfg)
	if err != nil {
		t.Fatalf("New srv2: %v", err)
	}
	defer srv2.Close()

	if !bytes.Equal(pub1, srv2.ServerPublicKey()) {
		t.Fatalf("expected persistent Ed25519 ServerPublicKey across restarts")
	}

	var u UserModel
	if err := srv2.db.Where("username = ?", "rootadmin").First(&u).Error; err != nil {
		t.Fatalf("expected seeded rootadmin user: %v", err)
	}
	if u.Role != proto.RoleAdmin {
		t.Fatalf("expected rootadmin role 'admin', got %q", u.Role)
	}
}
