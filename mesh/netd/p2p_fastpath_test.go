package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestPathTierSelectionPreventsSlowWANOverwritingFastLAN(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("keygen: %v", err)
	}
	ms, err := NewMagicSock(0, "node-self", pub, priv, nil, nil)
	if err != nil {
		t.Fatalf("NewMagicSock: %v", err)
	}
	defer ms.Close()

	lanAddr := &net.UDPAddr{IP: net.IPv4(192, 168, 10, 5), Port: 51820}
	wanAddr := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 88), Port: 51820}

	now := time.Now()
	// 1. LAN PONG arrives with 1ms RTT
	n1 := ms.registerSentNonce("peer-a")
	ms.peerMu.Lock()
	ms.peers["peer-a"].sentNonces[n1] = now.Add(-1 * time.Millisecond).UnixNano()
	ms.peerMu.Unlock()
	_ = ms.recordLearnedAddr("peer-a", lanAddr, nil, true, n1, now)

	got, _, ok := ms.VerifiedUDPAddr("peer-a", time.Minute)
	if !ok || !udpAddrEqual(got, lanAddr) {
		t.Fatalf("expected LAN addr %v, got %v (ok=%v)", lanAddr, got, ok)
	}

	// 2. Late WAN hairpin PONG arrives 45ms later -> MUST NOT overwrite 1ms LAN path!
	n2 := ms.registerSentNonce("peer-a")
	ms.peerMu.Lock()
	ms.peers["peer-a"].sentNonces[n2] = now.Add(-45 * time.Millisecond).UnixNano()
	ms.peerMu.Unlock()
	_ = ms.recordLearnedAddr("peer-a", wanAddr, nil, true, n2, now.Add(45*time.Millisecond))

	gotAfter, _, ok := ms.VerifiedUDPAddr("peer-a", time.Minute)
	if !ok || !udpAddrEqual(gotAfter, lanAddr) {
		t.Fatalf("slow WAN hairpin %v must NOT overwrite fast LAN %v (got %v)", wanAddr, lanAddr, gotAfter)
	}

	// 3. Conversely, if WAN arrived first (45ms) and LAN arrives second (2ms), LAN MUST take over!
	n3 := ms.registerSentNonce("peer-b")
	ms.peerMu.Lock()
	ms.peers["peer-b"].sentNonces[n3] = now.Add(-45 * time.Millisecond).UnixNano()
	ms.peerMu.Unlock()
	_ = ms.recordLearnedAddr("peer-b", wanAddr, nil, true, n3, now)

	n4 := ms.registerSentNonce("peer-b")
	ms.peerMu.Lock()
	ms.peers["peer-b"].sentNonces[n4] = now.Add(-2 * time.Millisecond).UnixNano()
	ms.peerMu.Unlock()
	_ = ms.recordLearnedAddr("peer-b", lanAddr, nil, true, n4, now.Add(5*time.Millisecond))

	gotB, _, ok := ms.VerifiedUDPAddr("peer-b", time.Minute)
	if !ok || !udpAddrEqual(gotB, lanAddr) {
		t.Fatalf("expected fast LAN %v to replace slower WAN %v, got %v", lanAddr, wanAddr, gotB)
	}
}

func TestExpandPunchTargetsPriorityAndExtendedStride(t *testing.T) {
	eps := []proto.CandidateEndpoint{
		{Addr: "198.51.100.10:40000", Kind: "stun4", Stride: 2},
		{Addr: "198.51.100.10:51820", Kind: "upnp"},
		{Addr: "[2001:db8::1]:51820", Kind: "ipv6"},
		{Addr: "192.168.1.20:51820", Kind: "lan"},
	}
	targets, stunBase := expandPunchTargets(eps, proto.NATSequentialSymmetric)
	if len(targets) < 40 {
		t.Fatalf("expected expanded sequential targets (-8..+32 + static), got %d", len(targets))
	}
	// First target must be LAN, second IPv6, third UPnP
	if targets[0].String() != "192.168.1.20:51820" {
		t.Fatalf("expected LAN candidate first, got %s", targets[0].String())
	}
	if targets[1].String() != "[2001:db8::1]:51820" {
		t.Fatalf("expected IPv6 candidate second, got %s", targets[1].String())
	}
	if len(stunBase) < 2 {
		t.Fatalf("expected both UPnP and STUN4 in stunBase, got %d", len(stunBase))
	}
}

