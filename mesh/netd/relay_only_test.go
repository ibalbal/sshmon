package netd

import (
	"context"
	"crypto/ed25519"
	"errors"
	"net"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func relayPolicyPeer(t *testing.T, value string) (*Daemon, proto.NodeInfo, *MagicSock) {
	t.Helper()
	t.Setenv("AIRTTY_DEBUG_RELAY_ONLY", value)
	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), LANMulticastPort: -1})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := d.Close(); err != nil {
			t.Error(err)
		}
	})
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	sender := &MagicSock{selfID: "peer", pubKey: pub, privKey: priv}
	peer := proto.NodeInfo{ID: sender.selfID, Online: true, PublicKey: base64Std(pub)}
	d.UpsertPeer(peer)
	return d, peer, sender
}

func TestRelayOnlyDialWithoutRelay(t *testing.T) {
	d, peer, _ := relayPolicyPeer(t, "1")
	t.Setenv("AIRTTY_DEBUG_RELAY_ONLY", "0")
	addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}
	peer.Endpoints = []proto.CandidateEndpoint{{Kind: "lan", Addr: addr.String()}, {Kind: "stun4", Addr: "192.0.2.1:443"}}
	d.UpsertPeer(peer)
	// Directory candidates stay visible, but even a fresh cache cannot authorize a direct dial.
	m := d.magicsock
	m.peerMu.Lock()
	m.peers[peer.ID] = &peerDirectState{bestAddr: addr, lastPong: time.Now()}
	m.peerMu.Unlock()
	state, ok := d.PeerRouteState(peer.ID)
	if !ok || !state.LAN || !state.Direct || state.Relay {
		t.Fatalf("expected LAN and public candidates without a relay: %+v", state)
	}
	if got, _, _, _, ok := m.VerifiedUDPPath(peer.ID, 0); ok || got != nil {
		t.Fatalf("verified cached path = %v, %t", got, ok)
	}
	if got, _, ok := m.VerifiedUDPAddr(peer.ID, 0); ok || got != nil {
		t.Fatalf("verified cached address = %v, %t", got, ok)
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if got, err := m.WaitDirectAddr(ctx, peer.ID); !errors.Is(err, errDirectDisabled) || got != nil {
		t.Fatalf("wait with cached address = %v, %v", got, err)
	}
	entry, err := d.getOrDialPeer(ctx, peer, streamDialPolicy{preferDirect: true, coldHeadStart: time.Minute})
	if !errors.Is(err, errDirectDisabled) || entry != nil {
		t.Fatalf("dial without relay = %v, %v", entry, err)
	}
	// LAN discovery writes a signed ping directly through the primary socket.
	ping := m.buildDiscoPacket(discoTypePing, [12]byte{}, time.Now().UnixNano())
	if _, err := m.writePrimaryUDP(ping, addr); !errors.Is(err, errDirectDisabled) {
		t.Fatalf("LAN disco write = %v", err)
	}
	if _, err := m.WriteTo([]byte("direct"), addr); !errors.Is(err, errDirectDisabled) {
		t.Fatalf("direct WriteTo = %v", err)
	}
	if _, _, err := m.WriteMsgUDP([]byte("direct"), nil, addr); !errors.Is(err, errDirectDisabled) {
		t.Fatalf("direct WriteMsgUDP = %v", err)
	}
}

func TestRelayOnlyOffStartPunchVerifiesUDPAddr(t *testing.T) {
	d, peer, sender := relayPolicyPeer(t, "0")
	responder, err := NewMagicSock(0, peer.ID, sender.pubKey, sender.privKey, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := responder.Close(); err != nil {
			t.Error(err)
		}
	})
	// Supply the address only to StartPunch so directory prewarming cannot satisfy the test.
	addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: responder.UDPPort()}
	peer.Endpoints = []proto.CandidateEndpoint{{Kind: "lan", Addr: addr.String()}}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	d.magicsock.StartPunch(ctx, proto.NATEasyCone, peer)
	if got, err := d.magicsock.WaitDirectAddr(ctx, peer.ID); err != nil || !udpAddrEqual(got, addr) {
		t.Fatalf("wait after StartPunch = %v, %v, want %v", got, err, addr)
	}
	if got, _, ok := d.magicsock.VerifiedUDPAddr(peer.ID, 0); !ok || !udpAddrEqual(got, addr) {
		t.Fatalf("verified address = %v, %t, want %v", got, ok, addr)
	}
}

func TestRelayOnlySignedDisco(t *testing.T) {
	for _, value := range []string{"1", "0", "true", ""} {
		t.Run("env="+value, func(t *testing.T) {
			d, peer, sender := relayPolicyPeer(t, value)
			wantDirect := value != "1"
			t.Setenv("AIRTTY_DEBUG_RELAY_ONLY", "1")
			src, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				if err := src.Close(); err != nil {
					t.Error(err)
				}
			})
			addr := src.LocalAddr().(*net.UDPAddr)
			m := d.magicsock
			ping := sender.buildDiscoPacket(discoTypePing, [12]byte{}, time.Now().UnixNano())
			m.handleDiscoPacket(m.udpConn, nil, addr, ping)
			if learned := m.learnedCandidateAddr(peer.ID); (learned != nil) != wantDirect {
				t.Fatalf("learned address from signed ping = %v", learned)
			}
			nonce := m.registerSentNonce(peer.ID)
			pong := sender.buildDiscoPacket(discoTypePong, nonce, time.Now().UnixNano())
			m.handleDiscoPacket(m.udpConn, nil, addr, pong)
			if _, _, verified := m.VerifiedUDPAddr(peer.ID, 0); verified != wantDirect {
				t.Fatalf("verified after signed pong = %t", verified)
			}
			if learned := m.learnedCandidateAddr(peer.ID); (learned != nil) != wantDirect {
				t.Fatalf("learned address from signed pong = %v", learned)
			}
		})
	}
}

