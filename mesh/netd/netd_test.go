package netd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"

	"github.com/gorilla/websocket"
	"github.com/pkg/sftp"
)

func shortTempDir(t *testing.T, prefix string) string {
	t.Helper()
	dir, err := os.MkdirTemp(testkit.ShortTestBaseDir(), prefix)
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() {
		_ = os.RemoveAll(dir)
	})
	return dir
}

func startMockSTUNServer(t *testing.T, responder func(src *net.UDPAddr) netip.AddrPort) string {
	t.Helper()
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock stun: %v", err)
	}
	t.Cleanup(func() {
		_ = conn.Close()
	})

	go func() {
		buf := make([]byte, 1500)
		for {
			n, src, err := conn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			if n < 20 {
				continue
			}
			var txID [12]byte
			copy(txID[:], buf[8:20])
			mapped := responder(src)
			resp := BuildSTUNBindingResponse(txID, mapped)
			_, _ = conn.WriteToUDP(resp, src)
		}
	}()
	return conn.LocalAddr().String()
}

func TestDualPortSTUNClassification(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ms, err := NewMagicSock(0, "node-stun-test", pub, priv, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ms.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. Easy Cone: same mapped IP:port on both STUN ports
	stunCone1 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:42000")
	})
	stunCone2 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:42000")
	})
	nat, cands, _ := ms.ProbeNAT(ctx, stunCone1, stunCone2)
	if nat != proto.NATEasyCone {
		t.Fatalf("expected NATEasyCone, got %s", nat)
	}
	foundStun4 := false
	for _, c := range cands {
		if c.Kind == "stun4" && c.Addr == "198.51.100.10:42000" && c.Stride == 0 {
			foundStun4 = true
		}
	}
	if !foundStun4 {
		t.Fatalf("expected stun4 candidate 198.51.100.10:42000 in %+v", cands)
	}

	// 2. Sequential Symmetric: small constant port delta 1..8
	stunSeq1 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:42000")
	})
	stunSeq2 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:42003")
	})
	nat, cands, _ = ms.ProbeNAT(ctx, stunSeq1, stunSeq2)
	if nat != proto.NATSequentialSymmetric {
		t.Fatalf("expected NATSequentialSymmetric, got %s", nat)
	}
	foundStride := false
	for _, c := range cands {
		if c.Kind == "stun4" && c.Addr == "198.51.100.10:42003" && c.Stride == 3 {
			foundStride = true
		}
	}
	if !foundStride {
		t.Fatalf("expected stun4 candidate with stride=3 in %+v", cands)
	}

	// 3. Hard Symmetric: large random delta > 8
	stunHard1 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:42000")
	})
	stunHard2 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("198.51.100.10:59821")
	})
	nat, _, _ = ms.ProbeNAT(ctx, stunHard1, stunHard2)
	if nat != proto.NATHardSymmetric {
		t.Fatalf("expected NATHardSymmetric, got %s", nat)
	}

	// 4. IPv6 fallback check when IPv4 STUN is absent
	if gotNAT, _ := ClassifyDualSTUN(netip.AddrPort{}, netip.AddrPort{}, true); gotNAT != proto.NATPublicOrIPv6 {
		t.Fatalf("expected NATPublicOrIPv6 when hasPublicIPv6=true, got %s", gotNAT)
	}
}

func newTestPeerPair(t *testing.T, metricsInterval time.Duration) (*Daemon, *Daemon, string, string) {
	t.Helper()
	baseDir := shortTempDir(t, "sm-netd-")
	stateA := filepath.Join(baseDir, "state-a")
	sockA := filepath.Join(baseDir, "sock-a", "control.sock")
	stateB := filepath.Join(baseDir, "state-b")
	sockB := filepath.Join(baseDir, "sock-b", "control.sock")

	peerA, err := NewDaemon(t.Context(), Config{
		StateDir:         stateA,
		ControlSocket:    sockA,
		UDPPort:          0,
		LANMulticastPort: -1,
		MetricsInterval:  metricsInterval,
	})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	peerB, err := NewDaemon(t.Context(), Config{
		StateDir:         stateB,
		ControlSocket:    sockB,
		UDPPort:          0,
		LANMulticastPort: -1,
		MetricsInterval:  metricsInterval,
	})
	if err != nil {
		_ = peerA.Close()
		t.Fatalf("NewDaemon B: %v", err)
	}

	if err := peerA.Start(); err != nil {
		_ = peerA.Close()
		_ = peerB.Close()
		t.Fatalf("Start A: %v", err)
	}
	if err := peerB.Start(); err != nil {
		_ = peerA.Close()
		_ = peerB.Close()
		t.Fatalf("Start B: %v", err)
	}

	t.Cleanup(func() {
		_ = peerA.Close()
		_ = peerB.Close()
	})

	return peerA, peerB, sockA, sockB
}

func unixHTTPClient(sockPath string) *http.Client {
	return &http.Client{
		Timeout: 10 * time.Second,
		Transport: controlTestTransport{&http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialControl(ctx, sockPath)
			},
		}},
	}
}

func TestDirectHolePunchAndControlPermissions(t *testing.T) {
	peerA, peerB, sockA, _ := newTestPeerPair(t, 200*time.Millisecond)

	// Verify 0700 on state-dir & socket parent dir, and 0600 on identity.json & control.sock on Unix.
	if runtime.GOOS != "windows" {
		checkPerm := func(path string, want os.FileMode) {
			st, err := os.Stat(path)
			if err != nil {
				t.Fatalf("stat %s: %v", path, err)
			}
			got := st.Mode().Perm()
			if got != want {
				t.Fatalf("%s perm = %04o, want %04o", path, got, want)
			}
		}
		checkPerm(peerA.cfg.StateDir, 0700)
		checkPerm(filepath.Dir(sockA), 0700)
		checkPerm(filepath.Join(peerA.cfg.StateDir, identityFile), 0600)
		checkPerm(sockA, 0600)
	}

	owner := proto.UserInfo{ID: "user-same", Username: "alice", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	nodeA := proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "mac-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints: []proto.CandidateEndpoint{
			{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "lan"},
		},
	}
	nodeB := proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "linux-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints: []proto.CandidateEndpoint{
			{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"},
		},
	}
	peerA.UpsertPeer(nodeB)
	peerB.UpsertPeer(nodeA)

	// Trigger hole punch and verify signed SMDC PONG establishes verified UDP address
	peerA.MagicSock().StartPunch(context.Background(), proto.NATEasyCone, nodeB)
	waitCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := peerA.MagicSock().WaitDirectAddr(waitCtx, peerB.SelfNodeID()); err != nil {
		t.Fatalf("expected direct UDP hole punch PONG: %v", err)
	}

	// Exercise POST /v1/peers/ping and GET /v1/status over Unix Control Socket
	clientA := unixHTTPClient(sockA)
	pingBody, _ := json.Marshal(map[string]string{"nodeId": peerB.SelfNodeID()})
	resp, err := clientA.Post("http://unix/v1/peers/ping", "application/json", bytes.NewReader(pingBody))
	if err != nil {
		t.Fatalf("POST /v1/peers/ping: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("unexpected ping status %d", resp.StatusCode)
	}
	var pingStatus proto.PeerRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&pingStatus); err != nil {
		t.Fatalf("decode ping status: %v", err)
	}
	if pingStatus.Route == nil || !isDirectMeshRoute(pingStatus.Route.Kind) {
		t.Fatalf("expected direct Mesh path, got %+v (lastError=%q)", pingStatus.Route, pingStatus.LastError)
	}
	if pingStatus.Route.RTTms <= 0 {
		t.Fatalf("expected positive RTTMillis, got %d", pingStatus.Route.RTTms)
	}

	stResp, err := clientA.Get("http://unix/v1/status")
	if err != nil {
		t.Fatalf("GET /v1/status: %v", err)
	}
	defer stResp.Body.Close()
	var daemonSt proto.DaemonStatus
	if err := json.NewDecoder(stResp.Body).Decode(&daemonSt); err != nil {
		t.Fatalf("decode DaemonStatus: %v", err)
	}
	if !daemonSt.Running || daemonSt.SelfNodeID != peerA.SelfNodeID() || len(daemonSt.Peers) != 1 {
		t.Fatalf("unexpected DaemonStatus: %+v", daemonSt)
	}

	// Verify mTLS Ed25519 pinning strictly rejects a spoofed peer public key
	wrongPub, _, _ := ed25519.GenerateKey(rand.Reader)
	spoofPeer := nodeB
	spoofPeer.ID = "spoof-node-id"
	spoofPeer.PublicKey = base64Std(wrongPub)
	peerA.UpsertPeer(spoofPeer)
	ctxShort, cancelShort := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancelShort()
	if _, err := peerA.PingPeer(ctxShort, spoofPeer.ID); err == nil {
		t.Fatal("expected mTLS public key mismatch failure when dialing spoofed peer")
	}
}

