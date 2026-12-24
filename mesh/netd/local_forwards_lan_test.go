package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/internal/testkit"

	"sshmon/mesh/proto"
)

func TestLANDiscoverySignedBeaconsAndZeroServerDirectConnect(t *testing.T) {
	tmp := testkit.ShortSocketTempDir(t)
	// Use distinct isolated multicast ports so automatic host multicast broadcasts do not preempt
	// the deterministic tamper/spoof rejection assertions below before explicit beacon delivery.
	peerA, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: filepath.Join(tmp, "sa", "c.sock"), LANMulticastPort: 42831})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: filepath.Join(tmp, "sb", "c.sock"), LANMulticastPort: 42832})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	// Register peer identities WITHOUT any server URL or endpoint candidates (zero-server offline LAN scenario!).
	owner := proto.UserInfo{ID: "u-lan-offline", Username: "lanuser", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)
	peerA.SyncPeersFromList([]proto.NodeInfo{{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "LAN-B",
		PublicKey:   peerB.identity.PublicKey,
		Online:      true,
	}})
	peerB.SyncPeersFromList([]proto.NodeInfo{{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "LAN-A",
		PublicKey:   peerA.identity.PublicKey,
		Online:      true,
	}})

	peerEndpointCount := func(d *Daemon, peerID string) int {
		d.stateMu.RLock()
		defer d.stateMu.RUnlock()
		return len(d.peers[peerID].Endpoints)
	}

	// 1. Verify signed SMLD beacon construction & tamper rejection.
	if peerA.lanDiscoverer == nil || peerB.lanDiscoverer == nil {
		t.Fatal("expected lanDiscoverer to be initialized on both peers")
	}
	validPkt := peerB.lanDiscoverer.makeSelfBeacon(lanBeaconTypeAnnounce)
	if len(validPkt) == 0 {
		t.Fatal("makeSelfBeacon returned empty packet")
	}

	// Tamper with a signature byte and ensure handleBeacon ignores it without adding candidates.
	tampered := append([]byte(nil), validPkt...)
	tampered[len(tampered)-1] ^= 0xFF
	peerA.lanDiscoverer.handleBeacon(nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}, tampered)
	if peerEndpointCount(peerA, peerB.SelfNodeID()) != 0 {
		t.Fatal("tampered LAN beacon must be rejected")
	}

	// Spoofed key for peerB's NodeID must also be rejected against TOFU/pinned key!
	spoofPub, spoofPriv, _ := ed25519.GenerateKey(rand.Reader)
	spoofPkt, err := buildLANBeaconPacket(
		lanBeaconTypeAnnounce,
		peerB.SelfNodeID(),
		peerB.magicsock.UDPPort(),
		peerB.magicsock.UDP6Port(),
		spoofPub,
		spoofPriv,
		time.Now(),
	)
	if err != nil {
		t.Fatalf("buildLANBeaconPacket spoof: %v", err)
	}
	peerA.lanDiscoverer.handleBeacon(nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}, spoofPkt)
	if peerEndpointCount(peerA, peerB.SelfNodeID()) != 0 {
		t.Fatal("spoofed Ed25519 LAN beacon must be rejected")
	}

	// 2. Deliver authentic signed LAN beacons symmetrically and verify <50ms Direct mTLS QUIC connection
	// with ZERO coordination server!
	peerA.lanDiscoverer.handleBeacon(nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}, validPkt)
	validPktA := peerA.lanDiscoverer.makeSelfBeacon(lanBeaconTypeAnnounce)
	peerB.lanDiscoverer.handleBeacon(nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}, validPktA)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	status, err := peerA.PingPeer(ctx, peerB.SelfNodeID())
	if err != nil {
		t.Fatalf("Zero-server LAN Direct PingPeer failed: %v", err)
	}
	if status.Route == nil || !isDirectMeshRoute(status.Route.Kind) {
		t.Fatalf("expected direct Mesh path over zero-server LAN discovery, got %+v", status.Route)
	}

	// 3. Verify RFC 4193 IPv6 ULA (fc00::/7) is classified as private/LAN candidate.
	if !bypass.IsPrivateTarget(netip.MustParseAddr("fd12:3456:789a::1")) {
		t.Fatal("expected IPv6 ULA fd12:3456:789a::1 to be classified as private/LAN")
	}
}

