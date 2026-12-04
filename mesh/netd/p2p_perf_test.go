package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"net/netip"
	"net/url"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestRegisterSentNonceRetainsFreshDuringBirthdayBurst(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ms, err := NewMagicSock(0, "node-nonce-test", pub, priv, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ms.Close()

	// 1. Register 20 fresh static-candidate nonces, then fire 400 Birthday burst nonces (> old 128 wipe threshold).
	var freshStatic [20][12]byte
	for i := range freshStatic {
		freshStatic[i] = ms.registerSentNonce("peer-burst")
	}
	for i := 0; i < 400; i++ {
		_ = ms.registerSentNonce("peer-burst")
	}

	ms.peerMu.Lock()
	ps := ms.peers["peer-burst"]
	if ps == nil {
		ms.peerMu.Unlock()
		t.Fatal("missing peer state")
	}
	if len(ps.sentNonces) != 420 {
		ms.peerMu.Unlock()
		t.Fatalf("expected all 420 nonces retained across Birthday burst, got %d", len(ps.sentNonces))
	}
	for i, n := range freshStatic {
		if _, ok := ps.sentNonces[n]; !ok {
			ms.peerMu.Unlock()
			t.Fatalf("fresh static nonce #%d was prematurely wiped during Birthday burst", i)
		}
	}

	// 2. Inject 100 expired (>15s old) nonces and push past sentNonceMaxEntries (1024):
	// expired nonces must be evicted first while recent fresh nonces remain intact.
	staleTime := time.Now().Add(-(sentNonceMaxAge + 5*time.Second)).UnixNano()
	var staleList [100][12]byte
	for i := range staleList {
		staleList[i][0] = 0xCC
		staleList[i][1] = byte(i)
		ps.sentNonces[staleList[i]] = staleTime
		ps.nonceOrder = append(ps.nonceOrder, staleList[i])
	}
	ms.peerMu.Unlock()

	var lastNonce [12]byte
	for i := 0; i < sentNonceMaxEntries-420+50; i++ {
		lastNonce = ms.registerSentNonce("peer-burst")
	}

	ms.peerMu.Lock()
	defer ms.peerMu.Unlock()
	if len(ps.sentNonces) > sentNonceMaxEntries {
		t.Fatalf("sentNonces exceeded cap %d: got %d", sentNonceMaxEntries, len(ps.sentNonces))
	}
	for i, sn := range staleList {
		if _, exists := ps.sentNonces[sn]; exists {
			t.Fatalf("stale nonce #%d should have been pruned once exceeding %d", i, sentNonceMaxEntries)
		}
	}
	// Verify the newest nonce registered at the end of the burst is still present.
	if _, ok := ps.sentNonces[lastNonce]; !ok {
		t.Fatal("expected newest nonce to be retained after pruning")
	}
}

func TestMagicSockLockFreeAuxIndexZeroAllocAndSafeRefCounting(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ms, err := NewMagicSock(0, "node-aux-test", pub, priv, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ms.Close()

	// 1. No active aux sockets initially.
	dst4 := &net.UDPAddr{IP: net.IP{203, 0, 113, 10}, Port: 51820}
	if ms.HasActiveAuxSockets() {
		t.Fatal("expected HasActiveAuxSockets() == false before any aux socket is pinned")
	}

	// 2. Zero-alloc IPv4 normalization returns the exact same pointer for canonical 4-byte IPv4.
	if got := normalizeUDPAddrForIPv4Socket(true, dst4); got != dst4 {
		t.Fatalf("expected zero-alloc pointer identity for canonical IPv4 addr, got %p vs %p", got, dst4)
	}
	mappedV6 := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 10), Port: 51820} // 16-byte ::ffff:203.0.113.10
	normMapped := normalizeUDPAddrForIPv4Socket(true, mappedV6)
	if len(normMapped.IP) != net.IPv4len || normMapped.Port != 51820 {
		t.Fatalf("expected 4-byte unmapped IPv4 addr, got %v (len=%d)", normMapped, len(normMapped.IP))
	}

	// 3. Ref-counted pinnedAux + auxUDPAddr isolation: switching peer bestAddr must NOT close an aux
	// socket while a live QUIC connection still holds a RetainAuxForAddr reference.
	rawAuxConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	aux := newAuxSocket(rawAuxConn)
	auxIsClosed := func(a *auxSocket) bool {
		select {
		case <-a.closed:
			return true
		default:
			return false
		}
	}
	auxPeerAddr := &net.UDPAddr{IP: net.IP{203, 0, 113, 20}, Port: 41000}
	nAux := ms.registerSentNonce("peer-aux")
	ms.recordLearnedAddr("peer-aux", auxPeerAddr, aux, true, nAux, time.Now())
	// Release the simulated probe goroutine's initial owner ref now that ps.pinnedAux holds a ref.
	aux.release()

	if !ms.HasActiveAuxSockets() {
		t.Fatal("expected HasActiveAuxSockets() == true after pinning aux socket")
	}
	pktAddr := aux.packetAddr(auxPeerAddr)
	if pktAddr.Network() != "udp-aux" || displayRemoteAddr(pktAddr) != auxPeerAddr.String() {
		t.Fatalf("unexpected auxUDPAddr formatting: net=%q str=%q display=%q", pktAddr.Network(), pktAddr.String(), displayRemoteAddr(pktAddr))
	}

	retained := ms.RetainAuxForAddr("peer-aux", auxPeerAddr)
	if retained != aux {
		t.Fatalf("expected RetainAuxForAddr to return pinned aux, got %v", retained)
	}

	// Upgrade peer to a primary-socket LAN address: ps.pinnedAux is replaced, but aux must STAY OPEN
	// until the live QUIC connection finishes draining and calls ReleaseAux.
	lanAddr := &net.UDPAddr{IP: net.IP{192, 168, 1, 50}, Port: 41000}
	nLan := ms.registerSentNonce("peer-aux")
	ms.recordLearnedAddr("peer-aux", lanAddr, nil, true, nLan, time.Now())

	if auxIsClosed(aux) {
		t.Fatal("pinnedAux was abruptly closed while still retained by a live QUIC connection!")
	}
	if !ms.HasActiveAuxSockets() {
		t.Fatal("expected HasActiveAuxSockets() == true while draining QUIC conn retains aux")
	}

	// Once QUIC conn finishes draining and calls ReleaseAux, aux closes cleanly.
	ms.ReleaseAux(retained)
	if !auxIsClosed(aux) {
		t.Fatal("expected aux socket to close cleanly after final ReleaseAux")
	}
	if ms.HasActiveAuxSockets() {
		t.Fatal("expected HasActiveAuxSockets() == false after final aux release")
	}
}

