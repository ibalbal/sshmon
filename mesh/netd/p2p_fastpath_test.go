package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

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
	daemonA, err := NewDaemon(Config{StateDir: dirA, UDPPort: 0})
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

func TestPersistentPTYHotMigratesFromRelayToDirectWithoutDroppingShell(t *testing.T) {
	shortTmp, err := os.MkdirTemp("/tmp", "sm-mig-*")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(shortTmp) })
	dirA := filepath.Join(shortTmp, "a")
	dirB := filepath.Join(shortTmp, "b")
	sockA := filepath.Join(shortTmp, "a.sock")
	sockB := filepath.Join(shortTmp, "b.sock")

	daemonA, err := NewDaemon(Config{StateDir: dirA, ControlSocket: sockA, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer daemonA.Close()

	daemonB, err := NewDaemon(Config{StateDir: dirB, ControlSocket: sockB, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer daemonB.Close()

	if err := daemonA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}
	if err := daemonB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	// Same-account ownership with NO initial direct endpoints, connected via mock Relay server!
	owner := &proto.UserInfo{ID: "user-hot-migrate", Username: "migrator", Role: proto.RoleUser}
	daemonA.stateMu.Lock()
	daemonA.session.User = owner
	daemonA.stateMu.Unlock()
	daemonB.stateMu.Lock()
	daemonB.session.User = owner
	daemonB.stateMu.Unlock()
	enableHostPTYOnDaemon(t, sockB)

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	daemonA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", daemonA.SelfNodeID())
	daemonB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", daemonB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	daemonB.UpsertPeer(proto.NodeInfo{
		ID:          daemonA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "migrate-peer-a",
		PublicKey:   daemonA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})
	daemonA.UpsertPeer(proto.NodeInfo{
		ID:           daemonB.SelfNodeID(),
		OwnerUserID:  owner.ID,
		Name:         "migrate-peer-b",
		PublicKey:    daemonB.SelfPublicKeyBase64(),
		NATType:      proto.NATHardSymmetric,
		Online:       true,
		AllowHostPTY: true,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	defer inR.Close()
	defer inW.Close()

	var outBuf syncBuffer
	doneCh := make(chan struct {
		code int
		err  error
	}, 1)

	go func() {
		code, rerr := RunAttachPTYWithSession(ctx, sockA, daemonB.SelfNodeID(), "hot-migrate-session-1", inR, &outBuf)
		doneCh <- struct {
			code int
			err  error
		}{code: code, err: rerr}
	}()

	// Write a command over the REAL LinkRelay PTY stream and verify execution
	time.Sleep(400 * time.Millisecond)
	beforeCmd := "export MIGRATE_GUARD=SHELL_SURVIVED_HOT_SWITCH; printf 'BEFORE_%s\\n' 'MIGRATE_TOKEN'\n"
	afterCmd := "printf 'AFTER_%s\\n' \"$MIGRATE_GUARD\" && exit 0\n"
	if runtime.GOOS == "windows" {
		beforeCmd = "$env:MIGRATE_GUARD='SHELL_SURVIVED_HOT_SWITCH'; Write-Output ('BEFORE_' + 'MIGRATE_TOKEN')\r\n"
		afterCmd = "Write-Output ('AFTER_' + $env:MIGRATE_GUARD); exit 0\r\n"
	}
	_, _ = inW.Write([]byte(beforeCmd))
	waitForOutputOrDone(t, &outBuf, doneCh, "BEFORE_MIGRATE_TOKEN", 8*time.Second)
	if lt, _ := daemonA.ActivePeerLink(daemonB.SelfNodeID()); lt != proto.LinkRelay {
		t.Fatalf("expected active link to be LinkRelay before upgrade, got %s", lt)
	}
	if relayedPackets.Load() == 0 {
		t.Fatalf("expected initial PTY traffic to traverse relay server")
	}

	// Now promote peer B from LinkRelay -> LinkDirect on Daemon A!
	// This must trigger PTYFrameMigrate -> 0ms reattach onto LinkDirect without killing the shell or losing MIGRATE_GUARD!
	addrB := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: daemonB.UDPPort()}
	daemonA.tryUpgradeToDirect(ctx, daemonB.SelfNodeID(), addrB)
	if lt, _ := daemonA.ActivePeerLink(daemonB.SelfNodeID()); lt != proto.LinkDirect {
		t.Fatalf("expected active link to become LinkDirect after upgrade, got %s", lt)
	}

	// Give the 0ms hot-migration a moment to reattach onto LinkDirect, then verify the SAME shell & env var survived!
	time.Sleep(300 * time.Millisecond)
	_, _ = inW.Write([]byte(afterCmd))
	waitForOutputOrDone(t, &outBuf, doneCh, "AFTER_SHELL_SURVIVED_HOT_SWITCH", 8*time.Second)

	select {
	case res := <-doneCh:
		if res.err != nil || res.code != 0 {
			t.Fatalf("expected clean exit 0 after hot migration, got code=%d err=%v out=%q", res.code, res.err, outBuf.String())
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for migrated PTY to exit; output=%q", outBuf.String())
	}
}

type syncBuffer struct {
	mu  chan struct{}
	buf bytes.Buffer
}

func (b *syncBuffer) lock() {
	if b.mu == nil {
		b.mu = make(chan struct{}, 1)
	}
	b.mu <- struct{}{}
}

func (b *syncBuffer) unlock() { <-b.mu }

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.lock()
	defer b.unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.lock()
	defer b.unlock()
	return b.buf.String()
}

func waitForOutputOrDone(t *testing.T, buf *syncBuffer, doneCh <-chan struct {
	code int
	err  error
}, substr string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if strings.Contains(buf.String(), substr) {
			return
		}
		select {
		case res := <-doneCh:
			t.Fatalf("PTY attach exited early (code=%d err=%v) before seeing %q; output=%q", res.code, res.err, substr, buf.String())
		default:
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %q in PTY output: %q", substr, buf.String())
}