func TestRelayOnlyRejectsUpgradeAndPeerPunch(t *testing.T) {
	d, peer, _ := relayPolicyPeer(t, "1")
	addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41829}
	entry := &peerConnEntry{linkType: linkRelay, conn: newStatusTestConn(d.ctx), remoteAddr: RelayAddr{NodeID: peer.ID}.String()}
	d.connMu.Lock()
	d.activeConns[peer.ID] = entry
	d.connMu.Unlock()
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type: "punch_start", FromNodeID: peer.ID,
		Endpoints: []proto.CandidateEndpoint{{Kind: "lan", Addr: addr.String()}},
	})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	peer = d.snapshotPeerRoute(peer.ID).peer
	policy := streamDialPolicy{preferDirect: true, relayUpgradeWait: time.Minute}
	warm, err := d.getOrDialPeer(ctx, peer, policy)
	if err != nil || warm != entry || warm.linkType != linkRelay {
		t.Fatalf("expected reuse of the existing relay, got %v, %v", warm, err)
	}
	warm.release()
	d.onVerifiedLANBeacon(peer.ID, addr)
	d.triggerHolePunchForUpgrade(peer)
	status, err := d.UpgradePeerToDirect(ctx, peer.ID)
	if !errors.Is(err, errDirectDisabled) || status.Route == nil || status.Route.Kind != proto.RouteMeshRelay {
		t.Fatalf("explicit upgrade = %+v, %v", status.Route, err)
	}
	if _, err := d.magicsock.WaitDirectAddr(ctx, peer.ID); !errors.Is(err, errDirectDisabled) {
		t.Fatalf("direct wait = %v", err)
	}
	if snap := d.snapshotPeerRoute(peer.ID); snap.active != entry || len(snap.peer.Endpoints) != 1 || snap.meta.lastPunch.IsZero() || snap.hasVerifiedUDP {
		t.Fatalf("unexpected state after punch_start and upgrade: %+v", snap)
	}
}

func TestRelayOnlyUDPReceivesRelayFramesOnly(t *testing.T) {
	m, err := newMagicSock(0, "local", nil, nil, nil, nil, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := m.Close(); err != nil {
			t.Error(err)
		}
	})
	source, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := source.Close(); err != nil {
			t.Error(err)
		}
	})
	m.udpRelayMu.Lock()
	m.udpRelayAddr = source.LocalAddr().(*net.UDPAddr)
	m.udpRelayMu.Unlock()

	// Send in order on the same socket. The SMUR datagram is the read barrier.
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	sender := &MagicSock{selfID: "peer", pubKey: pub, privKey: priv}
	ping := sender.buildDiscoPacket(discoTypePing, [12]byte{}, time.Now().UnixNano())
	pong := sender.buildDiscoPacket(discoTypePong, m.registerSentNonce("peer"), time.Now().UnixNano())
	frame := make([]byte, 6+relayHeaderSize+1)
	copy(frame, udpRelayMagic)
	frame[4], frame[5] = udpRelayVersion, udpRelayTypeData
	copy(frame[6:], "peer")
	frame[len(frame)-1] = 42
	dst := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: m.UDPPort()}
	for _, pkt := range [][]byte{ping, pong, []byte("direct"), frame} {
		if _, err := source.WriteToUDP(pkt, dst); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var buf [64]byte
	n, from, err := m.ReadFrom(buf[:])
	if err != nil || from != (RelayAddr{NodeID: "peer"}) || n != 1 || buf[0] != 42 {
		t.Fatalf("first packet delivered to QUIC = %v from %v, %v", buf[:n], from, err)
	}
	if len(m.discoCh) != 0 || m.learnedCandidateAddr("peer") != nil {
		t.Fatal("signed disco frames reached the worker queue or updated the peer address")
	}

	// Both QUIC write APIs must reach the UDP relay, including fragmented payloads.
	m.udpRelayMu.Lock()
	m.udpRelayHasToken = true
	m.udpRelayMu.Unlock()
	m.lastUDPRelayPongNs.Store(time.Now().UnixNano())
	if n, err := m.WriteTo([]byte{42}, RelayAddr{NodeID: "peer"}); err != nil || n != 1 {
		t.Fatalf("relay WriteTo = %d, %v", n, err)
	}
	large := make([]byte, udpRelayMaxInnerPayload+1)
	if n, _, err := m.WriteMsgUDP(large, nil, relayUDPAddr("peer")); err != nil || n != len(large) {
		t.Fatalf("relay WriteMsgUDP = %d, %v", n, err)
	}
	if err := source.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var packet [1500]byte
	for i, kind := range []byte{udpRelayTypeData, udpRelayTypeClientFrag, udpRelayTypeClientFrag} {
		n, _, err := source.ReadFromUDP(packet[:])
		if err != nil {
			t.Fatal(err)
		}
		if n < 6 || string(packet[:4]) != udpRelayMagic || packet[4] != udpRelayVersion || packet[5] != kind {
			t.Fatalf("outbound packet %d = %x, want SMUR type %d", i, packet[:min(6, n)], kind)
		}
	}
}
