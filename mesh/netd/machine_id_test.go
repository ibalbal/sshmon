package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

func TestMachineID_HardwareLookupAndTestIsolation(t *testing.T) {
	if runtime.GOOS == "darwin" {
		raw := ReadHardwareMachineID()
		if raw == "" {
			t.Fatalf("expected non-empty IOPlatformUUID via IOKit on macOS")
		}
		h1 := proto.HashMachineID("darwin", raw)
		h2 := proto.HashMachineID("darwin", raw)
		if !proto.IsValidMachineIDHash(h1) || h1 != h2 {
			t.Fatalf("expected stable 64-char sha256 hex hash, got %q vs %q", h1, h2)
		}
		if strings.Contains(strings.ToLower(h1), strings.ToLower(raw)) {
			t.Fatalf("raw hardware UUID must never appear in hashed machineId")
		}
	}

	// Critical multi-daemon test isolation: under `go test`, two daemons on the same host
	// without explicit Config.MachineID or device_machine_id file must NOT collide.
	d1, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir()})
	if err != nil {
		t.Fatalf("new daemon 1: %v", err)
	}
	defer d1.Close()

	d2, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir()})
	if err != nil {
		t.Fatalf("new daemon 2: %v", err)
	}
	defer d2.Close()

	if d1.SelfMachineID() != "" || d2.SelfMachineID() != "" {
		t.Fatalf("expected empty machineID in default go test isolation, got d1=%q d2=%q", d1.SelfMachineID(), d2.SelfMachineID())
	}
	if d1.SelfNodeID() == d2.SelfNodeID() {
		t.Fatalf("expected distinct random nodeIDs for multi-daemon test isolation, both got %q", d1.SelfNodeID())
	}
}

func TestMachineID_DeterministicAcrossWipesAndDeviceFileNoDoubleHash(t *testing.T) {
	rawID := "TEST-MAC-UUID-99887766"
	wantHash := proto.HashMachineID(runtime.GOOS, rawID)
	wantNodeID := proto.DeterministicNodeIDFromMachineID(wantHash)

	dirA := t.TempDir()
	dA, err := NewDaemon(t.Context(), Config{StateDir: dirA, MachineID: rawID})
	if err != nil {
		t.Fatalf("new daemon A: %v", err)
	}
	pubA := dA.SelfPublicKeyBase64()
	nodeA := dA.SelfNodeID()
	machA := dA.SelfMachineID()
	_ = dA.Close()

	if machA != wantHash {
		t.Fatalf("machineID mismatch: got %q want %q", machA, wantHash)
	}
	if nodeA != wantNodeID {
		t.Fatalf("deterministic nodeID mismatch: got %q want %q", nodeA, wantNodeID)
	}

	// Simulate clean wipe (fresh state dir) with same hardware ID -> identical nodeId, fresh Ed25519 keypair.
	dirB := t.TempDir()
	dB, err := NewDaemon(t.Context(), Config{StateDir: dirB, MachineID: rawID})
	if err != nil {
		t.Fatalf("new daemon B: %v", err)
	}
	if dB.SelfNodeID() != wantNodeID || dB.SelfMachineID() != wantHash {
		t.Fatalf("clean wipe changed identity: node=%q machine=%q", dB.SelfNodeID(), dB.SelfMachineID())
	}
	if dB.SelfPublicKeyBase64() == pubA {
		t.Fatalf("expected fresh Ed25519 keypair after clean wipe")
	}
	_ = dB.Close()

	// Verify iOS-style <stateDir>/device_machine_id file handoff (single-hash, zero double-hash across restarts).
	iosDir := t.TempDir()
	if err := WriteDeviceMachineIDFile(iosDir, rawID); err != nil {
		t.Fatalf("WriteDeviceMachineIDFile: %v", err)
	}
	dFile1, err := NewDaemon(t.Context(), Config{StateDir: iosDir})
	if err != nil {
		t.Fatalf("new daemon file 1: %v", err)
	}
	if dFile1.SelfMachineID() != wantHash || dFile1.SelfNodeID() != wantNodeID {
		t.Fatalf("device_machine_id lookup mismatch: node=%q machine=%q wantNode=%q wantMachine=%q",
			dFile1.SelfNodeID(), dFile1.SelfMachineID(), wantNodeID, wantHash)
	}
	_ = dFile1.Close()

	// Restart in same stateDir -> exact same single-hashed machineId (no double-hashing).
	dFile2, err := NewDaemon(t.Context(), Config{StateDir: iosDir})
	if err != nil {
		t.Fatalf("new daemon file 2: %v", err)
	}
	if dFile2.SelfMachineID() != wantHash || dFile2.SelfNodeID() != wantNodeID {
		t.Fatalf("restart double-hashed or drifted identity: node=%q machine=%q", dFile2.SelfNodeID(), dFile2.SelfMachineID())
	}
	_ = dFile2.Close()

	// DisableHardwareMachineID ignores device_machine_id file.
	dDisabled, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), DisableHardwareMachineID: true})
	if err != nil {
		t.Fatalf("new daemon disabled: %v", err)
	}
	if dDisabled.SelfMachineID() != "" {
		t.Fatalf("expected empty machineID when DisableHardwareMachineID=true, got %q", dDisabled.SelfMachineID())
	}
	_ = dDisabled.Close()

	// Symlinked device_machine_id MUST be rejected.
	symDir := t.TempDir()
	target := filepath.Join(t.TempDir(), "secret")
	_ = os.WriteFile(target, []byte(rawID), 0o600)
	if err := os.Symlink(target, filepath.Join(symDir, deviceMachineIDFile)); err == nil {
		dSym, err := NewDaemon(t.Context(), Config{StateDir: symDir})
		if err != nil {
			t.Fatalf("new daemon symlink dir: %v", err)
		}
		if dSym.SelfMachineID() != "" {
			t.Fatalf("SECURITY FAILURE: symlinked device_machine_id must be rejected, got %q", dSym.SelfMachineID())
		}
		_ = dSym.Close()
	}

	// Pre-existing legacy identity.json keeps its existing random NodeID while still attaching MachineID.
	legacyDir := t.TempDir()
	legacyID, _, _, err := loadOrCreateIdentity(legacyDir)
	if err != nil {
		t.Fatalf("create legacy identity: %v", err)
	}
	if legacyID.NodeID == wantNodeID {
		t.Fatalf("unexpected collision with random legacy nodeId")
	}
	dLegacy, err := NewDaemon(t.Context(), Config{StateDir: legacyDir, MachineID: rawID})
	if err != nil {
		t.Fatalf("new daemon legacy: %v", err)
	}
	if dLegacy.SelfNodeID() != legacyID.NodeID {
		t.Fatalf("existing identity.json NodeID should be preserved: got %q want %q", dLegacy.SelfNodeID(), legacyID.NodeID)
	}
	if dLegacy.SelfMachineID() != wantHash {
		t.Fatalf("expected hardware machineID to still be resolved for existing identity: got %q want %q", dLegacy.SelfMachineID(), wantHash)
	}
	_ = dLegacy.Close()
}