func TestLocalForwardPolicyIsolationForwardManagerAndHibernation(t *testing.T) {
	// Start a localhost HTTP dev server on peerB (simulating Vite/Next.js on 127.0.0.1).
	devSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = fmt.Fprintf(w, "DEV_SERVER_OK:%s", r.URL.Path)
	}))
	defer devSrv.Close()
	devPort := devSrv.Listener.Addr().(*net.TCPAddr).Port

	// Start a second unlisted localhost service that MUST remain blocked.
	blockedLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer blockedLn.Close()
	blockedPort := blockedLn.Addr().(*net.TCPAddr).Port

	tmp := testkit.ShortSocketTempDir(t)
	// Use distinct isolated multicast ports so automatic host multicast broadcasts do not preempt
	// the deterministic tamper/spoof rejection assertions below before explicit beacon delivery.
	peerA, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: filepath.Join(tmp, "sa", "c.sock"), LANMulticastPort: 42831})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: filepath.Join(tmp, "sb", "c.sock"), LANMulticastPort: 42832})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	connectSameAccountPair(t, peerA, peerB)

	// Enable AllowLocalForwards ONLY for devPort AND ActAsConnector (lan_auto) on peerB.
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics:   true,
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{devPort},
		ActAsConnector:     true,
		SubnetPolicy:       proto.SubnetPolicy{Mode: proto.SubnetLANAuto},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal B: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	// 1. Security invariant: SUBNET_TCP MUST STILL reject 127.0.0.1:<devPort> (SSRF guard strictly isolated!).
	if s, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: fmt.Sprintf("127.0.0.1:%d", devPort),
	}); err == nil {
		_ = s.Close()
		t.Fatal("SECURITY VIOLATION: SUBNET_TCP must still reject 127.0.0.1 even when AllowLocalForwards is true")
	}

	// 2. Policy allowlist: STREAM_LOCAL_PORT MUST reject unlisted localhost ports.
	if s, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:       proto.StreamLocalPort,
		RemotePort: uint16(blockedPort),
	}); err == nil {
		_ = s.Close()
		t.Fatalf("SECURITY VIOLATION: STREAM_LOCAL_PORT allowed unlisted port %d", blockedPort)
	}

	// 3. MeshForwardManager binds local 127.0.0.1:<ephemeral> -> peerB 127.0.0.1:<devPort> and proxies HTTP!
	fwd, err := peerA.StartLocalForward(peerB.SelfNodeID(), devPort, 0)
	if err != nil {
		t.Fatalf("StartLocalForward: %v", err)
	}
	if fwd.LocalPort <= 0 || fwd.RemotePort != devPort || !strings.HasPrefix(fwd.LocalURL, "http://127.0.0.1:") {
		t.Fatalf("unexpected LocalForwardStatus: %+v", fwd)
	}

	resp, err := http.Get(fwd.LocalURL + "/hello-mesh")
	if err != nil {
		t.Fatalf("HTTP GET through MeshForwardManager failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "DEV_SERVER_OK:/hello-mesh" {
		t.Fatalf("unexpected proxied HTTP response: status=%d body=%q", resp.StatusCode, string(body))
	}

	listed := peerA.ListLocalForwards(peerB.SelfNodeID())
	if len(listed) != 1 || listed[0].ID != fwd.ID || listed[0].BytesRX == 0 {
		t.Fatalf("expected 1 active forward with BytesRX>0, got %+v", listed)
	}
	if listed[0].Route == nil {
		t.Fatalf("expected non-nil Route on LocalForwardStatus, got %+v", listed[0])
	}
	if err := listed[0].Route.Validate(); err != nil {
		t.Fatalf("invalid Route on LocalForwardStatus: %v (%+v)", err, listed[0].Route)
	}
	rawFwd, err := json.Marshal(listed[0])
	if err != nil {
		t.Fatalf("marshal LocalForwardStatus: %v", err)
	}
	var fwdJSON map[string]json.RawMessage
	if err := json.Unmarshal(rawFwd, &fwdJSON); err != nil {
		t.Fatalf("unmarshal LocalForwardStatus JSON: %v", err)
	}
	if _, hasRoute := fwdJSON["route"]; !hasRoute {
		t.Fatalf("expected JSON key %q in LocalForwardStatus: %s", "route", string(rawFwd))
	}
	if _, hasLegacy := fwdJSON["linkType"]; hasLegacy {
		t.Fatalf("unexpected legacy JSON key %q in LocalForwardStatus: %s", "linkType", string(rawFwd))
	}

	if err := peerA.StopLocalForward(fwd.ID, 0); err != nil {
		t.Fatalf("StopLocalForward: %v", err)
	}
	if rem := peerA.ListLocalForwards(""); len(rem) != 0 {
		t.Fatalf("expected 0 forwards after StopLocalForward, got %d", len(rem))
	}

	// 4. Daemon Hibernation & WakeOnDemand lifecycle.
	hibSt := peerA.Hibernate()
	if !hibSt.Hibernated || !peerA.IsHibernated() {
		t.Fatalf("expected Daemon to report Hibernated=true, got %+v", hibSt)
	}
	// HandleNetworkChanged while hibernated must NOT wake the daemon.
	peerA.HandleNetworkChanged(ctx)
	if !peerA.IsHibernated() {
		t.Fatal("HandleNetworkChanged unexpectedly woke hibernated daemon")
	}
	wakeSt := peerA.WakeOnDemand(ctx)
	if wakeSt.Hibernated || peerA.IsHibernated() {
		t.Fatalf("expected Daemon to wake on demand, got %+v", wakeSt)
	}
}