func TestMagicSockDiscoWorkerOffloadDoesNotBlockQUIC(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	lookupGate := make(chan struct{})
	var lookupStarted atomic.Bool
	ms, err := NewMagicSock(0, "node-disco-offload", pub, priv, func(nodeID string) (ed25519.PublicKey, bool) {
		lookupStarted.Store(true)
		<-lookupGate
		return nil, false
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		close(lookupGate)
		_ = ms.Close()
	}()

	sender, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()

	dst := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: ms.UDPPort()}

	// Flood 16 SMDC Disco packets whose worker goroutines will block inside lookupGate.
	fakePub, fakePriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	fakeSender := &MagicSock{selfID: "peer-slow", pubKey: fakePub, privKey: fakePriv}
	var nonce [12]byte
	discoPkt := fakeSender.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
	for i := 0; i < 16; i++ {
		if _, err := sender.WriteToUDP(discoPkt, dst); err != nil {
			t.Fatalf("send disco packet: %v", err)
		}
	}

	// Immediately send a QUIC datagram (non-SMDC payload): readUDPLoop must deliver it without waiting
	// for the blocked Disco workers!
	quicPayload := []byte("QUIC-1RTT-INTERACTIVE-KEYSTROKE")
	if _, err := sender.WriteToUDP(quicPayload, dst); err != nil {
		t.Fatalf("send quic payload: %v", err)
	}

	_ = ms.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	buf := make([]byte, 256)
	n, _, err := ms.ReadFrom(buf)
	if err != nil {
		t.Fatalf("ReadFrom stalled behind Disco processing: %v", err)
	}
	if string(buf[:n]) != string(quicPayload) {
		t.Fatalf("unexpected payload %q", string(buf[:n]))
	}
}

func TestDirectQUICConfigDisablesPMTUD(t *testing.T) {
	directCfg := directQUICConfig()
	if directCfg.DisablePathMTUDiscovery {
		t.Fatal("expected directQUICConfig().DisablePathMTUDiscovery == false now that MagicSock implements OOBCapablePacketConn + DF")
	}
	if directCfg.InitialPacketSize != 1200 {
		t.Fatalf("expected directQUICConfig().InitialPacketSize == 1200, got %d", directCfg.InitialPacketSize)
	}
	relayCfg := relayQUICConfig()
	if !relayCfg.DisablePathMTUDiscovery {
		t.Fatal("expected relayQUICConfig().DisablePathMTUDiscovery == true to prevent SMUR/Relay PMTUD blackholes")
	}
	if relayCfg.InitialPacketSize != 1200 {
		t.Fatalf("expected relayQUICConfig().InitialPacketSize == 1200, got %d", relayCfg.InitialPacketSize)
	}
}

func startMockSSH2BannerServer(t *testing.T) (int, func()) {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock ssh2: %v", err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.WriteString(conn, "SSH-2.0-OpenSSH_9.6_test\r\n")
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()
	port := ln.Addr().(*net.TCPAddr).Port
	return port, func() {
		_ = ln.Close()
		<-done
	}
}

