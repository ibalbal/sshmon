package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"

	"github.com/quic-go/quic-go"
)

func TestOOBCapablePacketConnAndSyntheticAddrMapping(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ms, err := NewMagicSock(0, "node-oob-self", pub, priv, nil, nil)
	if err != nil {
		t.Fatalf("NewMagicSock: %v", err)
	}
	defer ms.Close()

	// Compile-time & runtime verification that *MagicSock implements quic.OOBCapablePacketConn.
	var oobConn quic.OOBCapablePacketConn = ms
	if _, err := oobConn.SyscallConn(); err != nil {
		t.Fatalf("SyscallConn failed: %v", err)
	}

	// Verify synthetic Relay *net.UDPAddr round-trip encoding/decoding.
	const peerID = "node-peer-relay-42"
	synth := relayUDPAddr(peerID)
	if synth == nil || !isRelayAddr(synth) {
		t.Fatalf("expected synthetic relay UDPAddr, got %+v", synth)
	}
	gotID, ok := extractRelayNodeID(synth)
	if !ok || gotID != peerID {
		t.Fatalf("extractRelayNodeID(%v) = (%q, %v), want (%q, true)", synth, gotID, ok, peerID)
	}
	converted := ms.toOOBUDPAddr(RelayAddr{NodeID: peerID})
	gotID2, ok2 := extractRelayNodeID(converted)
	if !ok2 || gotID2 != peerID {
		t.Fatalf("toOOBUDPAddr(RelayAddr) = %v -> (%q, %v)", converted, gotID2, ok2)
	}

	// Verify auxiliary socket zone round-trip encoding/decoding.
	encZone := encodeAuxZone("en0", 77)
	origZone, auxID, isAux := decodeAuxZone(encZone)
	if !isAux || origZone != "en0" || auxID != 77 {
		t.Fatalf("decodeAuxZone(%q) = (%q, %d, %v), want (en0, 77, true)", encZone, origZone, auxID, isAux)
	}
	encNoOrig := encodeAuxZone("", 9)
	origZone2, auxID2, isAux2 := decodeAuxZone(encNoOrig)
	if !isAux2 || origZone2 != "" || auxID2 != 9 {
		t.Fatalf("decodeAuxZone(%q) = (%q, %d, %v), want ('', 9, true)", encNoOrig, origZone2, auxID2, isAux2)
	}
}