func base64Std(b []byte) string {
	return base64.StdEncoding.EncodeToString(b)
}

func startMockRelayServer(t *testing.T, relayedCount *atomic.Int64) *httptest.Server {
	t.Helper()
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	var mu sync.RWMutex
	clients := make(map[string]*websocket.Conn)
	writeLocks := make(map[string]*sync.Mutex)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/relay" {
			http.NotFound(w, r)
			return
		}
		nodeID := strings.TrimSpace(r.URL.Query().Get("nodeId"))
		if nodeID == "" {
			http.Error(w, "missing nodeId", http.StatusBadRequest)
			return
		}
		c, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		wmu := &sync.Mutex{}
		mu.Lock()
		clients[nodeID] = c
		writeLocks[nodeID] = wmu
		mu.Unlock()

		defer func() {
			mu.Lock()
			if clients[nodeID] == c {
				delete(clients, nodeID)
				delete(writeLocks, nodeID)
			}
			mu.Unlock()
			_ = c.Close()
		}()

		for {
			mt, data, err := c.ReadMessage()
			if err != nil {
				return
			}
			if mt != websocket.BinaryMessage || len(data) <= relayHeaderSize {
				continue
			}
			destID := strings.TrimRight(string(data[:relayHeaderSize]), "\x00 ")
			mu.RLock()
			dstConn := clients[destID]
			dstMu := writeLocks[destID]
			mu.RUnlock()
			if dstConn == nil || dstMu == nil {
				continue
			}
			out := make([]byte, len(data))
			copy(out[:relayHeaderSize], nodeID)
			copy(out[relayHeaderSize:], data[relayHeaderSize:])
			relayedCount.Add(1)

			dstMu.Lock()
			_ = dstConn.WriteMessage(websocket.BinaryMessage, out)
			dstMu.Unlock()
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestRelayFallbackAndSeamlessDirectUpgrade(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-relay", Username: "bob", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)

	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())

	// Wait briefly for peerB's relay WebSocket registration so 0ms dial hits live relay peer
	time.Sleep(80 * time.Millisecond)

	// Initially omit UDP endpoints so direct P2P cannot succeed -> MUST connect via LinkRelay!
	nodeA := proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "relay-peer-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	}
	nodeBNoEndpoints := proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "relay-peer-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	}
	peerA.UpsertPeer(nodeBNoEndpoints)
	peerB.UpsertPeer(nodeA)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	stRelay, err := peerA.PingPeer(ctx, peerB.SelfNodeID())
	if err != nil {
		t.Fatalf("PingPeer over relay failed: %v", err)
	}
	if stRelay.Route == nil || stRelay.Route.Kind != proto.RouteMeshRelay {
		t.Fatalf("expected initial Mesh relay, got %+v", stRelay.Route)
	}
	if relayedPackets.Load() == 0 {
		t.Fatal("expected encrypted QUIC packets to traverse mock relay")
	}

	// Now simulate signaling `punch_start` revealing peerB's direct UDP candidate -> automatic upgrade to LinkDirect!
	peerA.processSignalEnvelope(proto.SignalEnvelope{
		Type:       "punch_start",
		FromNodeID: peerB.SelfNodeID(),
		NATType:    proto.NATEasyCone,
		Endpoints: []proto.CandidateEndpoint{
			{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"},
		},
	})

	deadline := time.Now().Add(4 * time.Second)
	upgraded := false
	for time.Now().Before(deadline) {
		lt, _ := peerA.activePeerLink(peerB.SelfNodeID())
		if lt == linkDirect {
			upgraded = true
			break
		}
		time.Sleep(40 * time.Millisecond)
	}
	if !upgraded {
		lt, ra := peerA.activePeerLink(peerB.SelfNodeID())
		t.Fatalf("expected automatic seamless upgrade from LinkRelay to LinkDirect, still %s (%s)", lt, ra)
	}

	stDirect, err := peerA.PingPeer(ctx, peerB.SelfNodeID())
	if err != nil {
		t.Fatalf("PingPeer after direct upgrade failed: %v", err)
	}
	if stDirect.Route == nil || !isDirectMeshRoute(stDirect.Route.Kind) {
		t.Fatalf("expected direct Mesh path after upgrade, got %+v", stDirect.Route)
	}
}

func TestBirthdayParadoxAuxHolePunch(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-bday", Username: "carol", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)
	peerA.SetSelfNATForTest(proto.NATHardSymmetric, nil, nil)
	peerB.SetSelfNATForTest(proto.NATEasyCone, nil, nil)

	nodeA := proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
	}
	nodeB := proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Endpoints: []proto.CandidateEndpoint{
			{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "stun4"},
		},
	}
	peerA.UpsertPeer(nodeB)
	peerB.UpsertPeer(nodeA)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	peerA.MagicSock().StartPunch(ctx, proto.NATHardSymmetric, nodeB)
	addr, err := peerA.MagicSock().WaitDirectAddr(ctx, peerB.SelfNodeID())
	if err != nil || addr == nil {
		t.Fatalf("Birthday-Paradox punch failed: %v", err)
	}
	st, err := peerA.PingPeer(ctx, peerB.SelfNodeID())
	if err != nil || st.Route == nil || !isDirectMeshRoute(st.Route.Kind) {
		t.Fatalf("expected LinkDirect after Birthday-Paradox punch, got st=%+v err=%v", st, err)
	}
}

func connectSameAccountPair(t *testing.T, peerA, peerB *Daemon) {
	t.Helper()
	owner := proto.UserInfo{ID: "user-e2e", Username: "dave", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "peer-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
	})
	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "peer-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "lan"}},
	})
}

func TestStreamPeerMetricsEndToEnd(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, 120*time.Millisecond)
	connectSameAccountPair(t, peerA, peerB)
	server := httptest.NewServer(peerA.ControlHandler())
	defer server.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	stream := openConnIntegrationStream(t, ctx, server, conn.TicketRequest{
		Target: conn.ConnectionTarget{PeerNodeID: peerB.SelfNodeID(), PeerService: proto.PeerServicePeer},
		Kind:   conn.StreamKindMonitor,
	})
	defer stream.Close()
	stop := context.AfterFunc(ctx, func() { _ = stream.Close() })
	defer stop()

	scanner := bufio.NewScanner(stream)
	scanner.Buffer(make([]byte, 64*1024), 2*1024*1024)

	var gotBasic, gotVolumes, gotRoute bool
	framesRead := 0
	for scanner.Scan() {
		line := scanner.Text()
		if !strings.HasPrefix(line, "SM2\t") {
			t.Fatalf("expected SM2\\t prefix, got %q", line)
		}
		var frame SM2RawFrame
		if err := json.Unmarshal([]byte(line[4:]), &frame); err != nil {
			t.Fatalf("unmarshal SM2 JSON frame: %v (line=%s)", err, line)
		}
		if !gotRoute {
			var route conn.MonitorRouteMessage
			if err := json.Unmarshal([]byte(line[4:]), &route); err != nil ||
				route.Kind != conn.MonitorKindRoute || route.Route.PeerService != proto.PeerServicePeer ||
				route.Route.Kind != proto.RouteLAN || route.Route.Engine != proto.EngineNetd {
				t.Fatalf("expected initial LAN peer monitor route, got %s (%v)", line, err)
			}
			gotRoute = true
			continue
		}
		if frame.BootID == "" || frame.Uptime < 0 || frame.Sequence < 0 {
			t.Fatalf("invalid frame envelope: %+v", frame)
		}
		switch frame.Kind {
		case "basic":
			if frame.Hostname == "" || frame.CoreCount < 1 || frame.CPUPercent == nil || len(frame.Memory) == 0 {
				t.Fatalf("incomplete basic frame: %+v", frame)
			}
			hasMemTotal := false
			for _, ml := range frame.Memory {
				if strings.HasPrefix(ml, "MemTotal:") {
					hasMemTotal = true
				}
			}
			if !hasMemTotal {
				t.Fatalf("missing MemTotal in basic frame memory: %+v", frame.Memory)
			}
			if frame.Sequence >= 1 {
				gotBasic = true
			}
		case "volumes":
			if len(frame.VolumeLines) == 0 {
				t.Fatalf("expected non-empty volumeLines from df -Pk")
			}
			gotVolumes = true
		}
		framesRead++
		if gotBasic && gotVolumes {
			cancel()
			break
		}
	}

	if !gotBasic || !gotVolumes {
		t.Fatalf("expected both basic (seq>=1) and volumes frames; gotBasic=%v gotVolumes=%v framesRead=%d", gotBasic, gotVolumes, framesRead)
	}
}