type inMemRoundTripper struct {
	handler http.Handler
}

func (rt inMemRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.handler.ServeHTTP(rec, req)
	return rec.Result(), nil
}

func TestOpenPeerStream_SelfNodeErrorAndControlDeleteNode(t *testing.T) {
	var mu sync.Mutex
	var capturedReg proto.RegisterNodeRequest
	deletedIDs := make(map[string]bool)
	forbiddenID := "other-users-node"
	peerToDelete := uuid.NewString()
	peerToKeep := uuid.NewString()
	staleLocalPeer := uuid.NewString()

	peerPub1 := encodeBase64Std(make([]byte, 32))
	peerPub2 := encodeBase64Std(bytes.Repeat([]byte{2}, 32))

	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/nodes/register":
			var req proto.RegisterNodeRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			mu.Lock()
			capturedReg = req
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(proto.NodeInfo{
				ID:        req.NodeID,
				Name:      req.Name,
				PublicKey: req.PublicKey,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/nodes":
			mu.Lock()
			var list []proto.NodeInfo
			if !deletedIDs[peerToDelete] {
				list = append(list, proto.NodeInfo{
					ID:        peerToDelete,
					Name:      "Duplicate-Mac",
					PublicKey: peerPub1,
				})
			}
			list = append(list, proto.NodeInfo{
				ID:        peerToKeep,
				Name:      "Keep-Linux",
				PublicKey: peerPub2,
			})
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"nodes": list})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/shares":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"created":        []any{},
				"grantsGiven":    []any{},
				"grantsReceived": []any{},
			})
		case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/api/v1/nodes/"):
			id := strings.TrimPrefix(r.URL.Path, "/api/v1/nodes/")
			if id == forbiddenID {
				w.WriteHeader(http.StatusForbidden)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "forbidden"})
				return
			}
			mu.Lock()
			defer mu.Unlock()
			if id != peerToDelete {
				w.WriteHeader(http.StatusNotFound)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "node not found"})
				return
			}
			deletedIDs[id] = true
			_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})

	stateDir := t.TempDir()
	rawMachine := "LOCAL-MAC-CTRL-TEST"
	d, err := NewDaemon(t.Context(), Config{StateDir: stateDir, MachineID: rawMachine})
	if err != nil {
		t.Fatalf("new daemon: %v", err)
	}
	defer d.Close()
	d.SetHTTPClientForTest(&http.Client{Transport: inMemRoundTripper{handler: mockHandler}})

	// Seed logged-in session pointing at local test server
	d.stateMu.Lock()
	d.session = &persistedSession{
		LoggedIn:    true,
		ServerURL:   "http://127.0.0.1:8090",
		AccessToken: "test-token",
		ExpiresAt:   time.Now().Add(time.Hour).Unix(),
		User:        &proto.UserInfo{ID: "u1", Username: "alice"},
	}
	d.stateMu.Unlock()

	if err := d.syncWithServer(context.Background()); err != nil {
		t.Fatalf("syncWithServer: %v", err)
	}

	mu.Lock()
	gotMachineID := capturedReg.MachineID
	mu.Unlock()
	if want := proto.HashMachineID(runtime.GOOS, rawMachine); gotMachineID != want {
		t.Fatalf("syncWithServer did not transmit hashed machineId: got %q want %q", gotMachineID, want)
	}

	// 1. Self-node tunnel guard returns exact Chinese message
	_, _, selfErr := d.OpenPeerStream(context.Background(), d.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion})
	if selfErr == nil || selfErr.Error() != "无法通过组网隧道连接本机自身，请从其他设备连接本机" {
		t.Fatalf("expected Chinese self-node error, got: %v", selfErr)
	}

	handler := d.ControlHandler()

	// Self-node ping via control API also returns clear error
	pingRec := httptest.NewRecorder()
	pingReq := controlTestRequest(http.MethodPost, "/v1/peers/ping", strings.NewReader(`{"nodeId":"`+d.SelfNodeID()+`"}`))
	handler.ServeHTTP(pingRec, pingReq)
	if pingRec.Code != http.StatusBadRequest || !strings.Contains(pingRec.Body.String(), "无法通过组网隧道连接本机自身") {
		t.Fatalf("expected 400 self-node ping error, got %d %s", pingRec.Code, pingRec.Body.String())
	}

	// Mark peerToDelete with a simulated keyConflict to verify delete clears peers, knownPeerKeys, and peerKeyConflict
	d.stateMu.Lock()
	d.peerKeyConflict[peerToDelete] = true
	d.peers[staleLocalPeer] = proto.NodeInfo{ID: staleLocalPeer, Name: "Stale-Ghost", PublicKey: peerPub1}
	d.knownPeerKeys[staleLocalPeer] = peerPub1
	d.stateMu.Unlock()

	// 2. Deleting selfNodeId is rejected with 400
	delSelfRec := httptest.NewRecorder()
	handler.ServeHTTP(delSelfRec, controlTestRequest(http.MethodPost, "/v1/nodes/delete", strings.NewReader(`{"nodeId":"`+d.SelfNodeID()+`"}`)))
	if delSelfRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 deleting self node, got %d %s", delSelfRec.Code, delSelfRec.Body.String())
	}

	// 3. Deleting another user's node propagates 403
	delForbRec := httptest.NewRecorder()
	handler.ServeHTTP(delForbRec, controlTestRequest(http.MethodPost, "/v1/nodes/delete", strings.NewReader(`{"nodeId":"`+forbiddenID+`"}`)))
	if delForbRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 deleting forbidden node, got %d %s", delForbRec.Code, delForbRec.Body.String())
	}

	// 4. Deleting owned duplicate peer calls DELETE /api/v1/nodes/{id}, clears local peers + known_peers.json + conflict, returns updated DaemonStatus
	delRec := httptest.NewRecorder()
	handler.ServeHTTP(delRec, controlTestRequest(http.MethodPost, "/v1/nodes/delete", strings.NewReader(`{"nodeId":"`+peerToDelete+`"}`)))
	if delRec.Code != http.StatusOK {
		t.Fatalf("expected 200 deleting owned peer, got %d %s", delRec.Code, delRec.Body.String())
	}
	var updatedStatus proto.DaemonStatus
	if err := json.Unmarshal(delRec.Body.Bytes(), &updatedStatus); err != nil {
		t.Fatalf("unmarshal updated DaemonStatus: %v", err)
	}
	for _, p := range updatedStatus.Peers {
		if p.Node.ID == peerToDelete {
			t.Fatalf("deleted peer %s still present in returned DaemonStatus", peerToDelete)
		}
	}
	d.stateMu.RLock()
	_, stillPeer := d.peers[peerToDelete]
	_, stillPin := d.knownPeerKeys[peerToDelete]
	stillConflict := d.peerKeyConflict[peerToDelete]
	d.stateMu.RUnlock()
	if stillPeer || stillPin || stillConflict {
		t.Fatalf("expected full local cleanup after delete: peer=%v pin=%v conflict=%v", stillPeer, stillPin, stillConflict)
	}
	persistedPins := loadKnownPeerKeys(stateDir)
	if _, exists := persistedPins[peerToDelete]; exists {
		t.Fatalf("deleted peer %s still persisted in known_peers.json", peerToDelete)
	}

	// 5. Deleting a stale local peer already gone on server (404) cleans local cache and returns 200
	delStaleRec := httptest.NewRecorder()
	handler.ServeHTTP(delStaleRec, controlTestRequest(http.MethodPost, "/v1/nodes/delete", strings.NewReader(`{"nodeId":"`+staleLocalPeer+`"}`)))
	if delStaleRec.Code != http.StatusOK {
		t.Fatalf("expected 200 cleaning stale local peer already 404 on server, got %d %s", delStaleRec.Code, delStaleRec.Body.String())
	}

	// 6. Deleting an unknown ID not on server and not locally returns 404
	delMissRec := httptest.NewRecorder()
	handler.ServeHTTP(delMissRec, controlTestRequest(http.MethodPost, "/v1/nodes/delete", strings.NewReader(`{"nodeId":"non-existent-id"}`)))
	if delMissRec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown node delete, got %d %s", delMissRec.Code, delMissRec.Body.String())
	}
}

