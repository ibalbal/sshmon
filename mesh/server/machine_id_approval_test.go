package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"sshmon/mesh/proto"
)

func newTestEnvWithServer(t *testing.T, srv *Server) *testEnv {
	t.Helper()
	ln := newPipeListener()
	httpSrv := &http.Server{Handler: srv.Handler()}
	go func() {
		_ = httpSrv.Serve(ln)
	}()
	httpCli := &http.Client{
		Transport: &http.Transport{DialContext: ln.DialContext},
		Timeout:   10 * time.Second,
	}
	wsDialer := &websocket.Dialer{
		NetDialContext:   ln.DialContext,
		HandshakeTimeout: 5 * time.Second,
	}
	t.Cleanup(func() {
		_ = httpSrv.Close()
		_ = ln.Close()
	})
	return &testEnv{
		t:        t,
		srv:      srv,
		httpSrv:  httpSrv,
		httpCli:  httpCli,
		wsDialer: wsDialer,
		baseURL:  "http://sshmon.local",
		wsBase:   "ws://sshmon.local",
	}
}

func TestDefaultConfig_RequireNodeApprovalEnv(t *testing.T) {
	t.Setenv("SSHMON_REQUIRE_NODE_APPROVAL", "")
	if DefaultConfig().RequireNodeApproval {
		t.Fatalf("expected DefaultConfig().RequireNodeApproval=false by default")
	}
	t.Setenv("SSHMON_REQUIRE_NODE_APPROVAL", "1")
	if !DefaultConfig().RequireNodeApproval {
		t.Fatalf("expected DefaultConfig().RequireNodeApproval=true when SSHMON_REQUIRE_NODE_APPROVAL=1")
	}
	t.Setenv("SSHMON_REQUIRE_NODE_APPROVAL", "0")
	if DefaultConfig().RequireNodeApproval {
		t.Fatalf("expected DefaultConfig().RequireNodeApproval=false when SSHMON_REQUIRE_NODE_APPROVAL=0")
	}
}

func mustSignedRegister(t *testing.T, req proto.RegisterNodeRequest, priv ed25519.PrivateKey) proto.RegisterNodeRequest {
	t.Helper()
	signed, err := proto.SignRegisterNodeRequest(req, time.Now().Unix(), priv)
	if err != nil {
		t.Fatalf("SignRegisterNodeRequest: %v", err)
	}
	return signed
}