func TestStreamPeerPTYEndToEnd(t *testing.T) {
	peerA, peerB, _, sockB := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	// Enable AllowHostPTY on peerB via PUT /v1/self-policy over Unix Control Socket
	clientB := unixHTTPClient(sockB)
	polBody, _ := json.Marshal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	})
	reqPut, _ := http.NewRequest(http.MethodPut, "http://unix/v1/self-policy", bytes.NewReader(polBody))
	reqPut.Header.Set("Content-Type", "application/json")
	putResp, err := clientB.Do(reqPut)
	if err != nil || putResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT /v1/self-policy failed: err=%v resp=%v", err, putResp)
	}
	_ = putResp.Body.Close()

	// 1. Direct QUIC stream test with window resize frame + command execution
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	qstream, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		SessionID:        "peer-pty-test-session",
		ClientInstanceID: "peer-pty-test-client",
		AttachMode:       proto.PTYAttachCreate,
		Cols:             80,
		Rows:             24,
		Term:             "xterm-256color",
	})
	if err != nil {
		t.Fatalf("OpenPeerStream PEER_PTY: %v", err)
	}
	defer qstream.Close()

	fw := frame.NewWriter(qstream)
	if err := fw.WriteResize(132, 43); err != nil {
		t.Fatalf("WriteResize: %v", err)
	}
	if err := fw.WriteData([]byte(testkit.EchoExitCmd("hello-mesh", 0))); err != nil {
		t.Fatalf("WriteData: %v", err)
	}

	var ptyOut bytes.Buffer
	gotExit := false
	exitCode := -1
	for {
		ft, payload, err := frame.Read(qstream)
		if err != nil {
			t.Fatalf("frame.Read before exit: %v (output so far: %q)", err, ptyOut.String())
		}
		if ft == proto.PTYFrameData {
			ptyOut.Write(payload)
		} else if ft == proto.PTYFrameExit {
			var ep frame.ExitPayload
			if err := json.Unmarshal(payload, &ep); err != nil {
				t.Fatalf("unmarshal exit payload: %v", err)
			}
			gotExit = true
			exitCode = ep.ExitCode
			break
		}
	}
	if !gotExit || exitCode != 0 {
		t.Fatalf("expected clean exitCode=0, got gotExit=%v exitCode=%d", gotExit, exitCode)
	}
	if !strings.Contains(ptyOut.String(), "hello-mesh") {
		t.Fatalf("expected PTY output to contain 'hello-mesh', got %q", ptyOut.String())
	}

}

func assertPeerPolicyDenied(t *testing.T, peer *Daemon, ctx context.Context, peerID string, request proto.StreamOpenRequest) {
	t.Helper()
	stream, resp, err := peer.OpenPeerStream(ctx, peerID, request)
	if stream != nil {
		_ = stream.Close()
	}
	if stream != nil || resp.OK || resp.DenyReason != proto.DenyNotPermitted || !hasPeerDenialReason(err, proto.DenyNotPermitted) {
		t.Fatalf("expected rejected open with notPermitted for %s, got response=%+v err=%v", request.Kind, resp, err)
	}
}

func TestStreamPeerSFTPEndToEndAndPermissions(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Default SelfPolicy has AllowHostPTY=false -> PEER_SFTP MUST be rejected just like PEER_PTY!
	if err := peerB.checkSelfPolicyForStream(peerB.GetSelfPolicy(), proto.StreamPeerSFTP); !hasPeerDenialReason(err, proto.DenyNotPermitted) {
		t.Fatalf("expected the self-policy denial, got %v", err)
	}
	assertPeerPolicyDenied(t, peerA, ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP})

	// 2. AllowHostPTY enables the native SFTP wire service for the peer.
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatal(err)
	}

	stream, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP})
	if err != nil {
		t.Fatalf("open native SFTP stream: %v", err)
	}
	defer stream.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = stream.SetDeadline(deadline)
	}
	sftpClient, err := sftp.NewClientPipe(stream, stream)
	if err != nil {
		t.Fatalf("start native SFTP client: %v", err)
	}
	defer sftpClient.Close()

	toSFTPPath := func(p string) string {
		if runtime.GOOS == "windows" {
			return "/" + filepath.ToSlash(filepath.Clean(p))
		}
		return filepath.Clean(p)
	}

	if home, herr := os.UserHomeDir(); herr == nil && home != "" {
		wd, werr := sftpClient.Getwd()
		if werr != nil {
			t.Fatalf("sftpClient.Getwd: %v", werr)
		}
		if runtime.GOOS == "windows" {
			if !strings.EqualFold(wd, toSFTPPath(home)) {
				t.Fatalf("expected initial SFTP working directory %q, got %q", toSFTPPath(home), wd)
			}
		} else if filepath.Clean(wd) != filepath.Clean(home) {
			t.Fatalf("expected initial SFTP working directory %q, got %q", home, wd)
		}
	}

	sandbox := shortTempDir(t, "sm-sftp-")
	sftpSandbox := toSFTPPath(sandbox)
	remoteDir := toSFTPPath(filepath.Join(sandbox, "中文目录 2026"))
	if err := sftpClient.Mkdir(remoteDir); err != nil {
		t.Fatalf("sftp Mkdir: %v", err)
	}

	// Binary payload containing \n, \r\n, NUL, and 0x00..0xFF bytes to prove zero TTY mangling
	rawPayload := make([]byte, 96*1024)
	for i := range rawPayload {
		rawPayload[i] = byte(i & 0xFF)
	}
	copy(rawPayload[:16], []byte("LF\nCRLF\r\n\x00\xFFBIN!"))

	remoteFile := toSFTPPath(filepath.Join(sandbox, "中文目录 2026", "payload.bin"))
	wf, err := sftpClient.Create(remoteFile)
	if err != nil {
		t.Fatalf("sftp Create: %v", err)
	}
	if _, err := wf.Write(rawPayload); err != nil {
		t.Fatalf("sftp Write: %v", err)
	}
	if err := wf.Close(); err != nil {
		t.Fatalf("sftp Close write: %v", err)
	}

	entries, err := sftpClient.ReadDir(remoteDir)
	if err != nil || len(entries) != 1 || entries[0].Name() != "payload.bin" || entries[0].Size() != int64(len(rawPayload)) {
		t.Fatalf("unexpected ReadDir result: entries=%v err=%v", entries, err)
	}

	renamedFile := toSFTPPath(filepath.Join(sandbox, "中文目录 2026", "renamed.bin"))
	if err := sftpClient.Rename(remoteFile, renamedFile); err != nil {
		t.Fatalf("sftp Rename: %v", err)
	}

	rf, err := sftpClient.Open(renamedFile)
	if err != nil {
		t.Fatalf("sftp Open: %v", err)
	}
	downloaded, err := io.ReadAll(rf)
	_ = rf.Close()
	if err != nil {
		t.Fatalf("sftp ReadAll: %v", err)
	}
	if !bytes.Equal(downloaded, rawPayload) {
		t.Fatal("downloaded SFTP binary payload mismatch")
	}

	if err := sftpClient.Remove(renamedFile); err != nil {
		t.Fatalf("sftp Remove: %v", err)
	}
	if err := sftpClient.RemoveDirectory(remoteDir); err != nil {
		t.Fatalf("sftp RemoveDirectory: %v", err)
	}

	if err := sftpClient.Close(); err != nil {
		t.Fatalf("close native SFTP client: %v", err)
	}

	// 3. Cross-account GrantTicket Dual-ACL + live revocation on active SFTP stream
	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	peerB.SetServerPublicKey(srvPub)
	peerA.SetOwnerUserForTest(proto.UserInfo{ID: "sftp-grantee", Username: "grantee", Role: proto.RoleUser})
	peerB.SetOwnerUserForTest(proto.UserInfo{ID: "sftp-owner", Username: "owner", Role: proto.RoleUser})

	noPTYTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:          "grant-sftp-nopty",
		ShareCodeID:      "share-sftp-1",
		TargetNodeID:     peerB.SelfNodeID(),
		OwnerUserID:      "sftp-owner",
		GranteeUserID:    "sftp-grantee",
		AllowedPubKeys:   []string{peerA.SelfPublicKeyBase64()},
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		IssuedAt:         time.Now().Unix(),
		ExpiresAt:        time.Now().Add(time.Hour).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}

	sharedNodeB := proto.NodeInfo{
		ID:             peerB.SelfNodeID(),
		OwnerUserID:    "sftp-owner",
		Name:           "shared-sftp-b",
		PublicKey:      peerB.SelfPublicKeyBase64(),
		NATType:        proto.NATEasyCone,
		Online:         true,
		IsSharedWithMe: true,
		GrantID:        "grant-sftp-nopty",
		GrantTicket:    noPTYTicket,
		Endpoints:      []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
	}
	peerA.UpsertPeer(sharedNodeB)

	callerPub, err := DecodeEd25519PublicKey(peerA.SelfPublicKeyBase64())
	if err != nil {
		t.Fatal(err)
	}
	request := proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP, GrantTicket: noPTYTicket}
	if _, _, err := peerB.authorizeInboundStream(callerPub, request, nil); !hasPeerDenialReason(err, proto.DenyNotPermitted) {
		t.Fatalf("expected the Dual-ACL grant denial, got %v", err)
	}
	assertPeerPolicyDenied(t, peerA, ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP})

	withPTYTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:          "grant-sftp-live",
		ShareCodeID:      "share-sftp-2",
		TargetNodeID:     peerB.SelfNodeID(),
		OwnerUserID:      "sftp-owner",
		GranteeUserID:    "sftp-grantee",
		AllowedPubKeys:   []string{peerA.SelfPublicKeyBase64()},
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		IssuedAt:         time.Now().Unix(),
		ExpiresAt:        time.Now().Add(time.Hour).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}
	sharedNodeB.GrantID = "grant-sftp-live"
	sharedNodeB.GrantTicket = withPTYTicket
	peerA.UpsertPeer(sharedNodeB)

	sftpStream, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerSFTP,
	})
	if err != nil {
		t.Fatalf("expected cross-account PEER_SFTP with AllowHostPTY=true to succeed: %v", err)
	}
	defer sftpStream.Close()

	sharedClient, err := sftp.NewClientPipe(sftpStream, sftpStream)
	if err != nil {
		t.Fatalf("sftp.NewClientPipe on shared QUIC stream: %v", err)
	}
	defer sharedClient.Close()

	if _, err := sharedClient.Stat(sftpSandbox); err != nil {
		t.Fatalf("sharedClient.Stat before revocation failed: %v", err)
	}

	// Revoke grant live and verify active SFTP connection is severed immediately
	peerB.processSignalEnvelope(proto.SignalEnvelope{
		Type:    "grant_revoked",
		GrantID: "grant-sftp-live",
	})

	revokedDead := false
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if _, err := sharedClient.Stat(sftpSandbox); err != nil {
			revokedDead = true
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !revokedDead {
		t.Fatal("active cross-account SFTP stream was NOT terminated within 1s upon grant_revoked!")
	}
}