func TestStreamHostSSHPrefersDirectAndDialPolicies(t *testing.T) {
	if !streamPrefersDirect(proto.StreamHostSSH) {
		t.Fatal("expected streamPrefersDirect(StreamHostSSH) == true")
	}
	if !streamPrefersDirect(proto.StreamPeerPTY) || !streamPrefersDirect(proto.StreamSubnetTCP) || !streamPrefersDirect(proto.StreamPeerSFTP) {
		t.Fatal("expected PEER_PTY, SUBNET_TCP, PEER_SFTP to prefer direct")
	}
	if streamPrefersDirect(proto.StreamPingDiag) || streamPrefersDirect(proto.StreamPeerMetrics) {
		t.Fatal("expected PING_DIAG and PEER_METRICS not to force synchronous direct upgrade")
	}

	peerLAN := proto.NodeInfo{
		ID:        "peer-lan",
		Endpoints: []proto.CandidateEndpoint{{Addr: "192.168.1.10:41234", Kind: "lan"}},
	}
	resumableFreshPol := resolveStreamDialPolicy(proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "sess-1"}, peerLAN, true, false)
	if !resumableFreshPol.resumablePTY || resumableFreshPol.coldHeadStart < 500*time.Millisecond || resumableFreshPol.coldHeadStart > time.Second || resumableFreshPol.relayUpgradeWait <= 0 {
		t.Fatalf("unexpected fresh resumable PEER_PTY policy: %+v", resumableFreshPol)
	}
	resumableReattachPol := resolveStreamDialPolicy(proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "sess-1", ResumeOffset: 4096}, peerLAN, true, false)
	if !resumableReattachPol.resumablePTY || resumableReattachPol.coldHeadStart > 300*time.Millisecond || resumableReattachPol.relayUpgradeWait != 0 {
		t.Fatalf("unexpected reattach resumable PEER_PTY policy: %+v", resumableReattachPol)
	}
	hostSSHPol := resolveStreamDialPolicy(proto.StreamOpenRequest{Kind: proto.StreamHostSSH}, peerLAN, true, false)
	if hostSSHPol.resumablePTY || !hostSSHPol.preferDirect || hostSSHPol.relayUpgradeWait <= 0 || hostSSHPol.coldHeadStart > 1500*time.Millisecond {
		t.Fatalf("unexpected HOST_SSH policy: %+v", hostSSHPol)
	}

	// End-to-end verification: HOST_SSH synchronously upgrades an active LinkRelay conn to LinkDirect!
	sshPort, stopSSH := startMockSSH2BannerServer(t)
	defer stopSSH()

	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	owner := proto.UserInfo{ID: "user-hostssh-direct", Username: "heidi", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hostssh-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})
	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hostssh-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// Hold an active LinkRelay connection via PEER_METRICS first.
	mStream, mResp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerMetrics})
	if err != nil || mResp.LinkType != proto.LinkRelay {
		t.Fatalf("expected initial LinkRelay metrics stream, got resp=%+v err=%v", mResp, err)
	}
	defer mStream.Close()

	// Warm peerA's VerifiedUDPAddr for peerB while activeConns is still LinkRelay.
	directUDP := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	peerA.MagicSock().peerMu.Lock()
	ps := peerA.MagicSock().ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = directUDP
	ps.lastPong = time.Now()
	ps.rttNano = int64(2 * time.Millisecond)
	peerA.MagicSock().peerMu.Unlock()

	hostStream, hostResp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH})
	if err != nil {
		t.Fatalf("OpenPeerStream(HOST_SSH) failed: %v", err)
	}
	defer hostStream.Close()

	if hostResp.LinkType != proto.LinkDirect {
		t.Fatalf("expected HOST_SSH to synchronously upgrade from LinkRelay to LinkDirect, got %s", hostResp.LinkType)
	}
	if hostStream.LinkType() != proto.LinkDirect {
		t.Fatalf("expected trackedStream.LinkType() == LinkDirect, got %s", hostStream.LinkType())
	}
}