func TestDirectOnlyBlocksRelayFallback(t *testing.T) {
	dirA := t.TempDir()
	daemonA, err := NewDaemon(t.Context(), Config{StateDir: dirA, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer daemonA.Close()
	if err := daemonA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	pubB, _, _ := ed25519.GenerateKey(rand.Reader)
	daemonA.UpsertPeer(proto.NodeInfo{
		ID:        "peer-direct-only",
		Name:      "PeerB",
		PublicKey: encodeBase64Std(pubB),
		Online:    true,
		Endpoints: []proto.CandidateEndpoint{}, // no direct endpoints
	})
	// Configure a fake relay so HasRelay() would be true if DirectOnly were ignored
	daemonA.magicsock.ConfigureRelay("http://127.0.0.1:1", "fake-token", daemonA.SelfNodeID())

	// Enable DirectOnly
	st, err := daemonA.UpdateNetPreferences(context.Background(), proto.NetPreferences{
		EnablePortMap:    false,
		EnablePublicSTUN: false,
		DirectOnly:       true,
	})
	if err != nil || !st.NetPrefs.DirectOnly {
		t.Fatalf("UpdateNetPreferences failed: %v, status=%+v", err, st.NetPrefs)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _, dialErr := daemonA.OpenPeerStream(ctx, "peer-direct-only", proto.StreamOpenRequest{Kind: proto.StreamPingDiag})
	if dialErr == nil || !strings.Contains(dialErr.Error(), "仅允许 P2P 直连") {
		t.Fatalf("expected DirectOnly error blocking relay, got: %v", dialErr)
	}
}

func TestConnPeerPTYHotMigratesFromRelayToDirectWithoutDroppingShell(t *testing.T) {
	daemonA, daemonB, _, sockB := newTestPeerPair(t, time.Second)

	owner := proto.UserInfo{ID: "user-hot-migrate", Username: "migrator", Role: proto.RoleUser}
	daemonA.SetOwnerUserForTest(owner)
	daemonB.SetOwnerUserForTest(owner)
	enableHostPTYOnDaemon(t, sockB)

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	daemonA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", daemonA.SelfNodeID())
	daemonB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", daemonB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	daemonB.UpsertPeer(proto.NodeInfo{
		ID: daemonA.SelfNodeID(), OwnerUserID: owner.ID, Name: "migrate-peer-a",
		PublicKey: daemonA.SelfPublicKeyBase64(), NATType: proto.NATHardSymmetric, Online: true,
	})
	daemonA.UpsertPeer(proto.NodeInfo{
		ID: daemonB.SelfNodeID(), OwnerUserID: owner.ID, Name: "migrate-peer-b",
		PublicKey: daemonB.SelfPublicKeyBase64(), NATType: proto.NATHardSymmetric, Online: true,
		AllowHostPTY: true,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	peerID := daemonB.SelfNodeID()
	stream := openNetdPeerPTY(t, ctx, daemonA, peerID)
	start := nextConnPeerPTYRoute(t, stream, peerID)
	if start.Kind != proto.RouteMeshRelay {
		t.Fatalf("initial PTY route = %+v, want relay", start)
	}
	fw := frame.NewWriter(stream)
	beforeCmd := "export MIGRATE_GUARD=SHELL_SURVIVED_HOT_SWITCH; printf 'BEFORE_%s\\n' 'MIGRATE_TOKEN'\n"
	afterCmd := "printf 'AFTER_%s\\n' \"$MIGRATE_GUARD\" && exit 0\n"
	if runtime.GOOS == "windows" {
		beforeCmd = "$env:MIGRATE_GUARD='SHELL_SURVIVED_HOT_SWITCH'; Write-Output ('BEFORE_' + 'MIGRATE_TOKEN')\r\n"
		afterCmd = "Write-Output ('AFTER_' + $env:MIGRATE_GUARD); exit 0\r\n"
	}
	if err := fw.WriteData([]byte(beforeCmd)); err != nil {
		t.Fatalf("write relay PTY input: %v", err)
	}
	waitConnPeerPTYOutput(t, stream, "BEFORE_MIGRATE_TOKEN")
	if relayedPackets.Load() == 0 {
		t.Fatal("no traffic reached the relay server")
	}

	addrB := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: daemonB.UDPPort()}
	daemonA.tryUpgradeToDirect(ctx, peerID, addrB)
	if lt, _ := daemonA.activePeerLink(peerID); lt != linkDirect {
		t.Fatalf("active Mesh link = %s after upgrade, want direct", lt)
	}
	upgraded := nextConnPeerPTYRoute(t, stream, peerID)
	if upgraded.Kind != proto.RouteMeshDirect && upgraded.Kind != proto.RouteLAN {
		t.Fatalf("updated PTY route = %+v, want direct Mesh or LAN", upgraded)
	}

	if err := fw.WriteData([]byte(afterCmd)); err != nil {
		t.Fatalf("write direct PTY input: %v", err)
	}
	waitConnPeerPTYOutput(t, stream, "AFTER_SHELL_SURVIVED_HOT_SWITCH")
	assertConnPeerPTYExit(t, stream, 0)
}
