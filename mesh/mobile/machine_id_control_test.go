package mobile

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime"
	"testing"
	"time"

	"sshmon/mesh/proto"
	"sshmon/mesh/server"
)

func TestMobileBridge_SetDeviceMachineIDAndNodeApproveDeleteControl(t *testing.T) {
	srv, err := server.New(server.Config{
		DBDriver:            "sqlite",
		DBDSN:               ":memory:",
		STUNPort1:           -1,
		STUNPort2:           -1,
		UDPRelayPort:        -1,
		RequireNodeApproval: true,
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	defer srv.Close()
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	stateDir := t.TempDir()
	mgr := &BridgeManager{}
	if err := mgr.Init(stateDir); err != nil {
		t.Fatalf("Init: %v", err)
	}

	rawIOSID := "IOS-KEYCHAIN-STABLE-UUID-42"
	wantHash := proto.HashMachineID(runtime.GOOS, rawIOSID)
	wantNodeID := proto.DeterministicNodeIDFromMachineID(wantHash)

	setRaw := mgr.MeshCall(`{"action":"setDeviceMachineId","machineId":"` + rawIOSID + `"}`)
	var setResp struct {
		OK                  bool   `json:"ok"`
		MachineIDHash       string `json:"machineIdHash"`
		DeterministicNodeID string `json:"deterministicNodeId"`
		Error               string `json:"error"`
	}
	if err := json.Unmarshal([]byte(setRaw), &setResp); err != nil || !setResp.OK {
		t.Fatalf("setDeviceMachineId failed: raw=%s err=%v", setRaw, err)
	}
	if setResp.MachineIDHash != wantHash || setResp.DeterministicNodeID != wantNodeID {
		t.Fatalf("unexpected setDeviceMachineId response: %+v", setResp)
	}

	// Register user & login through BridgeManager -> daemon derives exact deterministic NodeID & MachineID
	regRaw := mgr.MeshCall(`{"action":"register","serverUrl":"` + ts.URL + `","username":"mobileowner","password":"MobilePassword#2026","deviceName":"My iPhone"}`)
	var regResp struct {
		OK     bool               `json:"ok"`
		Bundle *AuthSessionBundle `json:"bundle"`
		Error  string             `json:"error"`
	}
	if err := json.Unmarshal([]byte(regRaw), &regResp); err != nil || !regResp.OK || regResp.Bundle == nil {
		t.Fatalf("register via bridge failed: raw=%s err=%v", regRaw, err)
	}
	if regResp.Bundle.Status.SelfNodeID != wantNodeID {
		t.Fatalf("expected deterministic nodeId %q, got %q", wantNodeID, regResp.Bundle.Status.SelfNodeID)
	}

	// Wait briefly for daemon background syncWithServer to register mobile node as device #1
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/nodes", nil)
		req.Header.Set("Authorization", "Bearer "+regResp.Bundle.AccessToken)
		resp, err := http.DefaultClient.Do(req)
		if err == nil {
			var nr struct {
				Nodes []proto.NodeInfo `json:"nodes"`
			}
			_ = json.NewDecoder(resp.Body).Decode(&nr)
			_ = resp.Body.Close()
			if len(nr.Nodes) >= 1 {
				break
			}
		}
		time.Sleep(50 * time.Millisecond)
	}

	// Register a second device directly on server -> under RequireNodeApproval=true it starts quarantined
	p2, k2, _ := ed25519.GenerateKey(rand.Reader)
	peerReg, _ := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "peer-quarantined-mac",
		MachineID: proto.HashMachineID("darwin", "SECOND-MAC-UUID"),
		Name:      "Second Mac",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p2),
	}, time.Now().Unix(), k2)
	bodyBytes, _ := json.Marshal(peerReg)
	peerHTTPReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/nodes/register", bytes.NewReader(bodyBytes))
	peerHTTPReq.Header.Set("Authorization", "Bearer "+regResp.Bundle.AccessToken)
	peerHTTPReq.Header.Set("Content-Type", "application/json")
	peerHTTPResp, err := http.DefaultClient.Do(peerHTTPReq)
	if err != nil {
		t.Fatal(err)
	}
	var peerNode proto.NodeInfo
	_ = json.NewDecoder(peerHTTPResp.Body).Decode(&peerNode)
	_ = peerHTTPResp.Body.Close()
	if !peerNode.PendingApproval {
		t.Fatalf("expected peer-quarantined-mac to start with PendingApproval=true")
	}

	// Refresh peers via mobile engine -> should see peer-quarantined-mac
	eng, _ := mgr.getEngine()
	st, err := eng.RefreshPeers(context.Background())
	if err != nil {
		t.Fatalf("RefreshPeers: %v", err)
	}
	foundPending := false
	for _, p := range st.Peers {
		if p.Node.ID == "peer-quarantined-mac" && p.Node.PendingApproval {
			foundPending = true
		}
	}
	if !foundPending {
		t.Fatalf("expected peer-quarantined-mac with PendingApproval=true in mobile status: %+v", st.Peers)
	}

	// Approve peer via meshControl POST /v1/nodes/approve
	approveRaw := mgr.MeshCall(`{"action":"meshControl","method":"POST","path":"/v1/nodes/approve","body":{"nodeId":"peer-quarantined-mac","approved":true}}`)
	var ctrlResp struct {
		OK         bool               `json:"ok"`
		StatusCode int                `json:"statusCode"`
		Body       proto.DaemonStatus `json:"body"`
		Error      string             `json:"error"`
	}
	if err := json.Unmarshal([]byte(approveRaw), &ctrlResp); err != nil || !ctrlResp.OK || ctrlResp.StatusCode != 200 {
		t.Fatalf("meshControl approve failed: raw=%s err=%v", approveRaw, err)
	}
	foundApproved := false
	for _, p := range ctrlResp.Body.Peers {
		if p.Node.ID == "peer-quarantined-mac" && !p.Node.PendingApproval {
			foundApproved = true
		}
	}
	if !foundApproved {
		t.Fatalf("expected peer-quarantined-mac to be approved in response status: %+v", ctrlResp.Body.Peers)
	}

	// Delete peer via meshControl POST /v1/nodes/delete
	delRaw := mgr.MeshCall(`{"action":"meshControl","method":"POST","path":"/v1/nodes/delete","body":{"nodeId":"peer-quarantined-mac"}}`)
	var delResp struct {
		OK         bool               `json:"ok"`
		StatusCode int                `json:"statusCode"`
		Body       proto.DaemonStatus `json:"body"`
		Error      string             `json:"error"`
	}
	if err := json.Unmarshal([]byte(delRaw), &delResp); err != nil || !delResp.OK || delResp.StatusCode != 200 {
		t.Fatalf("meshControl delete failed: raw=%s err=%v", delRaw, err)
	}
	for _, p := range delResp.Body.Peers {
		if p.Node.ID == "peer-quarantined-mac" {
			t.Fatalf("deleted peer still present in meshControl delete status")
		}
	}

	// Re-verify RefreshPeers also prunes peers deleted out-of-band
	p3, k3, _ := ed25519.GenerateKey(rand.Reader)
	peer3Reg, _ := proto.SignRegisterNodeRequest(proto.RegisterNodeRequest{
		NodeID:    "peer-oob-delete",
		Name:      "OOB Mac",
		OSType:    "darwin",
		PublicKey: base64.StdEncoding.EncodeToString(p3),
	}, time.Now().Unix(), k3)
	b3, _ := json.Marshal(peer3Reg)
	req3, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/nodes/register", bytes.NewReader(b3))
	req3.Header.Set("Authorization", "Bearer "+regResp.Bundle.AccessToken)
	req3.Header.Set("Content-Type", "application/json")
	r3, _ := http.DefaultClient.Do(req3)
	_ = r3.Body.Close()

	st2, err := eng.RefreshPeers(context.Background())
	if err != nil {
		t.Fatalf("RefreshPeers 2: %v", err)
	}
	sawOOB := false
	for _, p := range st2.Peers {
		if p.Node.ID == "peer-oob-delete" {
			sawOOB = true
		}
	}
	if !sawOOB {
		t.Fatalf("expected peer-oob-delete in mobile peers before OOB delete")
	}

	// Delete out-of-band directly on server
	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/v1/nodes/peer-oob-delete", nil)
	delReq.Header.Set("Authorization", "Bearer "+regResp.Bundle.AccessToken)
	delHTTPResp, _ := http.DefaultClient.Do(delReq)
	_ = delHTTPResp.Body.Close()

	st3, err := eng.RefreshPeers(context.Background())
	if err != nil {
		t.Fatalf("RefreshPeers 3: %v", err)
	}
	for _, p := range st3.Peers {
		if p.Node.ID == "peer-oob-delete" {
			t.Fatalf("RefreshPeers did not prune peer-oob-delete deleted out-of-band on server")
		}
	}

	// Cleanup
	_, _ = eng.Logout()
}
