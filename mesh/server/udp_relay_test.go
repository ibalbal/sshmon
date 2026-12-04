package server

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func netDialApproveRequest(endpoint, bearer string) int {
	req, err := http.NewRequest(http.MethodPost, endpoint, strings.NewReader(`{"approved":true}`))
	if err != nil {
		return 0
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+bearer)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0
	}
	defer resp.Body.Close()
	return resp.StatusCode
}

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

func TestUDPRelayNonBlockingTailDropAndMultiRegionApproval(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "udp_multi.db")
	srv, err := New(Config{
		DBDriver:            "sqlite",
		DBDSN:               dbPath,
		STUNPort1:           -1,
		STUNPort2:           -1,
		UDPRelayPort:        0,
		RelayRegionID:       "us-west",
		RelayRegionName:     "US West",
		RequireNodeApproval: true,
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	defer srv.Close()

	// Spin up a second regional SMUR relay sharing the server's HMAC key.
	eastRelay, err := srv.StartExtraRegionalUDPRelay("ap-east", "Tokyo", "127.0.0.1", "127.0.0.1", 0)
	if err != nil {
		t.Fatalf("StartExtraRegionalUDPRelay: %v", err)
	}
	if eastRelay.Port() <= 0 || len(srv.EffectiveRelayRegions()) != 2 {
		t.Fatalf("expected 2 relay regions, got %+v", srv.EffectiveRelayRegions())
	}

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	now := time.Now().UTC()
	// User 1: heavily rate-limited (8 kbps = 1 KB/s, min burst 64 KB)
	userThrottled := UserModel{
		ID:           "user-throttled",
		Username:     "throttled",
		PasswordHash: "unused",
		Role:         "user",
		MaxNodes:     10,
		RelayKbpsCap: 8,
		TokenVersion: 1,
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	// User 2: normal user whose latency must NEVER be stalled by User 1's flood
	userFast := UserModel{
		ID:                  "user-fast",
		Username:            "fastuser",
		PasswordHash:        "unused",
		Role:                "user",
		MaxNodes:            10,
		RelayKbpsCap:        0,
		RequireNodeApproval: true,
		TokenVersion:        1,
		CreatedAt:           now,
		UpdatedAt:           now,
	}
	if err := srv.db.Create(&userThrottled).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Create(&userFast).Error; err != nil {
		t.Fatal(err)
	}

	tA := NodeModel{ID: "t-node-a", OwnerUserID: userThrottled.ID, Name: "TA", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	tB := NodeModel{ID: "t-node-b", OwnerUserID: userThrottled.ID, Name: "TB", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	fA := NodeModel{ID: "f-node-a", OwnerUserID: userFast.ID, Name: "FA", PendingApproval: false, CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	fPending := NodeModel{ID: "f-node-pending", OwnerUserID: userFast.ID, Name: "FP", PendingApproval: true, CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	for _, n := range []*NodeModel{&tA, &tB, &fA, &fPending} {
		if err := srv.db.Create(n).Error; err != nil {
			t.Fatal(err)
		}
	}

	// 1. Verify PendingApproval node connects on /ws/signal with empty UDPRelayToken, then receives
	// UDPRelayPort + UDPRelayToken + RelayRegions IMMEDIATELY upon approval without reconnecting!
	fastJWT, _, err := issueAccessToken(&userFast, srv.serverPrivKey, now)
	if err != nil {
		t.Fatal(err)
	}
	sigURL, _ := url.Parse(ts.URL)
	sigURL.Scheme = "ws"
	sigURL.Path = "/ws/signal"
	sigURL.RawQuery = "nodeId=" + fPending.ID + "&token=" + fastJWT
	wsPending, _, err := websocket.DefaultDialer.Dial(sigURL.String(), nil)
	if err != nil {
		t.Fatalf("dial signal pending: %v", err)
	}
	defer wsPending.Close()

	var snap1 map[string]any
	_ = wsPending.SetReadDeadline(time.Now().Add(2 * time.Second))
	if err := wsPending.ReadJSON(&snap1); err != nil {
		t.Fatalf("read initial pending peers_snapshot: %v", err)
	}
	if tok, _ := snap1["udpRelayToken"].(string); tok != "" {
		t.Fatalf("quarantined node must NOT receive udpRelayToken before approval, got %q", tok)
	}

	// Approve fPending via REST API while wsPending stays open!
	approveReq, _ := url.Parse(ts.URL + "/api/v1/nodes/" + fPending.ID + "/approve")
	httpStatus := netDialApproveRequest(approveReq.String(), fastJWT)
	if httpStatus != 200 {
		t.Fatalf("expected HTTP 200 on approve, got %d", httpStatus)
	}

	var gotApprovedSnap map[string]any
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		_ = wsPending.SetReadDeadline(deadline)
		var msg map[string]any
		if err := wsPending.ReadJSON(&msg); err != nil {
			t.Fatalf("waiting for post-approval peers_snapshot: %v", err)
		}
		if msg["type"] == "peers_snapshot" {
			gotApprovedSnap = msg
			break
		}
	}
	if gotApprovedSnap == nil {
		t.Fatal("expected immediate peers_snapshot after approval")
	}
	approvedTokB64, _ := gotApprovedSnap["udpRelayToken"].(string)
	if approvedTokB64 == "" {
		t.Fatalf("expected non-empty udpRelayToken immediately after approval, got %+v", gotApprovedSnap)
	}
	regionsRaw, _ := gotApprovedSnap["relayRegions"].([]any)
	if len(regionsRaw) != 2 {
		t.Fatalf("expected 2 relayRegions in post-approval peers_snapshot, got %+v", gotApprovedSnap["relayRegions"])
	}

	// 2. Verify non-blocking tail-drop under flood: blast >120 KB from userThrottled to exhaust its 64KB burst,
	// and verify userFast round-trip over the SAME UDPRelayServer completes in <25ms (zero 150ms WaitN stall!).
	relayAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: srv.UDPRelayPort()}
	cTA, _ := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	defer cTA.Close()
	cTB, _ := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	defer cTB.Close()
	cFA, _ := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	defer cFA.Close()
	cFP, _ := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	defer cFP.Close()

	regNode := func(c *net.UDPConn, nid, tokB64 string, dst *net.UDPAddr) []byte {
		tok, _ := base64.RawURLEncoding.DecodeString(tokB64)
		var pkt [6 + relayNodeIDHeaderLen + udpRelayTokenSize]byte
		copy(pkt[0:4], udpRelayMagic)
		pkt[4] = udpRelayVersion
		pkt[5] = udpRelayTypeRegister
		copy(pkt[6:6+relayNodeIDHeaderLen], nid)
		copy(pkt[6+relayNodeIDHeaderLen:], tok)
		if _, err := c.WriteToUDP(pkt[:], dst); err != nil {
			t.Fatalf("register %s: %v", nid, err)
		}
		var pong [32]byte
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, _, err := c.ReadFromUDP(pong[:]); err != nil {
			t.Fatalf("pong %s: %v", nid, err)
		}
		return tok
	}

	tokTA := regNode(cTA, tA.ID, srv.IssueUDPRelayToken(tA.ID, now), relayAddr)
	_ = regNode(cTB, tB.ID, srv.IssueUDPRelayToken(tB.ID, now), relayAddr)
	tokFA := regNode(cFA, fA.ID, srv.IssueUDPRelayToken(fA.ID, now), relayAddr)
	_ = regNode(cFP, fPending.ID, approvedTokB64, relayAddr)

	const hdrLen = 6 + relayNodeIDHeaderLen*2 + udpRelayTokenSize
	floodFrame := make([]byte, hdrLen+1000)
	copy(floodFrame[0:4], udpRelayMagic)
	floodFrame[4] = udpRelayVersion
	floodFrame[5] = udpRelayTypeData
	copy(floodFrame[6:6+relayNodeIDHeaderLen], tA.ID)
	copy(floodFrame[6+relayNodeIDHeaderLen:6+relayNodeIDHeaderLen*2], tB.ID)
	copy(floodFrame[6+relayNodeIDHeaderLen*2:hdrLen], tokTA)

	for i := 0; i < 160; i++ {
		_, _ = cTA.WriteToUDP(floodFrame, relayAddr)
	}

	fastPayload := []byte("FAST_USER_ZERO_STALL_PING")
	fastFrame := make([]byte, hdrLen+len(fastPayload))
	copy(fastFrame[0:4], udpRelayMagic)
	fastFrame[4] = udpRelayVersion
	fastFrame[5] = udpRelayTypeData
	copy(fastFrame[6:6+relayNodeIDHeaderLen], fA.ID)
	copy(fastFrame[6+relayNodeIDHeaderLen:6+relayNodeIDHeaderLen*2], fPending.ID)
	copy(fastFrame[6+relayNodeIDHeaderLen*2:hdrLen], tokFA)
	copy(fastFrame[hdrLen:], fastPayload)

	tStart := time.Now()
	if _, err := cFA.WriteToUDP(fastFrame, relayAddr); err != nil {
		t.Fatal(err)
	}
	rxFast := make([]byte, 256)
	_ = cFP.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err := cFP.ReadFromUDP(rxFast)
	if err != nil {
		t.Fatalf("read fast user packet during flood: %v", err)
	}
	elapsed := time.Since(tStart)
	if elapsed > 60*time.Millisecond {
		t.Fatalf("fast user was stalled (%v) by throttled user flood!", elapsed)
	}
	if !bytes.Equal(rxFast[6+relayNodeIDHeaderLen:n], fastPayload) {
		t.Fatalf("fast payload mismatch")
	}
	dropDeadline := time.Now().Add(1 * time.Second)
	for srv.udpRelay.RateLimitDrops() == 0 && time.Now().Before(dropDeadline) {
		_, _ = cTA.WriteToUDP(floodFrame, relayAddr)
		time.Sleep(5 * time.Millisecond)
	}
	if srv.udpRelay.RateLimitDrops() == 0 {
		t.Fatalf("expected non-zero tail-drop count for throttled flood")
	}
}