func TestPathAwareQUICMTUAndSMURFragmentationAndMultiRegion(t *testing.T) {
	// 1. Path-aware QUIC MTU config: Relay disables PMTUD (keeping RFC 9000 1200B minimum while SMUR
	// slices >1120B datagrams into <=1120B inner chunks so outer IPv4/IPv6 UDP stays < 1280B), while
	// Direct enables DPLPMTUD up to 1452B.
	relayCfg := relayQUICConfig()
	if !relayCfg.DisablePathMTUDiscovery || relayCfg.InitialPacketSize > 1200 {
		t.Fatalf("Relay QUIC config must disable PMTUD and cap InitialPacketSize <= 1200, got DisablePMTUD=%v InitialPacketSize=%d",
			relayCfg.DisablePathMTUDiscovery, relayCfg.InitialPacketSize)
	}
	if udpRelayMaxInnerPayload > 1120 {
		t.Fatalf("SMUR max inner payload must be <= 1120B, got %d", udpRelayMaxInnerPayload)
	}
	const maxOuterIPv6SMUR = 40 + 8 + 6 + relayHeaderSize*2 + udpRelayTokenSize + 4 + udpRelayMaxInnerPayload
	if maxOuterIPv6SMUR > 1280 {
		t.Fatalf("outer IPv6 SMUR datagram size %d exceeds 1280B IPv6 minimum MTU", maxOuterIPv6SMUR)
	}
	directCfg := directQUICConfig()
	if directCfg.DisablePathMTUDiscovery {
		t.Fatalf("Direct QUIC config must enable DPLPMTUD, got DisablePathMTUDiscovery=true")
	}
	srvCfg := serverQUICConfig()
	if srvCfg.GetConfigForClient == nil {
		t.Fatal("serverQUICConfig must provide path-aware GetConfigForClient")
	}
	relSrvCfg, err := srvCfg.GetConfigForClient(&quic.ClientHelloInfo{RemoteAddr: relayUDPAddr("peer-r")})
	if err != nil || !relSrvCfg.DisablePathMTUDiscovery || relSrvCfg.InitialPacketSize > 1200 {
		t.Fatalf("serverQUICConfig(Relay) failed: err=%v DisablePMTUD=%v InitialPacketSize=%d",
			err, relSrvCfg.DisablePathMTUDiscovery, relSrvCfg.InitialPacketSize)
	}
	dirSrvCfg, err := srvCfg.GetConfigForClient(&quic.ClientHelloInfo{
		RemoteAddr: &net.UDPAddr{IP: net.ParseIP("192.168.1.20"), Port: 51820},
	})
	if err != nil || dirSrvCfg.DisablePathMTUDiscovery {
		t.Fatalf("serverQUICConfig(Direct) should enable DPLPMTUD: err=%v DisablePMTUD=%v", err, dirSrvCfg.DisablePathMTUDiscovery)
	}

	// 2. SMUR client fragment reassembly (out-of-order 1420B QUIC packet split across <= 1120B chunks).
	var asm clientFragReassembler
	now := time.Now()
	payload := make([]byte, 1420)
	_, _ = rand.Read(payload)
	part0 := payload[:710]
	part1 := payload[710:]
	if out := asm.push("peer-frag", 99, 1, 2, part1, now); out != nil {
		t.Fatalf("expected nil before all fragments arrive, got %d bytes", len(out))
	}
	full := asm.push("peer-frag", 99, 0, 2, part0, now)
	if !bytes.Equal(full, payload) {
		t.Fatalf("reassembled SMUR payload mismatch: got %d bytes, want %d", len(full), len(payload))
	}

	// 3. Multi-Region Relay dual-stack resolution, lowest-RTT HomeRelayID selection, and peer-assisted routing.
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	ms, err := NewMagicSock(0, "node-region-self", pub, priv, nil, nil)
	if err != nil {
		t.Fatalf("NewMagicSock: %v", err)
	}
	defer ms.Close()

	tokRaw := make([]byte, udpRelayTokenSize)
	_, _ = rand.Read(tokRaw)
	tokB64 := base64.RawURLEncoding.EncodeToString(tokRaw)

	regions := []proto.RelayRegion{
		{ID: "us-west", Name: "US West", Host: "127.0.0.1", UDPRelayPort: 44101},
		{ID: "ap-east", Name: "AP East", Host: "127.0.0.1", UDPRelayPort: 44102},
		{ID: "eu-v6", Name: "EU IPv6", Host: "::1", UDPRelayPort: 44103},
	}
	ms.ConfigureRelayRegions("https://relay.example.com", 44101, tokB64, regions)

	nowNs := time.Now().UnixNano()
	ms.udpRelayMu.Lock()
	if len(ms.udpRelayRegions) < 2 {
		ms.udpRelayMu.Unlock()
		t.Fatalf("expected at least 2 resolved relay regions, got %d", len(ms.udpRelayRegions))
	}
	for _, r := range ms.udpRelayRegions {
		r.lastPongNs = nowNs
		switch r.id {
		case "us-west":
			r.rttNs = int64(140 * time.Millisecond)
		case "ap-east":
			r.rttNs = int64(18 * time.Millisecond)
		case "eu-v6":
			r.rttNs = int64(210 * time.Millisecond)
		}
	}
	best := pickBestUDPRelayRegionLocked(ms.udpRelayRegions, "", nowNs)
	if best == nil || best.id != "ap-east" {
		ms.udpRelayMu.Unlock()
		t.Fatalf("expected lowest-RTT region ap-east, got %+v", best)
	}
	ms.homeRelayID = best.id
	ms.udpRelayAddr = best.udpAddr
	ms.udpRelayToken = best.token
	ms.udpRelayHasToken = true
	ms.udpRelayMu.Unlock()

	if got := ms.HomeRelayID(); got != "ap-east" {
		t.Fatalf("HomeRelayID = %q, want ap-east", got)
	}
	// Peer-assisted routing: if peer's homeRelayID is us-west, selectUDPRelayTarget routes via us-west!
	ms.SetPeerHomeRelay("peer-us", "us-west")
	targetAddr, _, ok := ms.selectUDPRelayTarget("peer-us")
	if !ok || targetAddr == nil || targetAddr.Port != 44101 {
		t.Fatalf("expected peer-assisted relay target port 44101, got %v (ok=%v)", targetAddr, ok)
	}
}