func findLocalNonLoopbackIPv4() (string, bool) {
	cands, _, _ := DiscoverLocalInterfaces(9999)
	for _, c := range cands {
		if c.Kind == "lan" {
			host, _, err := net.SplitHostPort(c.Addr)
			if err == nil {
				if ip, err := netip.ParseAddr(host); err == nil && ip.Is4() && !proto.IsForbiddenTarget(ip) {
					return ip.String(), true
				}
			}
		}
	}
	// Fallback scan across all up interfaces including virtual ones if needed
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, a := range addrs {
			if ipNet, ok := a.(*net.IPNet); ok && ipNet.IP != nil {
				if ip, ok := netip.AddrFromSlice(ipNet.IP); ok {
					ip = ip.Unmap()
					if ip.Is4() && !proto.IsForbiddenTarget(ip) {
						return ip.String(), true
					}
				}
			}
		}
	}
	return "", false
}

func startEchoTCPServer(t *testing.T, bindIP string) (string, int) {
	t.Helper()
	ln, err := net.Listen("tcp", net.JoinHostPort(bindIP, "0"))
	if err != nil {
		t.Fatalf("listen tcp on %s: %v", bindIP, err)
	}
	t.Cleanup(func() {
		_ = ln.Close()
	})
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()
	port := ln.Addr().(*net.TCPAddr).Port
	return ln.Addr().String(), port
}

func TestStreamSubnetTCPAndLoopbackProtection(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	loopAddr, loopPort := startEchoTCPServer(t, "127.0.0.1")

	lanIP, hasLAN := findLocalNonLoopbackIPv4()
	var allowedTarget, blockedPortTarget string
	var allowedPort int
	rules := []string{"127.0.0.1", fmt.Sprintf("127.0.0.1:%d", loopPort)}

	if hasLAN {
		allowedTarget, allowedPort = startEchoTCPServer(t, lanIP)
		blockedPortTarget, _ = startEchoTCPServer(t, lanIP)
		rules = append(rules, fmt.Sprintf("%s:%d", lanIP, allowedPort))
	}

	// Configure peerB as subnet connector with SubnetCustomList (including malicious 127.0.0.1 rule!)
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		ActAsConnector:   true,
		SubnetPolicy: proto.SubnetPolicy{
			Mode:         proto.SubnetCustomList,
			AllowedRules: rules,
		},
	}); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	hooks := ConnServiceHooks(func() (*Daemon, error) { return peerA, nil }, connsvc.Hooks{})
	assertSubnetTargetRejected(t, ctx, hooks, peerB.SelfNodeID(), loopAddr)
	assertSubnetTargetRejected(t, ctx, hooks, peerB.SelfNodeID(), fmt.Sprintf("localhost:%d", loopPort))

	if !hasLAN {
		t.Log("No non-loopback IPv4 interface available in test environment; loopback rejection verified")
		return
	}
	assertSubnetTargetRejected(t, ctx, hooks, peerB.SelfNodeID(), blockedPortTarget)
	stream, err := hooks.DialPeerSubnet(ctx, peerB.SelfNodeID(), allowedTarget)
	if err != nil {
		t.Fatalf("expected whitelisted target %s to succeed: %v", allowedTarget, err)
	}
	defer stream.Close()
	assertMeshConnLinkType(t, stream, linkDirect)
	payload := "hello-subnet-connector-over-quic\nsecond-line\n"
	if deadline, ok := ctx.Deadline(); ok {
		_ = stream.SetDeadline(deadline)
	}
	if _, err := io.WriteString(stream, payload); err != nil {
		t.Fatalf("write subnet connection: %v", err)
	}
	if err := stream.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatalf("half-close subnet connection: %v", err)
	}
	echoed, err := io.ReadAll(stream)
	if err != nil || string(echoed) != payload {
		t.Fatalf("echoed TCP data = %q (%v), want %q", echoed, err, payload)
	}
}

func assertSubnetTargetRejected(t *testing.T, ctx context.Context, hooks connsvc.Hooks, peerID, target string) {
	t.Helper()
	stream, err := hooks.DialPeerSubnet(ctx, peerID, target)
	if err == nil {
		_ = stream.Close()
		t.Fatalf("expected subnet policy to reject %s", target)
	}
}