func TestBridgeControlExposesTruthfulLinkTypeHeader(t *testing.T) {
	sshPort, stopSSH := startMockSSH2BannerServer(t)
	defer stopSSH()

	bindIP, hasNonLoopback := findLocalNonLoopbackIPv4()
	var echoTarget string
	if hasNonLoopback {
		echoTarget, _ = startEchoTCPServer(t, bindIP)
	}

	peerA, peerB, sockA, _ := newTestPeerPair(t, time.Second)
	owner := proto.UserInfo{ID: "user-link-hdr", Username: "ivan", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)

	subnetPol := proto.SubnetPolicy{Mode: proto.SubnetNone}
	if hasNonLoopback {
		subnetPol = proto.SubnetPolicy{Mode: proto.SubnetCustomList, AllowedRules: []string{echoTarget}}
	}
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort,
		ActAsConnector:   hasNonLoopback,
		SubnetPolicy:     subnetPol,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	// Start without direct endpoints so bridges truthfully report X-SSHMon-Link-Type: relay.
	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hdr-a",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})
	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: owner.ID,
		Name:        "hdr-b",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		NATType:     proto.NATHardSymmetric,
		Online:      true,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// 1. Relay HOST_SSH bridge header
	bcHostRelay, err := dialControlBridge(ctx, sockA, "/v1/bridge/host-ssh?peer="+url.QueryEscape(peerB.SelfNodeID()))
	if err != nil {
		t.Fatalf("dial host-ssh bridge (relay): %v", err)
	}
	if got := bcHostRelay.headers.Get(bridgeLinkTypeHeader); got != string(proto.LinkRelay) {
		_ = bcHostRelay.Close()
		t.Fatalf("expected X-SSHMon-Link-Type=%q on relay host-ssh bridge, got %q", proto.LinkRelay, got)
	}
	_ = bcHostRelay.Close()

	// 2. Relay PTY bridge header
	bcPTYRelay, err := dialControlBridge(ctx, sockA, "/v1/bridge/pty?peer="+url.QueryEscape(peerB.SelfNodeID())+"&sessionId=hdr-sess-1")
	if err != nil {
		t.Fatalf("dial pty bridge (relay): %v", err)
	}
	if got := bcPTYRelay.headers.Get(bridgeLinkTypeHeader); got != string(proto.LinkRelay) {
		_ = bcPTYRelay.Close()
		t.Fatalf("expected X-SSHMon-Link-Type=%q on relay pty bridge, got %q", proto.LinkRelay, got)
	}
	_ = NewPTYFrameWriter(bcPTYRelay).WriteClose()
	_ = bcPTYRelay.Close()

	// 3. Upgrade to Direct and verify X-SSHMon-Link-Type: direct on /v1/bridge/pty, /v1/bridge/host-ssh, /v1/bridge/tcp!
	directUDP := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	peerA.MagicSock().peerMu.Lock()
	ps := peerA.MagicSock().ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = directUDP
	ps.lastPong = time.Now()
	ps.rttNano = int64(time.Millisecond)
	peerA.MagicSock().peerMu.Unlock()

	bcHostDirect, err := dialControlBridge(ctx, sockA, "/v1/bridge/host-ssh?peer="+url.QueryEscape(peerB.SelfNodeID()))
	if err != nil {
		t.Fatalf("dial host-ssh bridge (direct): %v", err)
	}
	if got := bcHostDirect.headers.Get(bridgeLinkTypeHeader); got != string(proto.LinkDirect) {
		_ = bcHostDirect.Close()
		t.Fatalf("expected X-SSHMon-Link-Type=%q on direct host-ssh bridge, got %q", proto.LinkDirect, got)
	}
	_ = bcHostDirect.Close()

	bcPTYDirect, err := dialControlBridge(ctx, sockA, "/v1/bridge/pty?peer="+url.QueryEscape(peerB.SelfNodeID())+"&sessionId=hdr-sess-2")
	if err != nil {
		t.Fatalf("dial pty bridge (direct): %v", err)
	}
	if got := bcPTYDirect.headers.Get(bridgeLinkTypeHeader); got != string(proto.LinkDirect) {
		_ = bcPTYDirect.Close()
		t.Fatalf("expected X-SSHMon-Link-Type=%q on direct pty bridge, got %q", proto.LinkDirect, got)
	}
	_ = NewPTYFrameWriter(bcPTYDirect).WriteClose()
	_ = bcPTYDirect.Close()

	if hasNonLoopback {
		q := url.Values{}
		q.Set("peer", peerB.SelfNodeID())
		q.Set("target", echoTarget)
		bcTCPDirect, err := dialControlBridge(ctx, sockA, "/v1/bridge/tcp?"+q.Encode())
		if err != nil {
			t.Fatalf("dial tcp bridge (direct): %v", err)
		}
		if got := bcTCPDirect.headers.Get(bridgeLinkTypeHeader); got != string(proto.LinkDirect) {
			_ = bcTCPDirect.Close()
			t.Fatalf("expected X-SSHMon-Link-Type=%q on direct tcp bridge, got %q", proto.LinkDirect, got)
		}
		_ = bcTCPDirect.Close()
	}
}