func TestResumableStreamSurvivesLegDropAndLivePolicyKillSwitch(t *testing.T) {
	// Start a loopback TCP echo server simulating a zero-SSHD localhost dev service (e.g. :5173).
	echoLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()
	echoPort := echoLn.Addr().(*net.TCPAddr).Port
	go func() {
		for {
			c, aerr := echoLn.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	tmp := testkit.ShortSocketTempDir(t)
	peerA, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: filepath.Join(tmp, "sa", "c.sock")})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: filepath.Join(tmp, "sb", "c.sock")})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	connectSameAccountPair(t, peerA, peerB)

	// Grant signed self-policy AllowLocalForwards + LocalForwardPorts=[echoPort] on peerB.
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics:   true,
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{echoPort},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal B: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// Open a STREAM_LOCAL_PORT stream via OpenPeerStream (automatically wrapped in ResumableClientStream!).
	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:       proto.StreamLocalPort,
		RemotePort: uint16(echoPort),
	})
	if err != nil {
		t.Fatalf("OpenPeerStream STREAM_LOCAL_PORT: %v", err)
	}
	defer stream.Close()
	if !resp.OK {
		t.Fatalf("expected OK response, got %+v", resp)
	}
	rcs := stream.resumable
	if rcs == nil {
		t.Fatalf("expected *ResumableClientStream backing *trackedStream for STREAM_LOCAL_PORT")
	}

	// Send 128 KiB total in 2 phases, dropping the underlying QUIC leg mid-stream to simulate Wi-Fi<->Cellular roaming!
	const totalBytes = 128 * 1024
	txPayload := make([]byte, totalBytes)
	_, _ = rand.Read(txPayload)
	wantHash := sha256.Sum256(txPayload)

	half := totalBytes / 2
	errCh := make(chan error, 1)
	go func() {
		if _, werr := rcs.Write(txPayload[:half]); werr != nil {
			errCh <- werr
			return
		}
		// Forcefully sever the underlying QUIC stream leg mid-flight!
		rcs.mu.Lock()
		activeLeg := rcs.activeLeg
		rcs.mu.Unlock()
		if activeLeg != nil {
			activeLeg.CancelRead(0)
			_ = activeLeg.Close()
		}
		// Keep writing the second half seamlessly across the leg drop!
		if _, werr := rcs.Write(txPayload[half:]); werr != nil {
			errCh <- werr
			return
		}
		errCh <- nil
	}()

	rxBuf := make([]byte, totalBytes)
	if _, rerr := io.ReadFull(rcs, rxBuf); rerr != nil {
		t.Fatalf("ReadFull across mid-stream QUIC leg drop failed: %v", rerr)
	}
	if werr := <-errCh; werr != nil {
		t.Fatalf("Write across mid-stream QUIC leg drop failed: %v", werr)
	}
	gotHash := sha256.Sum256(rxBuf)
	if gotHash != wantHash {
		t.Fatalf("SHA-256 mismatch across ResumableStream leg recovery: got %x, want %x", gotHash, wantHash)
	}

	// Live policy kill-switch: removing echoPort from peerB's LocalForwardPorts must immediately terminate active sessions!
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics:   true,
		AllowLocalForwards: false,
		LocalForwardPorts:  nil,
	}); err != nil {
		t.Fatalf("disable AllowLocalForwards on B: %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for peerB.resumableManager.ActiveCount() > 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if peerB.resumableManager.ActiveCount() != 0 {
		t.Fatalf("expected live policy kill-switch to terminate active ResumableStream, got active=%d", peerB.resumableManager.ActiveCount())
	}
}