func TestCrossAccountGrantTicketAndInstantRevocation(t *testing.T) {
	// Use a 5s metrics interval so an idle active stream proves instant forced termination on grant_revoked!
	peerA, peerB, _, _ := newTestPeerPair(t, 5*time.Second)

	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	peerB.SetServerPublicKey(srvPub)

	// Configure DIFFERENT accounts on peerA and peerB
	peerA.SetOwnerUserForTest(proto.UserInfo{ID: "user-grantee-a", Username: "grantee", Role: proto.RoleUser})
	peerB.SetOwnerUserForTest(proto.UserInfo{ID: "user-owner-b", Username: "owner", Role: proto.RoleUser})

	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true, // Allowed by SelfPolicy, will be restricted by GrantTicket (Dual-ACL!)
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatal(err)
	}

	sharedNodeB := proto.NodeInfo{
		ID:             peerB.SelfNodeID(),
		OwnerUserID:    "user-owner-b",
		Name:           "shared-node-b",
		PublicKey:      peerB.SelfPublicKeyBase64(),
		NATType:        proto.NATEasyCone,
		Online:         true,
		IsSharedWithMe: true,
		Endpoints:      []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
	}
	peerA.UpsertPeer(sharedNodeB)

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// 1. Cross-account without GrantTicket MUST be rejected
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	}); err == nil {
		t.Fatal("expected cross-account stream without GrantTicket to be rejected")
	}

	// 2. GrantTicket not authorizing peerA's PublicKey MUST be rejected
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	wrongCallerTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:          "grant-wrong-pk",
		ShareCodeID:      "share-1",
		TargetNodeID:     peerB.SelfNodeID(),
		OwnerUserID:      "user-owner-b",
		GranteeUserID:    "user-grantee-a",
		AllowedPubKeys:   []string{base64Std(otherPub)},
		AllowHostMetrics: true,
		IssuedAt:         time.Now().Unix(),
		ExpiresAt:        time.Now().Add(time.Hour).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: wrongCallerTicket,
	}); err == nil {
		t.Fatal("expected GrantTicket with non-matching caller pubkey to be rejected")
	}

	// 3. Valid GrantTicket with AllowHostMetrics=true, AllowHostPTY=false
	validTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:          "grant-live-revoke-1",
		ShareCodeID:      "share-live-1",
		TargetNodeID:     peerB.SelfNodeID(),
		OwnerUserID:      "user-owner-b",
		GranteeUserID:    "user-grantee-a",
		AllowedPubKeys:   []string{peerA.SelfPublicKeyBase64()},
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		IssuedAt:         time.Now().Unix(),
		ExpiresAt:        time.Now().Add(time.Hour).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}

	sharedNodeB.GrantID = "grant-live-revoke-1"
	sharedNodeB.GrantTicket = validTicket
	peerA.UpsertPeer(sharedNodeB)

	// Dual-ACL check: PEER_PTY must be rejected because ticket.AllowHostPTY == false even though SelfPolicy allows it!
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
	}); err == nil {
		t.Fatal("expected Dual-ACL to reject PEER_PTY when GrantTicket has AllowHostPTY=false")
	}

	// Open active PEER_METRICS stream using valid GrantTicket
	mStream, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil {
		t.Fatalf("expected valid GrantTicket PEER_METRICS stream to open: %v", err)
	}
	defer mStream.Close()

	// Read first SM2 line to confirm stream is live
	line, err := mStream.br.ReadString('\n')
	if err != nil || !strings.HasPrefix(line, "SM2\t") {
		t.Fatalf("expected initial SM2 frame on cross-account stream, got line=%q err=%v", line, err)
	}
	// Drain remaining seq=0 frames (volumes / darwin unavailable modules) so stream sits idle waiting for 5s tick
	_ = mStream.SetReadDeadline(time.Now().Add(150 * time.Millisecond))
	for {
		if _, rerr := mStream.br.ReadString('\n'); rerr != nil {
			break
		}
	}
	_ = mStream.SetReadDeadline(time.Time{})

	// 4. Deliver live `grant_revoked` signal to peerB and verify INSTANT active stream termination (<500ms, NOT 5s!)
	revokeStart := time.Now()
	peerB.processSignalEnvelope(proto.SignalEnvelope{
		Type:    "grant_revoked",
		GrantID: "grant-live-revoke-1",
	})

	streamClosed := make(chan error, 1)
	go func() {
		var buf [256]byte
		for {
			_, rerr := mStream.Read(buf[:])
			if rerr != nil {
				streamClosed <- rerr
				return
			}
		}
	}()

	select {
	case <-streamClosed:
		elapsed := time.Since(revokeStart)
		if elapsed > time.Second {
			t.Fatalf("stream took too long to terminate after grant_revoked: %v", elapsed)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("active cross-account stream was NOT terminated within 1s upon grant_revoked!")
	}

	// 5. Subsequent stream attempt with the revoked GrantTicket MUST be immediately rejected
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: validTicket,
	}); err == nil {
		t.Fatal("expected revoked GrantTicket to be rejected on new stream open")
	}
}

func TestControlAPIAndSignalingWithMockServer(t *testing.T) {
	srvPub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	srvPubB64 := base64Std(srvPub)

	stun1 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("203.0.113.55:49000")
	})
	stun2 := startMockSTUNServer(t, func(_ *net.UDPAddr) netip.AddrPort {
		return netip.MustParseAddrPort("203.0.113.55:49000")
	})

	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	helloReceived := make(chan proto.SignalEnvelope, 2)

	mockServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && (r.URL.Path == "/api/v1/auth/login" || r.URL.Path == "/api/v1/auth/register"):
			var req proto.AuthRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			_ = json.NewEncoder(w).Encode(proto.AuthResponse{
				AccessToken:     "access-token-123",
				RefreshToken:    "refresh-token-123",
				ExpiresAt:       time.Now().Add(time.Hour).Unix(),
				ServerPublicKey: srvPubB64,
				User: proto.UserInfo{
					ID:       "user-1",
					Username: req.Username,
					Role:     proto.RoleAdmin,
				},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/nodes/register":
			var reg proto.RegisterNodeRequest
			_ = json.NewDecoder(r.Body).Decode(&reg)
			_ = json.NewEncoder(w).Encode(proto.NodeInfo{
				ID:          reg.NodeID,
				OwnerUserID: "user-1",
				Name:        reg.Name,
				PublicKey:   reg.PublicKey,
				NATType:     reg.NATType,
				Online:      true,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/nodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"nodes": []proto.NodeInfo{
					{
						ID:          "remote-peer-node-99",
						OwnerUserID: "user-1",
						Name:        "office-linux",
						PublicKey:   srvPubB64,
						NATType:     proto.NATEasyCone,
						Online:      true,
					},
				},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/shares":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"created":        []proto.ShareCodeInfo{},
				"grantsGiven":    []proto.ShareGrantInfo{},
				"grantsReceived": []proto.ShareGrantInfo{},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/shares":
			var cs proto.CreateShareRequest
			_ = json.NewDecoder(r.Body).Decode(&cs)
			_ = json.NewEncoder(w).Encode(proto.ShareCodeInfo{
				ID:       "share-abc",
				Code:     proto.ShareCodePrefix + "TEST-CODE",
				ShareURL: proto.BrandURLScheme + "://share/" + proto.ShareCodePrefix + "TEST-CODE",
				NodeID:   cs.NodeID,
			})
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/revoke"):
			_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true})
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/shares/redeem":
			_ = json.NewEncoder(w).Encode(proto.ShareGrantInfo{
				ID:          "grant-abc",
				ShareCodeID: "share-abc",
				Code:        proto.ShareCodePrefix + "TEST-CODE",
				NodeID:      "remote-peer-node-99",
			})
		case r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/policy"):
			_ = json.NewEncoder(w).Encode(proto.NodeInfo{ID: "self"})
		case r.URL.Path == "/ws/signal":
			c, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer c.Close()
			for {
				var env proto.SignalEnvelope
				if err := c.ReadJSON(&env); err != nil {
					return
				}
				if env.Type == "hello" {
					select {
					case helloReceived <- env:
					default:
					}
				}
			}
		case r.URL.Path == "/relay":
			c, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer c.Close()
			for {
				if _, _, err := c.ReadMessage(); err != nil {
					return
				}
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockServer.Close()

	baseDir := shortTempDir(t, "sm-ctrl-")
	sock := filepath.Join(baseDir, "sock", "control.sock")
	d, err := NewDaemon(t.Context(), Config{
		StateDir:      filepath.Join(baseDir, "state"),
		ControlSocket: sock,
		UDPPort:       0,
		STUNAddr1:     stun1,
		STUNAddr2:     stun2,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := d.Start(); err != nil {
		_ = d.Close()
		t.Fatal(err)
	}
	defer d.Close()

	client := unixHTTPClient(sock)

	// 1. POST /v1/auth/login
	loginBody, _ := json.Marshal(map[string]string{
		"serverUrl":  mockServer.URL,
		"username":   "admin",
		"password":   "secret",
		"deviceName": "My MacBook",
	})
	resp, err := client.Post("http://unix/v1/auth/login", "application/json", bytes.NewReader(loginBody))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/auth/login failed: err=%v resp=%v", err, resp)
	}
	var st proto.DaemonStatus
	_ = json.NewDecoder(resp.Body).Decode(&st)
	_ = resp.Body.Close()
	if !st.LoggedIn || st.SelfNATType != proto.NATEasyCone || len(st.Peers) != 1 {
		t.Fatalf("unexpected login status: %+v", st)
	}

	// Verify WSS /ws/signal connected and sent hello
	select {
	case h := <-helloReceived:
		if h.NATType != proto.NATEasyCone {
			t.Fatalf("expected hello NATType easy_cone, got %s", h.NATType)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for WSS /ws/signal hello")
	}

	// 2. POST /v1/shares, /v1/shares/redeem, /v1/shares/revoke, /v1/grants/revoke, /v1/peers/refresh
	shResp, err := client.Post("http://unix/v1/shares", "application/json", strings.NewReader(`{"allowHostMetrics":true}`))
	if err != nil || shResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/shares failed: %v", err)
	}
	_ = shResp.Body.Close()

	rdResp, err := client.Post("http://unix/v1/shares/redeem", "application/json", strings.NewReader(`{"code":"`+proto.ShareCodePrefix+`TEST-CODE"}`))
	if err != nil || rdResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/shares/redeem failed: %v", err)
	}
	_ = rdResp.Body.Close()

	rvResp, err := client.Post("http://unix/v1/shares/revoke", "application/json", strings.NewReader(`{"shareId":"share-abc"}`))
	if err != nil || rvResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/shares/revoke failed: %v", err)
	}
	_ = rvResp.Body.Close()

	grResp, err := client.Post("http://unix/v1/grants/revoke", "application/json", strings.NewReader(`{"grantId":"grant-abc"}`))
	if err != nil || grResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/grants/revoke failed: %v", err)
	}
	_ = grResp.Body.Close()

	rfResp, err := client.Post("http://unix/v1/peers/refresh", "application/json", strings.NewReader(`{}`))
	if err != nil || rfResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/peers/refresh failed: %v", err)
	}
	_ = rfResp.Body.Close()

	// 3. POST /v1/auth/logout
	loResp, err := client.Post("http://unix/v1/auth/logout", "application/json", strings.NewReader(`{}`))
	if err != nil || loResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/auth/logout failed: %v", err)
	}
	_ = json.NewDecoder(loResp.Body).Decode(&st)
	_ = loResp.Body.Close()
	if st.LoggedIn || len(st.Peers) != 0 {
		t.Fatalf("expected LoggedIn=false after logout, got %+v", st)
	}
}