func TestMachineID_DeduplicationLegacyCleanupCrossUserAndKeyRotation(t *testing.T) {
	env := newTestEnv(t)
	installTestTeamLicense(t, env.srv, 20)

	// Register Alice (admin) and Bob (user)
	var aliceAuth, bobAuth proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "alice",
		Password: "AlicePassword#2026",
	}, &aliceAuth); code != http.StatusOK {
		t.Fatalf("register alice: %d", code)
	}
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "bob",
		Password: "BobPassword#2026",
	}, &bobAuth); code != http.StatusOK {
		t.Fatalf("register bob: %d", code)
	}

	// Reject raw (non-hashed) machineId on wire!
	pub0, priv0, _ := ed25519.GenerateKey(rand.Reader)
	badReq := mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "node-bad-machine",
		MachineID: "550e8400-e29b-41d4-a716-446655440000",
		Name:      "Bad-Raw-UUID",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pub0),
	}, priv0)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, badReq, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for raw non-hashed machineId, got %d", code)
	}

	macMachineID := proto.HashMachineID("darwin", "APPLE-MAC-UUID-001")
	detMacNodeID := proto.DeterministicNodeIDFromMachineID(macMachineID)

	// 1. Seed legacy nodes for Alice (empty machine_id):
	//    - offline legacy Mac ghost ("Alice-MacBook.local") -> SHOULD be retired
	//    - online legacy Mac ("Alice-MacBook.lan") -> MUST NOT be retired while online
	//    - offline legacy Linux with same hostname -> MUST NOT be retired (different osType)
	//    - offline legacy iOS with generic hostname "iPhone" -> MUST NOT be retired
	pubGhost, privGhost, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "legacy-mac-offline-ghost",
		Name:      "Old Ghost Mac",
		Hostname:  "Alice-MacBook.local",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubGhost),
	}, privGhost), nil); code != http.StatusOK {
		t.Fatalf("register legacy ghost: %d", code)
	}

	pubOnline, privOnline, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "legacy-mac-online",
		Name:      "Online Legacy Mac",
		Hostname:  "Alice-MacBook.lan",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubOnline),
	}, privOnline), nil); code != http.StatusOK {
		t.Fatalf("register legacy online mac: %d", code)
	}

	pubLinux, privLinux, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "legacy-linux-box",
		Name:      "Linux Box",
		Hostname:  "alice-macbook",
		OSType:    "linux",
		PublicKey: base64.StdEncoding.EncodeToString(pubLinux),
	}, privLinux), nil); code != http.StatusOK {
		t.Fatalf("register legacy linux: %d", code)
	}

	pubGenericIOS, privGenericIOS, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "legacy-ios-generic",
		Name:      "Old iPhone",
		Hostname:  "iPhone",
		OSType:    "ios",
		PublicKey: base64.StdEncoding.EncodeToString(pubGenericIOS),
	}, privGenericIOS), nil); code != http.StatusOK {
		t.Fatalf("register legacy ios: %d", code)
	}

	// Bring legacy-mac-online actually online on /ws/signal so it is NOT treated as an offline ghost
	wsOnline, _, err := env.wsDialer.Dial(fmt.Sprintf("%s/ws/signal?nodeId=%s", env.wsBase, "legacy-mac-online"), http.Header{
		"Authorization": []string{"Bearer " + aliceAuth.AccessToken},
	})
	if err != nil {
		t.Fatalf("dial signal for legacy-mac-online: %v", err)
	}
	defer wsOnline.Close()
	// Drain initial peers_snapshot
	var initSnap proto.SignalEnvelope
	_ = wsOnline.SetReadDeadline(time.Now().Add(3 * time.Second))
	if err := wsOnline.ReadJSON(&initSnap); err != nil {
		t.Fatalf("read initial snapshot: %v", err)
	}

	// 2. Tightening #1 & #3: unsigned request MUST NOT backfill MachineID on a legacy node or retire ghosts!
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, proto.RegisterNodeRequest{
		NodeID:    "legacy-mac-offline-ghost",
		MachineID: macMachineID,
		Name:      "Unsigned Backfill Attempt",
		Hostname:  "Alice-MacBook.local",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubGhost),
	}, nil); code != http.StatusOK {
		t.Fatalf("unsigned re-register non-escalating: %d", code)
	}
	var ghostModel NodeModel
	if err := env.srv.db.First(&ghostModel, "id = ?", "legacy-mac-offline-ghost").Error; err != nil {
		t.Fatal(err)
	}
	if ghostModel.MachineID != "" {
		t.Fatalf("SECURITY FAILURE: unsigned request backfilled MachineID=%q on legacy node", ghostModel.MachineID)
	}

	// 3. Register Bob's node with the EXACT SAME macMachineID & hostname -> Cross-user isolation!
	bobPub, bobPriv, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", bobAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "bob-mac-node",
		MachineID: macMachineID,
		Name:      "Bob Mac",
		Hostname:  "Alice-MacBook.local",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(bobPub),
	}, bobPriv), nil); code != http.StatusOK {
		t.Fatalf("register bob node: %d", code)
	}

	// 4. Alice registers upgraded Mac (node-old-rand) with macMachineID + valid PoP:
	//    - Should retire Alice's offline legacy ghost ("legacy-mac-offline-ghost")
	//    - MUST preserve legacy-mac-online, legacy-linux-box, legacy-ios-generic, AND Bob's node!
	pubMac1, privMac1, _ := ed25519.GenerateKey(rand.Reader)
	var macNode1 proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "alice-mac-old-rand",
		MachineID: macMachineID,
		Name:      "Alice MacBook",
		Hostname:  "ALICE-MACBOOK.LAN",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubMac1),
	}, privMac1), &macNode1); code != http.StatusOK {
		t.Fatalf("register alice mac 1: %d", code)
	}

	// Verify legacy-mac-offline-ghost was retired while others survived
	if err := env.srv.db.First(&NodeModel{}, "id = ?", "legacy-mac-offline-ghost").Error; err == nil {
		t.Fatalf("expected offline legacy Mac ghost to be retired")
	}
	for _, mustExist := range []string{"legacy-mac-online", "legacy-linux-box", "legacy-ios-generic", "bob-mac-node", "alice-mac-old-rand"} {
		if err := env.srv.db.First(&NodeModel{}, "id = ?", mustExist).Error; err != nil {
			t.Fatalf("node %s should NOT have been retired: %v", mustExist, err)
		}
	}

	// Generic iOS hostname protection: Alice registering a new iPhone with hostname "iPhone" MUST NOT retire legacy-ios-generic!
	iosPub, iosPriv, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "alice-iphone-new",
		MachineID: proto.HashMachineID("ios", "IOS-UUID-001"),
		Name:      "Alice iPhone 16",
		Hostname:  "iPhone",
		OSType:    "ios",
		PublicKey: base64.StdEncoding.EncodeToString(iosPub),
	}, iosPriv), nil); code != http.StatusOK {
		t.Fatalf("register alice iphone: %d", code)
	}
	if err := env.srv.db.First(&NodeModel{}, "id = ?", "legacy-ios-generic").Error; err != nil {
		t.Fatalf("generic hostname iOS legacy node should NOT be auto-retired: %v", err)
	}

	// 5. Same-owner MachineID deduplication even when MaxNodes quota is ALREADY full!
	var aliceNodeCount int64
	_ = env.srv.db.Model(&NodeModel{}).Where("owner_user_id = ?", aliceAuth.User.ID).Count(&aliceNodeCount).Error
	_ = env.srv.db.Model(&UserModel{}).Where("id = ?", aliceAuth.User.ID).Update("max_nodes", int(aliceNodeCount)).Error

	pubMac2, privMac2, _ := ed25519.GenerateKey(rand.Reader)
	var macNode2 proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    detMacNodeID,
		MachineID: macMachineID,
		Name:      "Alice MacBook Rebuilt",
		Hostname:  "Alice-MacBook.local",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubMac2),
	}, privMac2), &macNode2); code != http.StatusOK {
		t.Fatalf("expected machineId dedup to replace alice-mac-old-rand without hitting MaxNodes quota, got %d", code)
	}
	if err := env.srv.db.First(&NodeModel{}, "id = ?", "alice-mac-old-rand").Error; err == nil {
		t.Fatalf("expected alice-mac-old-rand to be deduplicated by matching machineId")
	}
	if err := env.srv.db.First(&NodeModel{}, "id = ?", "bob-mac-node").Error; err != nil {
		t.Fatalf("SECURITY FAILURE: Bob's node with same machineId was touched!")
	}

	// Cross-user NodeID hijack with matching machineId MUST fail with 403!
	bobRoguePub, bobRoguePriv, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", bobAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    detMacNodeID,
		MachineID: macMachineID,
		Name:      "Hijacked Alice Mac",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(bobRoguePub),
	}, bobRoguePriv), nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on cross-user nodeId registration, got %d", code)
	}

	// 6. Verify MachineID is NEVER exposed in GET /api/v1/nodes JSON
	reqList, _ := http.NewRequest(http.MethodGet, env.baseURL+"/api/v1/nodes", nil)
	reqList.Header.Set("Authorization", "Bearer "+aliceAuth.AccessToken)
	respList, err := env.httpCli.Do(reqList)
	if err != nil {
		t.Fatal(err)
	}
	var rawBuf strings.Builder
	buf := make([]byte, 4096)
	for {
		n, rerr := respList.Body.Read(buf)
		if n > 0 {
			rawBuf.Write(buf[:n])
		}
		if rerr != nil {
			break
		}
	}
	_ = respList.Body.Close()
	if strings.Contains(rawBuf.String(), macMachineID) || strings.Contains(rawBuf.String(), "machineId") {
		t.Fatalf("PRIVACY/SECURITY FAILURE: machineId leaked in GET /api/v1/nodes response")
	}

	// 7. Owner Key Rotation on Clean Wipe + Zero-Trust Privilege Lock
	// First enable AllowHostPTY + AllowHostSSH on detMacNodeID via signed policy update
	signedPol, err := proto.SignNodeSelfPolicy(detMacNodeID, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), privMac2)
	if err != nil {
		t.Fatal(err)
	}
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+detMacNodeID+"/policy", aliceAuth.AccessToken, signedPol, nil); code != http.StatusOK {
		t.Fatalf("enable host PTY/SSH failed: %d", code)
	}

	// 7a. Key swap WITHOUT matching machineId -> 403 Forbidden!
	pubMac3, privMac3, _ := ed25519.GenerateKey(rand.Reader)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    detMacNodeID,
		MachineID: proto.HashMachineID("darwin", "WRONG-MAC-UUID"),
		Name:      "Wrong Machine Swap",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubMac3),
	}, privMac3), nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: key rotation with wrong machineId must return 403, got %d", code)
	}

	// 7b. Key rotation WITH matching machineId trying to set AllowHostPTY/AllowHostSSH/ActAsConnector -> 403 Forbidden!
	for _, tc := range []struct {
		name   string
		policy proto.NodeSelfPolicy
	}{
		{"AllowHostPTY", proto.NodeSelfPolicy{AllowHostPTY: true}},
		{"AllowHostSSH", proto.NodeSelfPolicy{AllowHostSSH: true, HostSSHPort: 22}},
		{"ActAsConnector", proto.NodeSelfPolicy{ActAsConnector: true}},
		{"SubnetLANAuto", proto.NodeSelfPolicy{SubnetPolicy: proto.SubnetPolicy{Mode: proto.SubnetLANAuto}}},
	} {
		rotBad := mustSignedRegister(t, proto.RegisterNodeRequest{
			NodeID:    detMacNodeID,
			MachineID: macMachineID,
			Name:      "Escalate On Rotate",
			OSType:    "darwin",
			PublicKey: base64.StdEncoding.EncodeToString(pubMac3),
			Policy:    tc.policy,
		}, privMac3)
		if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, rotBad, nil); code != http.StatusForbidden {
			t.Fatalf("SECURITY FAILURE (%s): expected 403 when setting privileged policy during key rotation, got %d", tc.name, code)
		}
	}

	// 7c. Clean-wipe key rotation WITH matching machineId + valid PoP + fail-closed default policy -> 200 OK!
	var rotated proto.NodeInfo
	rotOK := mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    detMacNodeID,
		MachineID: macMachineID,
		Name:      "Alice MacBook Fresh Wipe",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(pubMac3),
		Policy: proto.NodeSelfPolicy{
			AllowHostMetrics: true,
			AllowHostPTY:     false,
			AllowHostSSH:     false,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		},
	}, privMac3)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", aliceAuth.AccessToken, rotOK, &rotated); code != http.StatusOK {
		t.Fatalf("expected clean-wipe owner key rotation to succeed, got %d", code)
	}
	if rotated.PublicKey != base64.StdEncoding.EncodeToString(pubMac3) || !rotated.KeyVerified {
		t.Fatalf("expected rotated pubkey & keyVerified=true, got %+v", rotated)
	}
	if rotated.AllowHostPTY || rotated.AllowHostSSH || rotated.ActAsConnector {
		t.Fatalf("SECURITY FAILURE: privileged flags must reset to false after key rotation: %+v", rotated)
	}
}