func TestDirectToBetterTierDirectUpgradeAndHotMigration(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// 1. Open an initial direct QUIC connection, then simulate that it was established over
	// a Tier-2 WAN hairpin endpoint so activeConns[peerB] has pathTier=2.
	stream1, resp1, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPingDiag})
	if err != nil || resp1.LinkType != proto.LinkDirect {
		t.Fatalf("initial direct stream failed: resp=%+v err=%v", resp1, err)
	}
	_ = stream1.Close()

	wanAddr := &net.UDPAddr{IP: net.IP{203, 0, 113, 99}, Port: 55555}
	lanAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	v6Addr := &net.UDPAddr{IP: net.ParseIP("2001:db8::42"), Port: 55555}

	peerA.connMu.Lock()
	cur := peerA.activeConns[peerB.SelfNodeID()]
	if cur == nil {
		peerA.connMu.Unlock()
		t.Fatal("expected active direct connection")
	}
	cur.pathTier = 2
	cur.remoteUDP = wanAddr
	cur.remoteAddr = wanAddr.String()
	peerA.connMu.Unlock()

	// Verify pure upgrade predicate across all tier combinations.
	if !shouldUpgradeExistingConn(cur, lanAddr, false) {
		t.Fatal("expected Tier-2 WAN -> Tier-0 LAN to qualify for direct upgrade")
	}
	if !shouldUpgradeExistingConn(cur, v6Addr, false) {
		t.Fatal("expected Tier-2 WAN -> Tier-1 IPv6 to qualify for direct upgrade")
	}
	if shouldUpgradeExistingConn(cur, wanAddr, false) {
		t.Fatal("expected Tier-2 primary -> Tier-2 primary not to trigger redundant upgrade")
	}
	cur.usesAux = true
	if !shouldUpgradeExistingConn(cur, wanAddr, false) {
		t.Fatal("expected Tier-2 aux -> Tier-2 primary to qualify for direct upgrade")
	}
	cur.usesAux = false

	// 2. Subscribe via both internal subscribeConnUpgrade and exported SubscribePeerLinkUpgrade.
	upCh1, unsub1 := peerA.subscribeConnUpgrade(peerB.SelfNodeID(), cur)
	defer unsub1()
	upCh2, unsub2 := peerA.SubscribePeerLinkUpgrade(peerB.SelfNodeID(), proto.LinkDirect, wanAddr.String())
	defer unsub2()

	// Simulate MagicSock verifying a fast Tier-0 LAN path and firing onDirectReady.
	peerA.MagicSock().peerMu.Lock()
	ps := peerA.MagicSock().ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = lanAddr
	ps.bestTier = 0
	ps.lastPong = time.Now()
	ps.rttNano = int64(3 * time.Millisecond)
	peerA.MagicSock().peerMu.Unlock()

	peerA.onDirectReady(peerB.SelfNodeID(), lanAddr, 3*time.Millisecond)

	for idx, ch := range []<-chan struct{}{upCh1, upCh2} {
		select {
		case <-ch:
		case <-time.After(3 * time.Second):
			t.Fatalf("subscriber #%d was not notified on Tier-2 -> Tier-0 LinkDirect upgrade", idx+1)
		}
	}

	peerA.connMu.Lock()
	upgraded := peerA.activeConns[peerB.SelfNodeID()]
	peerA.connMu.Unlock()
	if upgraded == nil || upgraded == cur {
		t.Fatal("expected activeConns to be replaced with new Tier-0 LAN direct connection")
	}
	if upgraded.pathTier != 0 {
		t.Fatalf("expected upgraded pathTier == 0 (LAN), got %d", upgraded.pathTier)
	}
	if shouldUpgradeExistingConn(upgraded, wanAddr, false) {
		t.Fatal("must NEVER downgrade Tier-0 LAN to Tier-2 WAN")
	}

	st := peerA.GetPeerStatus(peerB.SelfNodeID())
	if st.RTTMillis <= 0 || st.RTTUpdatedAt <= 0 {
		t.Fatalf("expected fresh RTTMillis and RTTUpdatedAt after direct upgrade, got rtt=%d updatedAt=%d", st.RTTMillis, st.RTTUpdatedAt)
	}
}

func TestUDPBypassGuardAtomicsConcurrencyAndIdleFirstProbe(t *testing.T) {
	t0 := time.Now()
	var clockNs atomic.Int64
	clockNs.Store(t0.UnixNano())

	g := udpBypassGuard{
		now: func() time.Time { return time.Unix(0, clockNs.Load()) },
	}
	wan := &net.UDPAddr{IP: net.IPv4(1, 1, 1, 1), Port: 3478}
	g.OnBindStateChanged(true)

	// Idle socket bound at T0 sends its first probe burst at T0 + 30s:
	// CheckBlackhole 100ms later MUST NOT false-trip because the window starts at firstProbeAt!
	tFirstBurst := t0.Add(bypassBlackholeWindow + 5*time.Second)
	clockNs.Store(tFirstBurst.UnixNano())
	for i := 0; i < bypassMinProbesForHole; i++ {
		g.OnSendResult(wan, nil, true)
	}
	clockNs.Store(tFirstBurst.Add(100 * time.Millisecond).UnixNano())
	if tripped, _ := g.CheckBlackhole(); tripped {
		t.Fatal("idle bound socket false-tripped blackhole 100ms after first probe burst")
	}
	// After bypassBlackholeWindow elapses since firstProbeAt with 0 rx, it MUST trip cleanly.
	clockNs.Store(tFirstBurst.Add(bypassBlackholeWindow + time.Second).UnixNano())
	if tripped, reason := g.CheckBlackhole(); !tripped || reason == "" {
		t.Fatalf("expected blackhole detection after window since first probe, got tripped=%v reason=%q", tripped, reason)
	}

	// Concurrent atomic hot-path stress test under -race.
	g.Reset()
	g.now = nil
	g.OnBindStateChanged(true)
	var wg sync.WaitGroup
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 200; i++ {
				g.OnSendResult(wan, nil, i%5 == 0)
				if i%3 == 0 {
					g.OnReceive(wan)
				}
				if i%50 == 0 {
					_, _ = g.CheckBlackhole()
				}
			}
		}()
	}
	wg.Wait()
	if g.rxSinceBind.Load() == 0 {
		t.Fatal("expected atomic rxSinceBind counter > 0 after concurrent receives")
	}
}