func TestRelayAutoReconnectAndTokenRefreshOn401(t *testing.T) {
	_, pub, priv, err := loadOrCreateIdentity(t.TempDir())
	if err != nil {
		t.Fatalf("identity: %v", err)
	}
	ms, err := NewMagicSock(0, "11111111-2222-3333-4444-555555555555", pub, priv, nil, nil)
	if err != nil {
		t.Fatalf("NewMagicSock: %v", err)
	}
	defer ms.Close()

	var mu sync.Mutex
	var activeConns []*websocket.Conn
	connCh := make(chan struct{}, 8)
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/relay" {
			http.NotFound(w, r)
			return
		}
		if r.URL.Query().Get("token") != "" {
			http.Error(w, "token must not leak in URL query", http.StatusBadRequest)
			return
		}
		tok := strings.TrimSpace(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer"))
		if tok != "fresh-jwt" {
			http.Error(w, "expired", http.StatusUnauthorized)
			return
		}
		c, uerr := upgrader.Upgrade(w, r, nil)
		if uerr != nil {
			return
		}
		mu.Lock()
		activeConns = append(activeConns, c)
		mu.Unlock()
		select {
		case connCh <- struct{}{}:
		default:
		}
		for {
			if _, _, rerr := c.ReadMessage(); rerr != nil {
				_ = c.Close()
				return
			}
		}
	}))
	defer srv.Close()

	var refreshCalls atomic.Int32
	ms.SetRelayAuthProvider(func(_ context.Context, forceRefresh bool) (string, string, string, error) {
		if forceRefresh {
			refreshCalls.Add(1)
			return srv.URL, "fresh-jwt", "11111111-2222-3333-4444-555555555555", nil
		}
		return srv.URL, "expired-jwt", "11111111-2222-3333-4444-555555555555", nil
	})
	ms.ConfigureRelay(srv.URL, "expired-jwt", "11111111-2222-3333-4444-555555555555")

	// 1. Initial connect hits 401 on expired-jwt, triggers forceRefresh -> connects with fresh-jwt
	select {
	case <-connCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for initial /relay connect after 401 refresh")
	}
	if refreshCalls.Load() == 0 {
		t.Fatal("expected forceRefresh to be invoked after HTTP 401")
	}

	// 2. Drop server-side WebSocket to simulate NAT/proxy idle timeout -> relayMaintainLoop must auto-reconnect!
	mu.Lock()
	for _, c := range activeConns {
		_ = c.Close()
	}
	mu.Unlock()

	select {
	case <-connCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for automatic /relay reconnect after server drop")
	}
}

type countingBufferWriter struct {
	buf    bytes.Buffer
	writes int
}

func (cw *countingBufferWriter) Write(p []byte) (int, error) {
	cw.writes++
	return cw.buf.Write(p)
}

func TestPTYFrameWriterSingleWritePerFrame(t *testing.T) {
	cw := &countingBufferWriter{}
	fw := frame.NewWriter(cw)

	// 1. Single-keystroke frame (<= 512B stack fast-path) must emit 1 Write, not 2
	if err := fw.WriteData([]byte("a")); err != nil {
		t.Fatalf("WriteData small failed: %v", err)
	}
	if cw.writes != 1 {
		t.Fatalf("expected 1 coalesced Write for keystroke frame, got %d", cw.writes)
	}

	// 2. Large output chunk (> 512B heap path) must also emit 1 Write per frame
	large := bytes.Repeat([]byte("x"), 2048)
	if err := fw.WriteData(large); err != nil {
		t.Fatalf("WriteData large failed: %v", err)
	}
	if cw.writes != 2 {
		t.Fatalf("expected 2 total Writes after 2 frames, got %d", cw.writes)
	}

	r := bufio.NewReader(&cw.buf)
	ft1, p1, err := frame.Read(r)
	if err != nil || ft1 != proto.PTYFrameData || string(p1) != "a" {
		t.Fatalf("unexpected frame 1: ft=%d p=%q err=%v", ft1, string(p1), err)
	}
	ft2, p2, err := frame.Read(r)
	if err != nil || ft2 != proto.PTYFrameData || !bytes.Equal(p2, large) {
		t.Fatalf("unexpected frame 2: ft=%d len=%d err=%v", ft2, len(p2), err)
	}
}

func TestDirectHeadStartAvoidsPinningFirstStreamToRelay(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-headstart", Username: "eve", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hs-peer-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "lan"}},
	})
	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hs-peer-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
	})

	// Explicitly clear any prewarmed VerifiedUDPAddr so getOrDialPeer exercises cold P2P head-start
	peerA.MagicSock().InvalidatePeerDirect(peerB.SelfNodeID())

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Open a long-lived stream immediately: stream #1 MUST land on LinkDirect, NOT LinkRelay!
	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:       proto.StreamPingDiag,
		ClientTime: time.Now().UnixNano(),
	})
	if err != nil {
		t.Fatalf("OpenPeerStream failed: %v", err)
	}
	_ = stream.Close()

	if !isDirectMeshRoute(resp.RouteKind) {
		t.Fatalf("expected stream #1 to land on LinkDirect instead of Relay, got %s", resp.RouteKind)
	}
	if relayedPackets.Load() != 0 {
		t.Fatalf("expected 0 relayed packets when direct LAN endpoint is reachable, got %d", relayedPackets.Load())
	}
}

func TestNATTranslatedInboundPingTriggersReversePingAndDirectDial(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-nat-xlate", Username: "frank", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	// Give peerA a stale/unreachable dummy port for peerB (simulating NAT port translation on peerB!),
	// while peerB knows peerA's real port and punches out after 120ms (simulating cloud WSS punch_start RTT).
	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "nat-peer-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "stun4"}},
	})
	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "nat-peer-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: "127.0.0.1:9", Kind: "stun4"}}, // unreachable stale STUN port!
	})
	peerA.MagicSock().InvalidatePeerDirect(peerB.SelfNodeID())

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Simulate cloud signaling delivering punch_start to peerB 120ms after peerA initiates connect
	go func() {
		time.Sleep(120 * time.Millisecond)
		peerB.processSignalEnvelope(proto.SignalEnvelope{
			Type:       "punch_start",
			FromNodeID: peerA.SelfNodeID(),
			NATType:    proto.NATEasyCone,
			Endpoints:  []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "stun4"}},
		})
	}()

	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:       proto.StreamPingDiag,
		ClientTime: time.Now().UnixNano(),
	})
	if err != nil {
		t.Fatalf("OpenPeerStream failed: %v", err)
	}
	_ = stream.Close()

	if !isDirectMeshRoute(resp.RouteKind) {
		t.Fatalf("expected reverse-PING on NAT-translated source to land stream #1 on LinkDirect, got %s", resp.RouteKind)
	}
}