func TestNodeApproval_DefaultAutoApproveAutoRecoveryAndOptInQuarantine(t *testing.T) {
	// Part A: Default server (RequireNodeApproval=false) -> auto-approve all authenticated owner devices
	// AND auto-recover existing PendingApproval=true nodes on PoP-verified reconnect!
	envDefault := newTestEnv(t)
	var auth proto.AuthResponse
	if code := envDefault.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "owner1",
		Password: "OwnerPassword#2026",
	}, &auth); code != http.StatusOK {
		t.Fatalf("register owner1: %d", code)
	}

	for i := 1; i <= 3; i++ {
		pub, priv, _ := ed25519.GenerateKey(rand.Reader)
		var n proto.NodeInfo
		reg := mustSignedRegister(t, proto.RegisterNodeRequest{
			NodeID:    fmt.Sprintf("node-auto-%d", i),
			MachineID: proto.HashMachineID("darwin", fmt.Sprintf("MAC-%d", i)),
			Name:      fmt.Sprintf("Device-%d", i),
			OSType:    "darwin",
			PublicKey: base64.StdEncoding.EncodeToString(pub),
		}, priv)
		if code := envDefault.doJSON(http.MethodPost, "/api/v1/nodes/register", auth.AccessToken, reg, &n); code != http.StatusOK {
			t.Fatalf("register node %d: %d", i, code)
		}
		if n.PendingApproval {
			t.Fatalf("expected default PendingApproval=false for device %d, got true", i)
		}
		if n.AllowHostPTY || n.AllowHostSSH || n.ActAsConnector {
			t.Fatalf("expected Zero-Trust defaults false on device %d: %+v", i, n)
		}
	}

	// Simulate legacy quarantined node in DB -> unsigned re-register must NOT auto-approve; PoP-verified re-register MUST auto-recover!
	qPub, qPriv, _ := ed25519.GenerateKey(rand.Reader)
	qNodeID := "legacy-quarantined-node"
	if code := envDefault.doJSON(http.MethodPost, "/api/v1/nodes/register", auth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    qNodeID,
		Name:      "Previously Quarantined",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(qPub),
	}, qPriv), nil); code != http.StatusOK {
		t.Fatalf("seed quarantined node: %d", code)
	}
	_ = envDefault.srv.db.Model(&NodeModel{}).Where("id = ?", qNodeID).Update("pending_approval", true).Error

	var afterUnsigned proto.NodeInfo
	if code := envDefault.doJSON(http.MethodPost, "/api/v1/nodes/register", auth.AccessToken, proto.RegisterNodeRequest{
		NodeID:    qNodeID,
		Name:      "Unsigned Reconnect",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(qPub),
	}, &afterUnsigned); code != http.StatusOK {
		t.Fatalf("unsigned reconnect: %d", code)
	}
	if !afterUnsigned.PendingApproval {
		t.Fatalf("unsigned reconnect should NOT auto-clear PendingApproval")
	}

	var afterPoP proto.NodeInfo
	if code := envDefault.doJSON(http.MethodPost, "/api/v1/nodes/register", auth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    qNodeID,
		Name:      "PoP Reconnect",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(qPub),
	}, qPriv), &afterPoP); code != http.StatusOK {
		t.Fatalf("PoP reconnect: %d", code)
	}
	if afterPoP.PendingApproval {
		t.Fatalf("expected PoP-verified reconnect with requireNodeApproval=false to auto-recover PendingApproval=false")
	}

	// Part B: Opt-in server-wide quarantine via Config.RequireNodeApproval=true (SSHMON_REQUIRE_NODE_APPROVAL=1)
	srvQuarantine, err := New(Config{
		DBDriver:            "sqlite",
		DBDSN:               ":memory:",
		STUNPort1:           -1,
		STUNPort2:           -1,
		UDPRelayPort:        -1,
		RequireNodeApproval: true,
	})
	if err != nil {
		t.Fatalf("new quarantine server: %v", err)
	}
	defer srvQuarantine.Close()
	envQ := newTestEnvWithServer(t, srvQuarantine)

	var qAuth proto.AuthResponse
	if code := envQ.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "corpuser",
		Password: "CorpPassword#2026",
	}, &qAuth); code != http.StatusOK {
		t.Fatalf("register corpuser: %d", code)
	}

	m1 := proto.HashMachineID("darwin", "CORP-MAC-1")
	m2 := proto.HashMachineID("darwin", "CORP-MAC-2")

	// Device 1 (first device) is auto-approved
	p1, k1, _ := ed25519.GenerateKey(rand.Reader)
	var d1 proto.NodeInfo
	if code := envQ.doJSON(http.MethodPost, "/api/v1/nodes/register", qAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "corp-mac-1-old",
		MachineID: m1,
		Name:      "Corp Mac 1",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p1),
	}, k1), &d1); code != http.StatusOK || d1.PendingApproval {
		t.Fatalf("expected first device auto-approved, code=%d node=%+v", code, d1)
	}

	// Device 2 (genuinely new machine) enters quarantine!
	p2, k2, _ := ed25519.GenerateKey(rand.Reader)
	var d2 proto.NodeInfo
	if code := envQ.doJSON(http.MethodPost, "/api/v1/nodes/register", qAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "corp-mac-2-old",
		MachineID: m2,
		Name:      "Corp Mac 2",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p2),
	}, k2), &d2); code != http.StatusOK || !d2.PendingApproval {
		t.Fatalf("expected second device quarantined under RequireNodeApproval=true, code=%d node=%+v", code, d2)
	}

	// Device 2 CANNOT bypass quarantine by re-registering a new nodeId with same machineId!
	p2b, k2b, _ := ed25519.GenerateKey(rand.Reader)
	var d2b proto.NodeInfo
	if code := envQ.doJSON(http.MethodPost, "/api/v1/nodes/register", qAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    "corp-mac-2-new",
		MachineID: m2,
		Name:      "Corp Mac 2 Reinstall",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p2b),
	}, k2b), &d2b); code != http.StatusOK || !d2b.PendingApproval {
		t.Fatalf("SECURITY FAILURE: unapproved machine bypassed quarantine on re-register: code=%d node=%+v", code, d2b)
	}

	// Device 1 (already approved) clean-wipes and replaces itself with same machineId -> stays approved!
	p1b, k1b, _ := ed25519.GenerateKey(rand.Reader)
	var d1b proto.NodeInfo
	if code := envQ.doJSON(http.MethodPost, "/api/v1/nodes/register", qAuth.AccessToken, mustSignedRegister(t, proto.RegisterNodeRequest{
		NodeID:    proto.DeterministicNodeIDFromMachineID(m1),
		MachineID: m1,
		Name:      "Corp Mac 1 Rebuilt",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p1b),
	}, k1b), &d1b); code != http.StatusOK || d1b.PendingApproval {
		t.Fatalf("expected replacement of already-approved same-machineId device to remain approved, code=%d node=%+v", code, d1b)
	}
}