func TestPingPeerWithOptionsPreferCachedAndPubKeyCache(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	// Verify O(1) decoded pubkey cache lookup matches peerB's public key.
	cachedPub, ok := peerA.lookupPeerPublicKey(peerB.SelfNodeID())
	if !ok || !cachedPub.Equal(peerB.SelfPublicKey()) {
		t.Fatalf("lookupPeerPublicKey cache mismatch: ok=%v", ok)
	}
	foundPeer, ok := peerA.findSameAccountPeerByPubKey(peerB.SelfPublicKey())
	if !ok || foundPeer.ID != peerB.SelfNodeID() {
		t.Fatalf("findSameAccountPeerByPubKey O(1) cache lookup failed: ok=%v id=%q", ok, foundPeer.ID)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Establish active direct connection via initial PingPeer.
	st1, err := peerA.PingPeer(ctx, peerB.SelfNodeID())
	if err != nil {
		t.Fatalf("PingPeer failed: %v", err)
	}
	if st1.LinkType != proto.LinkDirect || st1.RTTMillis <= 0 || st1.RTTUpdatedAt <= 0 {
		t.Fatalf("unexpected PingPeer status: %+v", st1)
	}

	// Inject a distinct fresh Disco keepalive RTT (42ms) into MagicSock; PingPeerWithOptions(..., preferCached=true)
	// must return it immediately without opening a PING_DIAG stream.
	peerA.MagicSock().peerMu.Lock()
	ps := peerA.MagicSock().ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	ps.lastPong = time.Now()
	ps.rttNano = int64(42 * time.Millisecond)
	peerA.MagicSock().peerMu.Unlock()

	stCached, err := peerA.PingPeerWithOptions(ctx, peerB.SelfNodeID(), true, 15*time.Second)
	if err != nil {
		t.Fatalf("PingPeerWithOptions(preferCached=true) failed: %v", err)
	}
	if stCached.RTTMillis != 42 {
		t.Fatalf("expected cached Disco RTT=42ms without PING_DIAG churn, got %dms", stCached.RTTMillis)
	}
	if stCached.RTTUpdatedAt <= 0 {
		t.Fatalf("expected non-zero RTTUpdatedAt, got %d", stCached.RTTUpdatedAt)
	}

	// Verify RemovePeerLocal cleans up the pubkey cache indexes too.
	peerA.RemovePeerLocal(peerB.SelfNodeID())
	if _, ok := peerA.lookupPeerPublicKey(peerB.SelfNodeID()); ok {
		t.Fatal("expected lookupPeerPublicKey to return false after RemovePeerLocal")
	}
	if _, ok := peerA.findSameAccountPeerByPubKey(peerB.SelfPublicKey()); ok {
		t.Fatal("expected findSameAccountPeerByPubKey to return false after RemovePeerLocal")
	}
	_ = fmt.Sprintf("verified %d", stCached.RTTMillis)
}

func TestRejectedWorseTierPongDoesNotPoisonActiveDirectRTT(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Establish active Tier-0 LAN LinkDirect connection to peerB.
	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPingDiag})
	if err != nil || resp.LinkType != proto.LinkDirect {
		t.Fatalf("expected initial direct stream, got resp=%+v err=%v", resp, err)
	}
	_ = stream.Close()

	lanAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	wanAddr := &net.UDPAddr{IP: net.IP{203, 0, 113, 77}, Port: 51820}

	now := time.Now()
	msA := peerA.MagicSock()
	msA.peerMu.Lock()
	ps := msA.ensurePeerStateLocked(peerB.SelfNodeID())
	ps.bestAddr = lanAddr
	ps.bestTier = 0
	ps.lastPong = now
	ps.rttNano = int64(2 * time.Millisecond)
	var wanNonce [12]byte
	wanNonce[0] = 0x55
	ps.sentNonces[wanNonce] = now.Add(-350 * time.Millisecond).UnixNano()
	msA.peerMu.Unlock()

	peerA.updatePeerLinkMetaAt(peerB.SelfNodeID(), proto.LinkDirect, lanAddr.String(), 2, now, "")

	// Deliver a slower rejected Tier-2 WAN PONG (350 ms): must NOT overwrite bestAddr or poison active LAN RTT!
	msA.recordLearnedAddr(peerB.SelfNodeID(), wanAddr, nil, true, wanNonce, now)
	time.Sleep(60 * time.Millisecond)

	st := peerA.GetPeerStatus(peerB.SelfNodeID())
	if st.RTTMillis != 2 {
		t.Fatalf("rejected WAN Tier-2 PONG poisoned active LAN RTT: got %dms, want 2ms", st.RTTMillis)
	}

	// Verify a legitimate keepalive PONG on the active LAN addr (5 ms) still refreshes RTT cleanly.
	later := now.Add(100 * time.Millisecond)
	msA.peerMu.Lock()
	var lanNonce [12]byte
	lanNonce[0] = 0x66
	ps.sentNonces[lanNonce] = later.Add(-5 * time.Millisecond).UnixNano()
	msA.peerMu.Unlock()

	msA.recordLearnedAddr(peerB.SelfNodeID(), lanAddr, nil, true, lanNonce, later)
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if peerA.GetPeerStatus(peerB.SelfNodeID()).RTTMillis == 5 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if got := peerA.GetPeerStatus(peerB.SelfNodeID()).RTTMillis; got != 5 {
		t.Fatalf("expected active LAN keepalive PONG to refresh RTT to 5ms, got %dms", got)
	}
}