func TestInteractiveStreamUpgradesSynchronouslyFromRelayToDirect(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-sync-upgrade", Username: "grace", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	nodeA := proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "upgrade-peer-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	}
	nodeBNoEndpoints := proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "upgrade-peer-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	}
	peerB.UpsertPeer(nodeA)
	peerA.UpsertPeer(nodeBNoEndpoints)

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// 1. Open a long-lived background StreamPeerMetrics stream first: without direct endpoints,
	// Peer A connects to Peer B via LinkRelay and holds that LinkRelay connection open.
	metricsStream, metricsResp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream(PEER_METRICS) over relay failed: %v", err)
	}
	defer metricsStream.Close()
	if metricsResp.RouteKind != proto.RouteMeshRelay {
		t.Fatalf("expected initial PEER_METRICS stream on LinkRelay, got %s", metricsResp.RouteKind)
	}

	// 2. Make a verified direct UDP path available while Peer A's activeConn to Peer B is STILL LinkRelay
	// (simulating VerifiedUDPAddr becoming warm while activeConns has not yet migrated).
	directUDP := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	msA := peerA.MagicSock()
	msA.peerMu.Lock()
	ps := msA.ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = directUDP
	ps.lastPong = time.Now()
	ps.rttNano = int64(time.Millisecond)
	msA.peerMu.Unlock()

	if lt, _ := peerA.activePeerLink(peerB.SelfNodeID()); lt != linkRelay {
		t.Fatalf("precondition failed: expected ActivePeerLink to still be LinkRelay before PTY open, got %s", lt)
	}

	// 3. Open StreamPeerPTY: must synchronously upgrade activeConns from LinkRelay -> LinkDirect
	// BEFORE opening the PTY stream so the PTY stream itself runs natively over LinkDirect!
	ptyStream, ptyResp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		SessionID:        "peer-pty-test-session",
		ClientInstanceID: "peer-pty-test-client",
		AttachMode:       proto.PTYAttachCreate,
		Cols:             80,
		Rows:             24,
		Term:             "xterm-256color",
	})
	if err != nil {
		t.Fatalf("OpenPeerStream(PEER_PTY) failed: %v", err)
	}
	defer ptyStream.Close()

	if !isDirectMeshRoute(ptyResp.RouteKind) {
		t.Fatalf("expected StreamPeerPTY to synchronously upgrade and open on LinkDirect, got %s", ptyResp.RouteKind)
	}
	if lt, _ := peerA.activePeerLink(peerB.SelfNodeID()); lt != linkDirect {
		t.Fatalf("expected ActivePeerLink to be LinkDirect after synchronous PTY upgrade, got %s", lt)
	}

	// Verify interactive PTY frames flow cleanly over the upgraded LinkDirect stream.
	fw := frame.NewWriter(ptyStream)
	if err := fw.WriteData([]byte(testkit.EchoExitCmd("direct-pty-upgraded", 0))); err != nil {
		t.Fatalf("WriteData on upgraded PTY stream: %v", err)
	}
	var out bytes.Buffer
	for {
		ft, payload, rerr := frame.Read(ptyStream)
		if rerr != nil {
			t.Fatalf("frame.Read on upgraded PTY stream: %v (output=%q)", rerr, out.String())
		}
		if ft == proto.PTYFrameData {
			out.Write(payload)
		} else if ft == proto.PTYFrameExit {
			break
		}
	}
	if !strings.Contains(out.String(), "direct-pty-upgraded") {
		t.Fatalf("expected upgraded direct PTY output, got %q", out.String())
	}

	// 4. Also verify the 320ms WaitDirectAddr hole-punch path when activeConns is LinkRelay
	// and VerifiedUDPAddr is cold, racing concurrently with onDirectReady!
	peerA2, peerB2, _, _ := newTestPeerPair(t, time.Second)
	peerA2.SetOwnerUserForTest(owner)
	peerB2.SetOwnerUserForTest(owner)
	if err := peerB2.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal B2: %v", err)
	}
	peerA2.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a2", peerA2.SelfNodeID())
	peerB2.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b2", peerB2.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	peerB2.UpsertPeer(proto.NodeInfo{
		ID:          peerA2.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "upgrade-peer-a2",
		PublicKey:   peerA2.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})
	peerA2.UpsertPeer(proto.NodeInfo{
		ID:          peerB2.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "upgrade-peer-b2",
		PublicKey:   peerB2.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
	})

	mStream2, mResp2, err := peerA2.OpenPeerStream(ctx, peerB2.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil || mResp2.RouteKind != proto.RouteMeshRelay {
		t.Fatalf("expected initial LinkRelay on peerA2, got resp=%+v err=%v", mResp2, err)
	}
	defer mStream2.Close()

	// Advertise peerB2's LAN endpoint and invalidate any prewarmed state so PTY open exercises
	// the 320ms WaitDirectAddr + concurrent onDirectReady singleflight upgrade path!
	peerA2.UpsertPeer(proto.NodeInfo{
		ID:          peerB2.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "upgrade-peer-b2",
		PublicKey:   peerB2.SelfPublicKeyBase64(),
		NATType:     proto.NATEasyCone,
		Online:      true,
		Endpoints:   []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB2.UDPPort()), Kind: "lan"}},
	})
	peerA2.MagicSock().InvalidatePeerDirect(peerB2.SelfNodeID())

	ptyStream2, ptyResp2, err := peerA2.OpenPeerStream(ctx, peerB2.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		SessionID:        "peer-pty-test-session",
		ClientInstanceID: "peer-pty-test-client",
		AttachMode:       proto.PTYAttachCreate,
		Cols:             80,
		Rows:             24,
		Term:             "xterm-256color",
	})
	if err != nil {
		t.Fatalf("OpenPeerStream(PEER_PTY) punch-upgrade failed: %v", err)
	}
	_ = ptyStream2.Close()
	if !isDirectMeshRoute(ptyResp2.RouteKind) {
		t.Fatalf("expected punch-assisted StreamPeerPTY upgrade to land on LinkDirect, got %s", ptyResp2.RouteKind)
	}
}

func TestMagicSockReadFromReusesDeadlineTimer(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ms, err := NewMagicSock(0, "node-timer-test", pub, priv, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ms.Close()

	sender, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()

	dst := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: ms.UDPPort()}
	buf := make([]byte, 128)

	// 1. Expired deadline returns os.ErrDeadlineExceeded cleanly via reused timer
	_ = ms.SetReadDeadline(time.Now().Add(25 * time.Millisecond))
	if _, _, err := ms.ReadFrom(buf); !os.IsTimeout(err) {
		t.Fatalf("expected timeout error on expired read deadline, got %v", err)
	}
	firstTimer := ms.readTimer
	if firstTimer == nil {
		t.Fatal("expected readTimer to be initialized after blocking deadline wait")
	}

	// 2. Subsequent deadline-bounded reads reuse the exact same *time.Timer instance
	for i := 0; i < 5; i++ {
		_ = ms.SetReadDeadline(time.Now().Add(2 * time.Second))
		go func(idx int) {
			time.Sleep(5 * time.Millisecond)
			_, _ = sender.WriteToUDP([]byte(fmt.Sprintf("quic-pkt-%d", idx)), dst)
		}(i)
		n, _, rerr := ms.ReadFrom(buf)
		if rerr != nil {
			t.Fatalf("ReadFrom iteration %d failed: %v", i, rerr)
		}
		if string(buf[:n]) != fmt.Sprintf("quic-pkt-%d", i) {
			t.Fatalf("unexpected payload %q", string(buf[:n]))
		}
		if ms.readTimer != firstTimer {
			t.Fatal("expected MagicSock.ReadFrom to reuse existing *time.Timer without reallocating")
		}
	}
}

