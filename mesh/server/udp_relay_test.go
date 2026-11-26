package server

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"net"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestUDPRelayAuthForwardingAndWSSBridge(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "udp_relay.db")
	srv, err := New(Config{
		DBDriver:     "sqlite",
		DBDSN:        dbPath,
		STUNPort1:    -1,
		STUNPort2:    -1,
		UDPRelayPort: 0, // ephemeral UDP relay port
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	defer srv.Close()

	if srv.UDPRelayPort() <= 0 {
		t.Fatalf("expected active ephemeral UDP relay port, got %d", srv.UDPRelayPort())
	}

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// Seed two nodes owned by the same user
	now := time.Now().UTC()
	user := UserModel{
		ID:           "user-udp-1",
		Username:     "udptester",
		PasswordHash: "unused",
		Role:         "user",
		MaxNodes:     10,
		RelayKbpsCap: 0, // unlimited for test
		TokenVersion: 1,
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	if err := srv.db.Create(&user).Error; err != nil {
		t.Fatalf("create user: %v", err)
	}
	nodeA := NodeModel{ID: "node-udp-a", OwnerUserID: user.ID, Name: "A", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	nodeB := NodeModel{ID: "node-udp-b", OwnerUserID: user.ID, Name: "B", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	if err := srv.db.Create(&nodeA).Error; err != nil {
		t.Fatalf("create nodeA: %v", err)
	}
	if err := srv.db.Create(&nodeB).Error; err != nil {
		t.Fatalf("create nodeB: %v", err)
	}

	tokAB64 := srv.udpRelay.IssueToken(nodeA.ID, now)
	tokBB64 := srv.udpRelay.IssueToken(nodeB.ID, now)
	tokA, _ := base64.RawURLEncoding.DecodeString(tokAB64)
	tokB, _ := base64.RawURLEncoding.DecodeString(tokBB64)
	if len(tokA) != udpRelayTokenSize || len(tokB) != udpRelayTokenSize {
		t.Fatalf("invalid issued token lengths")
	}

	relayAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: srv.UDPRelayPort()}
	connA, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen A: %v", err)
	}
	defer connA.Close()
	connB, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen B: %v", err)
	}
	defer connB.Close()

	sendRegister := func(c *net.UDPConn, nodeID string, tok []byte) {
		var pkt [6 + relayNodeIDHeaderLen + udpRelayTokenSize]byte
		copy(pkt[0:4], udpRelayMagic)
		pkt[4] = udpRelayVersion
		pkt[5] = udpRelayTypeRegister
		copy(pkt[6:6+relayNodeIDHeaderLen], nodeID)
		copy(pkt[6+relayNodeIDHeaderLen:], tok)
		if _, err := c.WriteToUDP(pkt[:], relayAddr); err != nil {
			t.Fatalf("send register %s: %v", nodeID, err)
		}
		buf := make([]byte, 64)
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, err := c.ReadFromUDP(buf)
		if err != nil {
			t.Fatalf("read pong %s: %v", nodeID, err)
		}
		if n != 14 || string(buf[0:4]) != udpRelayMagic || buf[5] != udpRelayTypePong {
			t.Fatalf("unexpected pong for %s: len=%d", nodeID, n)
		}
	}

	// 1. Register both A and B on UDP Relay
	sendRegister(connA, nodeA.ID, tokA)
	sendRegister(connB, nodeB.ID, tokB)

	// 2. Verify tampered token is silently dropped
	badTok := append([]byte(nil), tokA...)
	badTok[23] ^= 0xff
	if srv.udpRelay.verifyToken(nodeA.ID, badTok, now) {
		t.Fatalf("tampered UDP relay token must fail verification")
	}

	// 3. Send DATA A -> B over pure UDP Relay
	const hdrLen = 6 + relayNodeIDHeaderLen*2 + udpRelayTokenSize
	payload := []byte("QUIC_ENCRYPTED_PAYLOAD_123456")
	frame := make([]byte, hdrLen+len(payload))
	copy(frame[0:4], udpRelayMagic)
	frame[4] = udpRelayVersion
	frame[5] = udpRelayTypeData
	copy(frame[6:6+relayNodeIDHeaderLen], nodeA.ID)
	copy(frame[6+relayNodeIDHeaderLen:6+relayNodeIDHeaderLen*2], nodeB.ID)
	copy(frame[6+relayNodeIDHeaderLen*2:hdrLen], tokA)
	copy(frame[hdrLen:], payload)

	if _, err := connA.WriteToUDP(frame, relayAddr); err != nil {
		t.Fatalf("write data A->B: %v", err)
	}

	rx := make([]byte, 512)
	_ = connB.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err := connB.ReadFromUDP(rx)
	if err != nil {
		t.Fatalf("read forwarded UDP data on B: %v", err)
	}
	if n <= 6+relayNodeIDHeaderLen || string(rx[0:4]) != udpRelayMagic || rx[5] != udpRelayTypeData {
		t.Fatalf("unexpected forwarded UDP frame header")
	}
	if gotSrc := parsePaddedNodeID(rx[6 : 6+relayNodeIDHeaderLen]); gotSrc != nodeA.ID {
		t.Fatalf("expected src %q, got %q", nodeA.ID, gotSrc)
	}
	if !bytes.Equal(rx[6+relayNodeIDHeaderLen:n], payload) {
		t.Fatalf("payload mismatch: got %q, want %q", rx[6+relayNodeIDHeaderLen:n], payload)
	}

	// 4. Cross-transport bridging: disconnect B from UDP, connect B on WSS /relay, verify UDP A -> WSS B!
	srv.udpRelay.DisconnectNode(nodeB.ID)
	accessTok, _, err := issueAccessToken(&user, srv.serverPrivKey, now)
	if err != nil {
		t.Fatalf("issue access token: %v", err)
	}
	u, _ := url.Parse(ts.URL)
	u.Scheme = "ws"
	u.Path = "/relay"
	u.RawQuery = "nodeId=" + nodeB.ID + "&token=" + accessTok
	wsB, _, err := websocket.DefaultDialer.Dial(u.String(), nil)
	if err != nil {
		t.Fatalf("dial WSS /relay for B: %v", err)
	}
	defer wsB.Close()

	// Send UDP DATA A -> B (should seamlessly bridge into B's WSS /relay!)
	if _, err := connA.WriteToUDP(frame, relayAddr); err != nil {
		t.Fatalf("write bridged data A->B: %v", err)
	}
	_ = wsB.SetReadDeadline(time.Now().Add(2 * time.Second))
	msgType, wsData, err := wsB.ReadMessage()
	if err != nil {
		t.Fatalf("read bridged WSS frame on B: %v", err)
	}
	if msgType != websocket.BinaryMessage || len(wsData) <= relayNodeIDHeaderLen {
		t.Fatalf("unexpected bridged WSS message")
	}
	if gotSrc := parsePaddedNodeID(wsData[:relayNodeIDHeaderLen]); gotSrc != nodeA.ID {
		t.Fatalf("expected bridged src %q, got %q", nodeA.ID, gotSrc)
	}
	if !bytes.Equal(wsData[relayNodeIDHeaderLen:], payload) {
		t.Fatalf("bridged payload mismatch")
	}
	// Verify token expiry rejection as well
	var expired [udpRelayTokenSize]byte
	binary.BigEndian.PutUint64(expired[0:8], uint64(now.Add(-time.Minute).Unix()))
	tag := srv.udpRelay.computeTokenMAC(nodeA.ID, uint64(now.Add(-time.Minute).Unix()))
	copy(expired[8:24], tag[:])
	if srv.udpRelay.verifyToken(nodeA.ID, expired[:], now) {
		t.Fatalf("expired UDP relay token must be rejected")
	}
}