func TestSignalLoopAutoReregistersOn404AndRefreshesExpiredToken(t *testing.T) {
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	var (
		mu             sync.Mutex
		registeredNode bool
		registerCount  int
		refreshCount   int
		ws404Count     int
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/auth/refresh":
			mu.Lock()
			refreshCount++
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(proto.AuthResponse{
				AccessToken:  "fresh-token",
				RefreshToken: "fresh-refresh",
				ExpiresAt:    time.Now().Add(time.Hour).Unix(),
				User:         proto.UserInfo{ID: "u1", Username: "alice"},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/nodes/register":
			if r.Header.Get("Authorization") != "Bearer fresh-token" {
				w.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "token expired"})
				return
			}
			var req proto.RegisterNodeRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			mu.Lock()
			registeredNode = true
			registerCount++
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(proto.NodeInfo{
				ID:               req.NodeID,
				Name:             req.Name,
				PublicKey:        req.PublicKey,
				AllowHostMetrics: true,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/nodes":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"nodes": []proto.NodeInfo{}})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/shares":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"created": []any{}, "grantsGiven": []any{}, "grantsReceived": []any{}})
		case r.URL.Path == "/ws/signal":
			if r.Header.Get("Authorization") != "Bearer fresh-token" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			mu.Lock()
			isReg := registeredNode
			if !isReg {
				ws404Count++
			}
			mu.Unlock()
			if !isReg {
				w.WriteHeader(http.StatusNotFound)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "node not found"})
				return
			}
			ws, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer ws.Close()
			for {
				if _, _, err := ws.ReadMessage(); err != nil {
					return
				}
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), MachineID: "RECOVER-404-MAC"})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	d.SetHTTPClientForTest(srv.Client())
	d.stateMu.Lock()
	d.session = &persistedSession{
		LoggedIn:     true,
		ServerURL:    srv.URL,
		AccessToken:  "stale-token",
		RefreshToken: "old-refresh",
		ExpiresAt:    time.Now().Add(time.Hour).Unix(),
		User:         &proto.UserInfo{ID: "u1", Username: "alice"},
	}
	d.stateMu.Unlock()

	// Start signaling loop directly while server does not have the node AND token is stale:
	// expects 401 -> refresh -> 404 -> syncWithServer (re-register) -> immediate /ws/signal connect!
	d.ensureSignalLoop()

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if d.BuildStatus().SignalConnected {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !d.BuildStatus().SignalConnected {
		t.Fatalf("expected signal loop to auto-recover from 401 + 404 via refresh & re-register")
	}

	mu.Lock()
	gotReg, gotRef, got404 := registerCount, refreshCount, ws404Count
	mu.Unlock()
	if gotRef == 0 || got404 == 0 || gotReg == 0 {
		t.Fatalf("expected refresh>=1, ws404>=1, register>=1; got refresh=%d ws404=%d register=%d", gotRef, got404, gotReg)
	}
}