func TestBirthdayAuxReleasedAutomaticallyOnIdleQUICClose(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	rawAuxConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	aux := newAuxSocket(rawAuxConn)
	msA := peerA.MagicSock()
	// Clear any primary-socket prewarm from connectSameAccountPair so Birthday aux is the winning path.
	msA.InvalidatePeerDirect(peerB.SelfNodeID())
	go msA.readUDPLoop(aux.conn, aux)

	targetUDP := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	nAux := msA.registerSentNonce(peerB.SelfNodeID())
	msA.recordLearnedAddr(peerB.SelfNodeID(), targetUDP, aux, true, nAux, time.Now())
	// Release probe owner's initial ref so only ps.pinnedAux owns aux right now.
	aux.release()
	if !msA.HasActiveAuxSockets() {
		t.Fatal("precondition failed: expected Birthday aux to be pinned before OpenPeerStream")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Open a stream over the Birthday-aux-backed QUIC connection and close the stream so the conn sits idle.
	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPingDiag})
	if err != nil || resp.LinkType != proto.LinkDirect {
		t.Fatalf("expected direct aux QUIC stream, got resp=%+v err=%v", resp, err)
	}
	_ = stream.Close()

	peerA.connMu.Lock()
	entry := peerA.activeConns[peerB.SelfNodeID()]
	peerA.connMu.Unlock()
	if entry == nil || !entry.usesAux || entry.onClose == nil {
		t.Fatalf("expected active Birthday-aux conn entry with onClose hook, got %+v", entry)
	}

	// Clear ps.pinnedAux (simulating subsequent direct path invalidation/switch) while the QUIC conn is idle:
	// aux must remain open as long as the QUIC conn is alive.
	msA.InvalidatePeerDirect(peerB.SelfNodeID())
	select {
	case <-aux.closed:
		t.Fatal("aux socket closed prematurely while idle QUIC connection was still alive")
	default:
	}

	// Simulate natural QUIC termination (MaxIdleTimeout / remote close) without calling startDrain/Close/Logout.
	_ = entry.conn.CloseWithError(0, "simulated idle timeout")

	select {
	case <-aux.closed:
	case <-time.After(2 * time.Second):
		t.Fatal("aux socket leaked after idle QUIC connection terminated naturally")
	}

	// Verify entry was also evicted from activeConns and no active aux sockets remain.
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		peerA.connMu.Lock()
		cur := peerA.activeConns[peerB.SelfNodeID()]
		peerA.connMu.Unlock()
		if cur == nil && !msA.HasActiveAuxSockets() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("expected evicted activeConn and HasActiveAuxSockets()==false after idle QUIC close (hasActive=%v)", msA.HasActiveAuxSockets())
}

func TestBirthdayAuxAndPrimaryQUICCoexistOnSameRemoteAddr(t *testing.T) {
	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)

	rawAuxConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	aux := newAuxSocket(rawAuxConn)
	msA := peerA.MagicSock()
	msA.InvalidatePeerDirect(peerB.SelfNodeID())
	go msA.readUDPLoop(aux.conn, aux)

	targetUDP := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: peerB.UDPPort()}
	nAux := msA.registerSentNonce(peerB.SelfNodeID())
	msA.recordLearnedAddr(peerB.SelfNodeID(), targetUDP, aux, true, nAux, time.Now())
	aux.release()

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// 1. Open a long-lived PEER_METRICS stream over the Birthday aux QUIC connection to targetUDP.
	auxStream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerMetrics})
	if err != nil || resp.LinkType != proto.LinkDirect {
		t.Fatalf("expected direct aux PEER_METRICS stream, got resp=%+v err=%v", resp, err)
	}
	defer auxStream.Close()

	peerA.connMu.Lock()
	auxEntry := peerA.activeConns[peerB.SelfNodeID()]
	peerA.connMu.Unlock()
	if auxEntry == nil || !auxEntry.usesAux {
		t.Fatalf("expected active aux conn entry, got %+v", auxEntry)
	}
	if st := peerA.GetPeerStatus(peerB.SelfNodeID()); st.RemoteAddr != targetUDP.String() {
		t.Fatalf("expected clean IP:port remoteAddr without #aux suffix, got %q want %q", st.RemoteAddr, targetUDP.String())
	}

	// 2. Now receive a primary-socket PONG from the EXACT SAME remote IP:port (targetUDP).
	// Primary upgrade must succeed cleanly WITHOUT hijacking or breaking the live draining auxStream!
	nPrimary := msA.registerSentNonce(peerB.SelfNodeID())
	msA.recordLearnedAddr(peerB.SelfNodeID(), targetUDP, nil, true, nPrimary, time.Now())

	deadline := time.Now().Add(4 * time.Second)
	var primaryEntry *peerConnEntry
	for time.Now().Before(deadline) {
		peerA.connMu.Lock()
		cur := peerA.activeConns[peerB.SelfNodeID()]
		peerA.connMu.Unlock()
		if cur != nil && cur != auxEntry && cur.linkType == proto.LinkDirect && !cur.usesAux {
			primaryEntry = cur
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if primaryEntry == nil {
		t.Fatal("expected primary-socket direct QUIC connection to upgrade on the exact same remote IP:port")
	}

	// 3. Verify the draining aux QUIC connection is STILL healthy and delivers fresh data on auxStream!
	_ = auxStream.SetReadDeadline(time.Now().Add(3 * time.Second))
	line, err := auxStream.br.ReadString('\n')
	if err != nil || len(line) == 0 {
		t.Fatalf("draining aux QUIC stream broke when primary upgraded on same remote IP:port: line=%q err=%v", line, err)
	}

	// 4. Verify new streams use the primary QUIC connection cleanly while aux is still open.
	pingStream, pingResp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPingDiag})
	if err != nil || pingResp.LinkType != proto.LinkDirect {
		t.Fatalf("expected primary direct PING_DIAG stream, got resp=%+v err=%v", pingResp, err)
	}
	if pingStream.entry != primaryEntry {
		t.Fatalf("expected new stream on primaryEntry, got %+v", pingStream.entry)
	}
	_ = pingStream.Close()

	// 5. Close the last draining stream on auxEntry -> aux socket closes cleanly and releases its FD!
	_ = auxStream.Close()
	select {
	case <-aux.closed:
	case <-time.After(3 * time.Second):
		t.Fatal("expected draining aux socket to close cleanly after last stream closed")
	}
	if msA.HasActiveAuxSockets() {
		t.Fatal("expected HasActiveAuxSockets() == false after draining aux closed")
	}
}