func TestResumableStreamBidirectionalStressAcrossRelayToDirectMigration(t *testing.T) {
	// Bidirectional full-duplex backend: simultaneously verifies exact client->server byte stream
	// (catching any duplicate-write corruption during Relay->Direct migration) AND streams an
	// independent server->client payload concurrently!
	const dirBytes = 192 * 1024
	clientPayload := make([]byte, dirBytes)
	serverPayload := make([]byte, dirBytes)
	for i := range clientPayload {
		clientPayload[i] = byte((i*31 + 7) & 0xFF)
		serverPayload[i] = byte((i*17 + 13) & 0xFF)
	}
	wantClientHash := sha256.Sum256(clientPayload)
	wantServerHash := sha256.Sum256(serverPayload)

	backendLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen backend: %v", err)
	}
	defer backendLn.Close()
	backendPort := backendLn.Addr().(*net.TCPAddr).Port

	backendDone := make(chan error, 1)
	go func() {
		conn, aerr := backendLn.Accept()
		if aerr != nil {
			backendDone <- aerr
			return
		}
		defer conn.Close()
		var wg sync.WaitGroup
		var txErr, rxErr error
		wg.Add(2)
		go func() {
			defer wg.Done()
			for off := 0; off < len(serverPayload); off += 2048 {
				end := min(off+2048, len(serverPayload))
				if _, werr := conn.Write(serverPayload[off:end]); werr != nil {
					txErr = werr
					return
				}
			}
			if tc, ok := conn.(*net.TCPConn); ok {
				_ = tc.CloseWrite()
			}
		}()
		go func() {
			defer wg.Done()
			got, rerr := io.ReadAll(conn)
			if rerr != nil {
				rxErr = rerr
				return
			}
			if len(got) != len(clientPayload) || sha256.Sum256(got) != wantClientHash {
				rxErr = fmt.Errorf("backend client->server mismatch: got %d bytes (want %d), hash=%x want=%x",
					len(got), len(clientPayload), sha256.Sum256(got), wantClientHash)
			}
		}()
		wg.Wait()
		if rxErr != nil {
			backendDone <- rxErr
			return
		}
		backendDone <- txErr
	}()

	peerA, peerB, _, _ := newTestPeerPair(t, time.Second)
	owner := proto.UserInfo{ID: "u-resumable-mig", Username: "miguser", Role: proto.RoleUser}
	peerA.SetOwnerUserForTest(owner)
	peerB.SetOwnerUserForTest(owner)
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics:   true,
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{backendPort},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal B: %v", err)
	}

	var relayedPackets atomic.Int64
	relaySrv := startMockRelayServer(t, &relayedPackets)
	peerA.MagicSock().ConfigureRelay(relaySrv.URL, "tok-mig-a", peerA.SelfNodeID())
	peerB.MagicSock().ConfigureRelay(relaySrv.URL, "tok-mig-b", peerB.SelfNodeID())
	time.Sleep(80 * time.Millisecond)

	// Start with NO direct UDP candidates so stream #1 lands strictly on LinkRelay.
	peerA.UpsertPeer(proto.NodeInfo{
		ID: peerB.SelfNodeID(), OwnerUserID: owner.ID, Name: "mig-b",
		PublicKey: peerB.SelfPublicKeyBase64(), Online: true,
	})
	peerB.UpsertPeer(proto.NodeInfo{
		ID: peerA.SelfNodeID(), OwnerUserID: owner.ID, Name: "mig-a",
		PublicKey: peerA.SelfPublicKeyBase64(), Online: true,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	stream, resp, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:       proto.StreamLocalPort,
		RemotePort: uint16(backendPort),
	})
	if err != nil {
		t.Fatalf("OpenPeerStream over Relay: %v", err)
	}
	if resp.RouteKind != proto.RouteMeshRelay {
		t.Fatalf("expected initial LinkRelay, got %s", resp.RouteKind)
	}
	rcs := stream.resumable
	if rcs == nil {
		t.Fatal("expected *ResumableClientStream")
	}

	// Launch simultaneous heavy bidirectional transfer while upgrading Relay -> Direct AND forcing a leg drop!
	var wg sync.WaitGroup
	var clientTxErr, clientRxErr error
	var gotServer []byte
	wg.Add(2)
	go func() {
		defer wg.Done()
		for off := 0; off < len(clientPayload); off += 1536 {
			end := min(off+1536, len(clientPayload))
			if _, werr := rcs.Write(clientPayload[off:end]); werr != nil {
				clientTxErr = werr
				return
			}
			// Trigger live Relay -> Direct upgrade mid-transfer!
			if off == 1536*16 {
				peerA.UpsertPeer(proto.NodeInfo{
					ID: peerB.SelfNodeID(), OwnerUserID: owner.ID, Name: "mig-b",
					PublicKey: peerB.SelfPublicKeyBase64(), Online: true,
					Endpoints: []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}},
				})
				peerB.UpsertPeer(proto.NodeInfo{
					ID: peerA.SelfNodeID(), OwnerUserID: owner.ID, Name: "mig-a",
					PublicKey: peerA.SelfPublicKeyBase64(), Online: true,
					Endpoints: []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "lan"}},
				})
				go func() { _, _ = peerA.UpgradePeerToDirect(ctx, peerB.SelfNodeID()) }()
			}
			// Also trigger an abrupt mid-stream QUIC leg drop to stress roaming recovery!
			if off == 1536*64 {
				rcs.mu.Lock()
				leg := rcs.activeLeg
				rcs.mu.Unlock()
				if leg != nil {
					leg.CancelRead(0)
					_ = leg.Close()
				}
			}
		}
		_ = rcs.CloseWrite()
	}()
	go func() {
		defer wg.Done()
		gotServer, clientRxErr = io.ReadAll(rcs)
	}()
	wg.Wait()

	if clientTxErr != nil {
		t.Fatalf("client bidirectional Write failed: %v", clientTxErr)
	}
	if clientRxErr != nil {
		t.Fatalf("client bidirectional Read failed: %v", clientRxErr)
	}
	if len(gotServer) != len(serverPayload) || sha256.Sum256(gotServer) != wantServerHash {
		t.Fatalf("client server->client mismatch: got %d bytes (want %d), hash=%x want=%x",
			len(gotServer), len(serverPayload), sha256.Sum256(gotServer), wantServerHash)
	}
	if berr := <-backendDone; berr != nil {
		t.Fatalf("backend integrity check failed: %v", berr)
	}
	if err := rcs.Close(); err != nil {
		t.Fatalf("rcs.Close: %v", err)
	}
}
