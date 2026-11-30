package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestHostSSHPolicyZeroTrustSharesAndProjection(t *testing.T) {
	env := newTestEnv(t)

	var ownerAuth proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "macowner",
		Password: "OwnerPassword#2026",
	}, &ownerAuth); code != http.StatusOK {
		t.Fatalf("register owner: %d", code)
	}

	var granteeAuth proto.AuthResponse
	if code := env.doJSON(http.MethodPost, "/api/v1/auth/register", "", proto.AuthRequest{
		Username: "iphoneuser",
		Password: "GranteePassword#2026",
	}, &granteeAuth); code != http.StatusOK {
		t.Fatalf("register grantee: %d", code)
	}

	// Register verified Mac node with default AllowHostSSH=false
	macPub, macPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	nowUnix := time.Now().Unix()
	initPol, err := proto.SignNodeSelfPolicy("node-mas-mac", proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		AllowHostSSH:     false,
		HostSSHPort:      22,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, nowUnix, macPriv)
	if err != nil {
		t.Fatal(err)
	}
	regReq, err := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "node-mas-mac",
		Name:      "MAS-MacBook",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(macPub),
		Policy:    initPol,
	}, nowUnix, macPriv)
	if err != nil {
		t.Fatal(err)
	}

	var macNode proto.NodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, regReq, &macNode); code != http.StatusOK {
		t.Fatalf("register mac node: %d", code)
	}
	if macNode.AllowHostSSH || macNode.HostSSHUser != "" {
		t.Fatalf("expected default AllowHostSSH=false and empty HostSSHUser, got %+v", macNode)
	}

	// Register grantee node so grant tickets include its public key
	bobPub, bobPriv, _ := ed25519.GenerateKey(rand.Reader)
	bobReg, _ := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "node-bob-iphone",
		Name:      "Bob-iPhone",
		OSType:    "ios",
		PublicKey: base64.StdEncoding.EncodeToString(bobPub),
	}, nowUnix, bobPriv)
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", granteeAuth.AccessToken, bobReg, nil); code != http.StatusOK {
		t.Fatalf("register bob node: %d", code)
	}

	// 1. Unsigned remote escalation of AllowHostSSH=true via PUT /policy MUST fail with 403!
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      22,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on unsigned AllowHostSSH escalation, got %d", code)
	}

	// 2. Unsigned re-register attempting AllowHostSSH=true on KeyVerified node MUST fail with 403!
	if code := env.doJSON(http.MethodPost, "/api/v1/nodes/register", ownerAuth.AccessToken, proto.RegisterNodeRequest{
		NodeID:    macNode.ID,
		Name:      "MAS-MacBook",
		PublicKey: base64.StdEncoding.EncodeToString(macPub),
		Policy: proto.NodeSelfPolicy{
			AllowHostMetrics: true,
			AllowHostSSH:     true,
			HostSSHPort:      22,
		},
	}, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on unsigned register AllowHostSSH escalation, got %d", code)
	}

	// 3. Invalid HostSSHPort rejected with HTTP 400 across policy, register, and share endpoints.
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostSSH: true,
		HostSSHPort:  70000,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid hostSSHPort on policy, got %d", code)
	}
	if code := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:       macNode.ID,
		AllowHostSSH: true,
		HostSSHPort:  -1,
	}, nil); code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid hostSSHPort on share, got %d", code)
	}

	// 4. Signed local policy enabling AllowHostSSH=true on port 2222 with sanitized HostSSHUser succeeds.
	signedEnable, err := proto.SignNodeSelfPolicy(macNode.ID, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
		HostSSHUser:      "alice_mac",
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), macPriv)
	if err != nil {
		t.Fatal(err)
	}
	var afterEnable proto.NodeInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, signedEnable, &afterEnable); code != http.StatusOK {
		t.Fatalf("expected signed AllowHostSSH enable to succeed, got %d", code)
	}
	if !afterEnable.AllowHostSSH || afterEnable.HostSSHPort != 2222 || afterEnable.HostSSHUser != "alice_mac" {
		t.Fatalf("unexpected node after signed enable: %+v", afterEnable)
	}

	// 5. Malicious HostSSHUser is sanitized away to "".
	signedBadUser, _ := proto.SignNodeSelfPolicy(macNode.ID, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
		HostSSHUser:      "-oProxyCommand=evil",
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), macPriv)
	var afterBadUser proto.NodeInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, signedBadUser, &afterBadUser); code != http.StatusOK {
		t.Fatalf("policy update failed: %d", code)
	}
	if afterBadUser.HostSSHUser == "-oProxyCommand=evil" {
		t.Fatalf("SECURITY FAILURE: malicious hostSSHUser was not sanitized: %q", afterBadUser.HostSSHUser)
	}

	// 6. Unsigned remote port mutation (2222 -> 6379) while enabled OR while disabling MUST fail with 403!
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      6379,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on unsigned port change while enabled, got %d", code)
	}
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     false,
		HostSSHPort:      6379,
	}, nil); code != http.StatusForbidden {
		t.Fatalf("SECURITY FAILURE: expected 403 on unsigned port poisoning while disabling, got %d", code)
	}

	// 7. Unsigned remote emergency kill-switch (AllowHostSSH: true -> false, HostSSHPort: 0) succeeds and preserves port 2222!
	var afterKillSwitch proto.NodeInfo
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     false,
		HostSSHPort:      0,
	}, &afterKillSwitch); code != http.StatusOK {
		t.Fatalf("expected unsigned emergency kill-switch to succeed, got %d", code)
	}
	if afterKillSwitch.AllowHostSSH || afterKillSwitch.HostSSHUser != "" || afterKillSwitch.HostSSHPort != 2222 {
		t.Fatalf("expected AllowHostSSH=false, empty user, preserved port 2222; got %+v", afterKillSwitch)
	}

	// Re-enable AllowHostSSH=true on port 2222 for share projection tests.
	signedEnable2, _ := proto.SignNodeSelfPolicy(macNode.ID, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
		HostSSHUser:      "alice_mac",
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}, time.Now().Unix(), macPriv)
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, signedEnable2, nil); code != http.StatusOK {
		t.Fatalf("re-enable AllowHostSSH: %d", code)
	}

	// 8. Share code WITHOUT AllowHostSSH -> grantee does not see AllowHostSSH or HostSSHUser.
	var shareNoSSH proto.ShareCodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           macNode.ID,
		Note:             "metrics-only",
		AllowHostMetrics: true,
		AllowHostSSH:     false,
	}, &shareNoSSH); code != http.StatusOK {
		t.Fatalf("create metrics-only share: %d", code)
	}
	if shareNoSSH.AllowHostSSH || shareNoSSH.HostSSHPort != 0 {
		t.Fatalf("unexpected shareNoSSH fields: %+v", shareNoSSH)
	}
	var grantNoSSH proto.ShareGrantInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: shareNoSSH.Code,
	}, &grantNoSSH); code != http.StatusOK {
		t.Fatalf("redeem metrics-only share: %d", code)
	}
	if grantNoSSH.AllowHostSSH {
		t.Fatalf("expected grantNoSSH.AllowHostSSH=false, got %+v", grantNoSSH)
	}
	var bobNodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if code := env.doJSON(http.MethodGet, "/api/v1/nodes", granteeAuth.AccessToken, nil, &bobNodesResp); code != http.StatusOK {
		t.Fatalf("bob list nodes: %d", code)
	}
	for _, n := range bobNodesResp.Nodes {
		if n.ID == macNode.ID && (n.AllowHostSSH || n.HostSSHPort != 0 || n.HostSSHUser != "") {
			t.Fatalf("SECURITY FAILURE: grantee without AllowHostSSH saw HostSSH metadata: %+v", n)
		}
	}
	// Revoke first share before creating HostSSH share
	if code := env.doJSON(http.MethodPost, "/api/v1/shares/"+shareNoSSH.ID+"/revoke", ownerAuth.AccessToken, map[string]any{}, nil); code != http.StatusOK {
		t.Fatalf("revoke first share: %d", code)
	}

	// 9. Share code WITH AllowHostSSH=true (follow node port) -> grantee sees AllowHostSSH=true, port=2222, user="alice_mac", and signed ticket has AllowHostSSH=true.
	var shareWithSSH proto.ShareCodeInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/shares", ownerAuth.AccessToken, proto.CreateShareRequest{
		NodeID:           macNode.ID,
		Note:             "host-ssh-access",
		AllowHostMetrics: true,
		AllowHostSSH:     true,
	}, &shareWithSSH); code != http.StatusOK {
		t.Fatalf("create host-ssh share: %d", code)
	}
	if !shareWithSSH.AllowHostSSH || shareWithSSH.HostSSHPort != 2222 {
		t.Fatalf("expected shareWithSSH AllowHostSSH=true port=2222, got %+v", shareWithSSH)
	}
	var grantWithSSH proto.ShareGrantInfo
	if code := env.doJSON(http.MethodPost, "/api/v1/shares/redeem", granteeAuth.AccessToken, proto.RedeemShareRequest{
		Code: shareWithSSH.Code,
	}, &grantWithSSH); code != http.StatusOK {
		t.Fatalf("redeem host-ssh share: %d", code)
	}
	if !grantWithSSH.AllowHostSSH || grantWithSSH.HostSSHPort != 2222 || grantWithSSH.GrantTicket == "" {
		t.Fatalf("unexpected grantWithSSH: %+v", grantWithSSH)
	}
	srvPub, err := base64.StdEncoding.DecodeString(ownerAuth.ServerPublicKey)
	if err != nil {
		t.Fatal(err)
	}
	ticketPayload, err := proto.VerifyGrantTicket(grantWithSSH.GrantTicket, ed25519.PublicKey(srvPub), time.Now())
	if err != nil || !ticketPayload.AllowHostSSH || ticketPayload.HostSSHPort != 0 {
		t.Fatalf("unexpected grant ticket payload: %+v err=%v", ticketPayload, err)
	}

	bobNodesResp.Nodes = nil
	if code := env.doJSON(http.MethodGet, "/api/v1/nodes", granteeAuth.AccessToken, nil, &bobNodesResp); code != http.StatusOK {
		t.Fatalf("bob list nodes: %d", code)
	}
	foundShared := false
	for _, n := range bobNodesResp.Nodes {
		if n.ID == macNode.ID {
			foundShared = true
			if !n.AllowHostSSH || n.HostSSHPort != 2222 || n.HostSSHUser != "alice_mac" {
				t.Fatalf("expected shared node HostSSH projection (true, 2222, alice_mac), got %+v", n)
			}
		}
	}
	if !foundShared {
		t.Fatal("expected macNode in grantee's node list")
	}

	// 10. When owner disables AllowHostSSH on node, grantee's projected NodeInfo immediately drops AllowHostSSH, HostSSHPort, and HostSSHUser!
	if code := env.doJSON(http.MethodPut, "/api/v1/nodes/"+macNode.ID+"/policy", ownerAuth.AccessToken, proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     false,
	}, nil); code != http.StatusOK {
		t.Fatalf("disable host SSH: %d", code)
	}
	bobNodesResp.Nodes = nil
	if code := env.doJSON(http.MethodGet, "/api/v1/nodes", granteeAuth.AccessToken, nil, &bobNodesResp); code != http.StatusOK {
		t.Fatalf("bob list nodes after disable: %d", code)
	}
	for _, n := range bobNodesResp.Nodes {
		if n.ID == macNode.ID && (n.AllowHostSSH || n.HostSSHPort != 0 || n.HostSSHUser != "") {
			t.Fatalf("expected Dual-ACL projection to hide HostSSH when target disabled it, got %+v", n)
		}
	}
}