func TestSelectDualSTUNSamplesConsensusAndAdvertisedEndpoint(t *testing.T) {
	srv1 := netip.MustParseAddrPort("180.171.50.28:52227")
	srv2 := netip.MustParseAddrPort("180.171.50.28:52227")
	proxied := netip.MustParseAddrPort("68.64.130.24:36986")
	pubMatch := netip.MustParseAddrPort("180.171.50.28:52227")

	// 1. One proxied/anomalous public STUN + one matching public STUN -> stays easy_cone and advertises server STUN!
	a, b, adv := selectDualSTUNSamples(srv1, srv2, []netip.AddrPort{proxied, pubMatch})
	nat, stride := ClassifyDualSTUN(a, b, false)
	if nat != proto.NATEasyCone || stride != 0 {
		t.Fatalf("expected easy_cone when a secondary-IP STUN confirms server STUN, got nat=%s stride=%d (a=%v b=%v)", nat, stride, a, b)
	}
	if adv != srv1 {
		t.Fatalf("expected advertised endpoint to prefer server STUN %v, got %v", srv1, adv)
	}

	// 2. Carrier CGNAT (Destination-IP-Dependent Symmetric): server STUN ports match, ALL secondary-IP STUNs differ!
	cgnatSrv := netip.MustParseAddrPort("183.193.182.65:14437")
	cgnatPub1 := netip.MustParseAddrPort("183.193.182.65:14117")
	cgnatPub2 := netip.MustParseAddrPort("183.193.182.65:15902")
	a, b, adv = selectDualSTUNSamples(cgnatSrv, cgnatSrv, []netip.AddrPort{cgnatPub1, cgnatPub2})
	nat, _ = ClassifyDualSTUN(a, b, false)
	if nat != proto.NATHardSymmetric {
		t.Fatalf("expected Destination-IP-Dependent CGNAT to classify as hard_symmetric, got %s", nat)
	}
	if adv != cgnatSrv {
		t.Fatalf("expected advertised endpoint to remain server STUN %v (not third-party), got %v", cgnatSrv, adv)
	}

	// 3. No public STUN replies + sequential stride on server STUN1/STUN2 -> sequential_symmetric advertising latest port (mapped2).
	seq1 := netip.MustParseAddrPort("180.173.75.114:2374")
	seq2 := netip.MustParseAddrPort("180.173.75.114:2373")
	a, b, adv = selectDualSTUNSamples(seq1, seq2, nil)
	nat, stride = ClassifyDualSTUN(a, b, false)
	if nat != proto.NATSequentialSymmetric || stride != -1 || adv != seq2 {
		t.Fatalf("expected sequential_symmetric stride=-1 adv=%v, got nat=%s stride=%d adv=%v", seq2, nat, stride, adv)
	}
}

func TestRelayRecoveryIntervalBackoffProgression(t *testing.T) {
	want := []time.Duration{
		5 * time.Second,
		10 * time.Second,
		20 * time.Second,
		30 * time.Second,
		30 * time.Second,
	}
	for i, exp := range want {
		if got := relayRecoveryInterval(i); got != exp {
			t.Fatalf("relayRecoveryInterval(%d) = %v, want %v", i, got, exp)
		}
	}
}