func TestParseDarwinIOBlockStorageDiskstats(t *testing.T) {
	realisticAppleSiliconIOreg := `+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000b96, registered, matched, active, busy 0 (0 ms), retain 6>
    {
    }

+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000b97, registered, matched, active, busy 0 (0 ms), retain 6>
    {
      "Statistics" = {"Operations (Write)"=0,"Bytes (Read)"=0,"Total Time (Read)"=0,"Total Time (Write)"=0,"Bytes (Write)"=0,"Operations (Read)"=0}
    }

+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7, registered, matched, active, busy 0 (33 ms), retain 8>
  | {
  |   "IOClass" = "IOBlockStorageDriver"
  |   "Statistics" = {"Operations (Write)"=1849201,"Latency Time (Write)"=0,"Bytes (Read)"=48192839168,"Errors (Write)"=0,"Total Time (Read)"=19283746500,"Latency Time (Read)"=0,"Total Time (Write)"=28374651200,"Bytes (Write)"=73829104640,"Operations (Read)"=2918273}
  | }
  | 
  +-o APPLE SSD AP1024Z Media  <class IOMedia, id 0x100000af8, registered, matched, active, busy 0 (33 ms), retain 17>
    | {
    |   "Whole" = Yes
    |   "BSD Name" = "disk0"
    | }
    +-o IOGUIDPartitionScheme  <class IOGUIDPartitionScheme, id 0x100000afd>
      +-o Container@2  <class IOMedia, id 0x100000b02>
        | {
        |   "BSD Name" = "disk0s2"
        | }
        +-o AppleAPFSMedia  <class AppleAPFSMedia, id 0x100000b0b>
          | {
          |   "BSD Name" = "disk3"
          | }

+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x1000687ff, registered, matched, active, busy 0 (26 ms), retain 8>
  | {
  |   "Statistics" = {
  |     "Bytes (Read)" = 1048576
  |     "Bytes (Write)" = 524288
  |     "Operations (Read)" = 64
  |     "Operations (Write)" = 32
  |     "Total Time (Read)" = 15000000
  |     "Total Time (Write)" = 9000000
  |   }
  | }
`

	got := parseDarwinIOBlockStorageDiskstats(realisticAppleSiliconIOreg)
	if len(got) != 2 {
		t.Fatalf("expected 2 active diskstats lines (skipping empty & 0-byte drivers), got %d: %+v", len(got), got)
	}
	want0 := fmt.Sprintf("1 0 disk0 2918273 0 %d 19283 1849201 0 %d 28374 0 0 0", 48192839168/512, 73829104640/512)
	if got[0] != want0 {
		t.Fatalf("diskstats[0] = %q, want %q", got[0], want0)
	}
	want1 := "1 1 disk1 64 0 2048 15 32 0 1024 9 0 0 0"
	if got[1] != want1 {
		t.Fatalf("diskstats[1] = %q, want %q", got[1], want1)
	}

	// Verify a single 0-byte driver is retained when no active driver exists
	allZero := `+-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x1>
  {
    "Statistics" = {"Bytes (Read)"=0,"Bytes (Write)"=0,"Operations (Read)"=0,"Operations (Write)"=0,"Total Time (Read)"=0,"Total Time (Write)"=0}
  }`
	zeroLines := parseDarwinIOBlockStorageDiskstats(allZero)
	if len(zeroLines) != 1 || zeroLines[0] != "1 0 disk0 0 0 0 0 0 0 0 0 0 0 0" {
		t.Fatalf("unexpected all-zero diskstats fallback: %+v", zeroLines)
	}
}

func TestParsePSDirectProcesses(t *testing.T) {
	var b strings.Builder
	b.WriteString("    1 Ss     0.4   18432 /sbin/launchd\n")
	b.WriteString("  412 R+   185.6  614400 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper (Renderer)\n")
	b.WriteString("  518 S     22.5  131072 /usr/sbin/sshd\n")
	b.WriteString("  519 S     22.5  262144 /Applications/Warp.app/Contents/MacOS/stable\n")
	b.WriteString("   88 I      1.2       0 [kworker/u16:2-events_unbound]\n")
	for i := 0; i < 70; i++ {
		fmt.Fprintf(&b, "%5d S      0.1    %4d /usr/bin/worker-%d\n", 1000+i, 1000+i, i)
	}

	procs := parsePSDirectProcesses(b.String())
	if len(procs) != 64 {
		t.Fatalf("expected top 64 processes cap, got %d", len(procs))
	}
	if procs[0].PID != 412 || procs[0].Name != "Google Chrome Helper (Renderer)" || procs[0].State != "R+" || procs[0].CPUPercent != 185.6 || procs[0].RSSKilobytes != 614400 {
		t.Fatalf("unexpected top process[0]: %+v", procs[0])
	}
	// Tie-break equal %cpu (22.5) by higher RSS descending
	if procs[1].PID != 519 || procs[1].Name != "stable" || procs[2].PID != 518 || procs[2].Name != "sshd" {
		t.Fatalf("unexpected tie-break order: [1]=%+v [2]=%+v", procs[1], procs[2])
	}
	if procs[3].PID != 88 || procs[3].Name != "[kworker/u16:2-events_unbound]" {
		t.Fatalf("expected Linux kernel worker name preserved intact, got %+v", procs[3])
	}
}

func TestSubSecondMonotonicUptimeAndContainersFrames(t *testing.T) {
	c := newMetricsCollector()
	u1 := c.currentUptime()
	time.Sleep(15 * time.Millisecond)
	u2 := c.currentUptime()
	time.Sleep(15 * time.Millisecond)
	u3 := c.currentUptime()

	if !(u2 > u1 && u3 > u2) {
		t.Fatalf("expected strictly increasing sub-second monotonic uptime: u1=%f u2=%f u3=%f", u1, u2, u3)
	}
	if u3-u1 >= 2.0 {
		t.Fatalf("unexpected uptime jump over 30ms: u1=%f u3=%f", u1, u3)
	}

	// 1. Not installed
	notInst := collectContainersFrameWith("boot-1", 5, 42.5, "", func(time.Duration, string, ...string) (string, error) {
		t.Fatal("runner must not be called when cli is empty")
		return "", nil
	})
	if notInst.State != "notInstalled" || notInst.Message != "未安装 Docker / OrbStack" {
		t.Fatalf("unexpected notInstalled frame: %+v", notInst)
	}

	// 2. Engine not running
	stopped := collectContainersFrameWith("boot-1", 5, 42.5, "/opt/homebrew/bin/docker", func(time.Duration, string, ...string) (string, error) {
		return "", fmt.Errorf("Cannot connect to the Docker daemon")
	})
	if stopped.State != "unavailable" || stopped.Message != "容器引擎未运行" {
		t.Fatalf("unexpected unavailable frame: %+v", stopped)
	}

	// 3. Engine running with empty container list -> emits explicit "containerList":[]
	emptyRunning := collectContainersFrameWith("boot-1", 5, 42.5, "/opt/homebrew/bin/docker", func(_ time.Duration, _ string, args ...string) (string, error) {
		if len(args) > 0 && args[0] == "stats" {
			t.Fatal("stats must not be invoked when container list is empty")
		}
		return "\n", nil
	})
	var emptyBuf bytes.Buffer
	if err := writeSM2Frame(&emptyBuf, emptyRunning); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(emptyBuf.String(), `"state":"available"`) || !strings.Contains(emptyBuf.String(), `"containerList":[]`) {
		t.Fatalf("expected available frame with explicit empty containerList, got %s", emptyBuf.String())
	}

	// 4. Engine running with active containers -> collects both ps and stats
	active := collectContainersFrameWith("boot-1", 10, 47.5, "/opt/homebrew/bin/docker", func(_ time.Duration, _ string, args ...string) (string, error) {
		if args[0] == "ps" {
			return "{\"ID\":\"c1\",\"Names\":\"redis\",\"State\":\"running\",\"Status\":\"Up 1h\"}\n", nil
		}
		if args[0] == "stats" {
			return "{\"ID\":\"c1\",\"Name\":\"redis\",\"CPUPerc\":\"2.5%\",\"MemUsage\":\"32MiB / 1GiB\",\"MemPerc\":\"3.1%\"}\n", nil
		}
		return "", fmt.Errorf("unexpected args: %v", args)
	})
	if active.State != "available" || len(active.ContainerList) != 1 || len(active.ContainerStats) != 1 {
		t.Fatalf("unexpected active containers frame: %+v", active)
	}
}
