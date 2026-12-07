package server

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"net"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func newTestRelayServer(t *testing.T) *Server {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "relay_hotpath.db")
	srv, err := New(Config{
		DBDriver:     "sqlite",
		DBDSN:        dbPath,
		STUNPort1:    -1,
		STUNPort2:    -1,
		UDPRelayPort: 0,
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	t.Cleanup(func() { _ = srv.Close() })
	return srv
}

func TestRelayHubForwardFromUDPNonBlockingOnSlowWSSPeer(t *testing.T) {
	srv := newTestRelayServer(t)

	// Slow peer: writer intentionally not started so its bounded sendCh fills deterministically.
	slowConn := newRelayConn("node-slow", "u1", nil)
	// Fast peer: actively drained to simulate a healthy concurrent peer.
	fastConn := newRelayConn("node-fast", "u2", nil)
	fastGot := make(chan []byte, 32)
	go func() {
		for {
			select {
			case <-fastConn.closeCh:
				return
			case f := <-fastConn.sendCh:
				fastGot <- f
			}
		}
	}()
	defer slowConn.Close()
	defer fastConn.Close()

	srv.relay.mu.Lock()
	srv.relay.conns["node-slow"] = slowConn
	srv.relay.conns["node-fast"] = fastConn
	srv.relay.mu.Unlock()

	payload := []byte("udp-to-wss-payload")
	start := time.Now()
	const total = relayConnSendQueueSize + 100
	accepted := 0
	for i := 0; i < total; i++ {
		if srv.relay.ForwardFromUDP("node-src", "node-slow", payload) {
			accepted++
		}
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("ForwardFromUDP blocked for %v on slow WSS peer", elapsed)
	}
	if accepted != relayConnSendQueueSize {
		t.Fatalf("accepted = %d, want %d", accepted, relayConnSendQueueSize)
	}
	if slowConn.dropped.Load() != 100 || srv.relay.droppedQueue.Load() != 100 {
		t.Fatalf("expected 100 dropped frames, got conn=%d hub=%d", slowConn.dropped.Load(), srv.relay.droppedQueue.Load())
	}

	// Slow peer overflow must NOT close or stall the unrelated fast peer.
	if !srv.relay.ForwardFromUDP("node-src", "node-fast", []byte("fast-ok")) {
		t.Fatal("unrelated fast peer ForwardFromUDP failed")
	}
	select {
	case frame := <-fastGot:
		if !bytes.Equal(frame[relayNodeIDHeaderLen:], []byte("fast-ok")) {
			t.Fatalf("unexpected fast peer payload: %q", frame[relayNodeIDHeaderLen:])
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out reading frame for unrelated fast peer")
	}
	select {
	case <-fastConn.closeCh:
		t.Fatal("unrelated fast peer was closed due to slow peer overflow")
	default:
	}
}

func TestRelayHubServeWSNonBlockingRateLimitAndDynamicUpdate(t *testing.T) {
	srv := newTestRelayServer(t)
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	now := time.Now().UTC()
	user := UserModel{
		ID:           "user-ws-rl",
		Username:     "wsrl",
		PasswordHash: "unused",
		Role:         "user",
		MaxNodes:     10,
		RelayKbpsCap: 8, // 1 KB/s, 64 KB burst
		TokenVersion: 1,
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	if err := srv.db.Create(&user).Error; err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"ws-node-a", "ws-node-b"} {
		if err := srv.db.Create(&NodeModel{
			ID: id, OwnerUserID: user.ID, Name: id, CreatedAt: now, UpdatedAt: now, LastSeenAt: now,
		}).Error; err != nil {
			t.Fatal(err)
		}
	}
	jwtTok, _, err := issueAccessToken(&user, srv.serverPrivKey, now)
	if err != nil {
		t.Fatal(err)
	}
	dialWS := func(nodeID string) *websocket.Conn {
		u, _ := url.Parse(ts.URL)
		u.Scheme = "ws"
		u.Path = "/relay"
		u.RawQuery = "nodeId=" + nodeID + "&token=" + jwtTok
		c, _, derr := websocket.DefaultDialer.Dial(u.String(), nil)
		if derr != nil {
			t.Fatalf("dial %s: %v", nodeID, derr)
		}
		return c
	}
	wsA := dialWS("ws-node-a")
	defer wsA.Close()
	wsB := dialWS("ws-node-b")
	defer wsB.Close()

	// Verify Ping -> Pong handled by per-connection writer goroutine.
	pongGot := make(chan string, 1)
	wsA.SetPongHandler(func(appData string) error {
		pongGot <- appData
		return nil
	})
	go func() {
		for {
			if _, _, rerr := wsA.ReadMessage(); rerr != nil {
				return
			}
		}
	}()
	if err := wsA.WriteControl(websocket.PingMessage, []byte("srv-pong"), time.Now().Add(2*time.Second)); err != nil {
		t.Fatalf("ping write: %v", err)
	}
	select {
	case got := <-pongGot:
		if got != "srv-pong" {
			t.Fatalf("pong = %q, want srv-pong", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for Pong from server relayConn writer")
	}

	// Drain wsB concurrently so TCP backpressure isn't confused with rate limiting.
	rxB := make(chan int, 256)
	go func() {
		for {
			_, d, rerr := wsB.ReadMessage()
			if rerr != nil {
				return
			}
			select {
			case rxB <- len(d):
			default:
			}
		}
	}()

	// Blast 160 KB (2.5x the 64KB burst): with AllowN (no 150ms WaitN sleep), server drops excess immediately.
	dstHdr := formatPaddedNodeID("ws-node-b")
	frame := make([]byte, relayNodeIDHeaderLen+4096)
	copy(frame[:relayNodeIDHeaderLen], dstHdr[:])
	t0 := time.Now()
	for i := 0; i < 40; i++ {
		if err := wsA.WriteMessage(websocket.BinaryMessage, frame); err != nil {
			t.Fatalf("write frame %d: %v", i, err)
		}
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && srv.relay.droppedRateLim.Load() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if srv.relay.droppedRateLim.Load() == 0 {
		t.Fatal("expected non-zero non-blocking WSS rate-limit drops")
	}
	if elapsed := time.Since(t0); elapsed > 1*time.Second {
		t.Fatalf("WSS rate-limited burst stalled for %v (looks like WaitN blocking!)", elapsed)
	}

	// Raise user limiter dynamically on the live session and ensure subsequent frame forwards immediately.
	srv.relay.UpdateUserLimiter(user.ID, 0)
	beforeDrops := srv.relay.droppedRateLim.Load()
	for len(rxB) > 0 {
		<-rxB
	}
	if err := wsA.WriteMessage(websocket.BinaryMessage, frame); err != nil {
		t.Fatalf("write after limiter raise: %v", err)
	}
	select {
	case <-rxB:
	case <-time.After(2 * time.Second):
		t.Fatal("expected immediate delivery after UpdateUserLimiter(0) on live WSS session")
	}
	if afterDrops := srv.relay.droppedRateLim.Load(); afterDrops != beforeDrops {
		t.Fatalf("UpdateUserLimiter(0) was overwritten on live session: drops %d -> %d", beforeDrops, afterDrops)
	}
}

func TestRelayAuthCacheSWRAndImmediateRevocationSafety(t *testing.T) {
	srv := newTestRelayServer(t)
	now := time.Now().UTC()

	uOwner := UserModel{ID: "u-owner", Username: "owner", PasswordHash: "x", Role: "user", MaxNodes: 10, TokenVersion: 1, CreatedAt: now, UpdatedAt: now}
	uGuest := UserModel{ID: "u-guest", Username: "guest", PasswordHash: "x", Role: "user", MaxNodes: 10, TokenVersion: 1, CreatedAt: now, UpdatedAt: now}
	uOther := UserModel{ID: "u-other", Username: "other", PasswordHash: "x", Role: "user", MaxNodes: 10, TokenVersion: 1, CreatedAt: now, UpdatedAt: now}
	for _, u := range []*UserModel{&uOwner, &uGuest, &uOther} {
		if err := srv.db.Create(u).Error; err != nil {
			t.Fatal(err)
		}
	}
	nOwner := NodeModel{ID: "n-owner", OwnerUserID: uOwner.ID, Name: "O", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	nOwner2 := NodeModel{ID: "n-owner-2", OwnerUserID: uOwner.ID, Name: "O2", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	nGuest := NodeModel{ID: "n-guest", OwnerUserID: uGuest.ID, Name: "G", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	nOther := NodeModel{ID: "n-other", OwnerUserID: uOther.ID, Name: "X", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	for _, n := range []*NodeModel{&nOwner, &nOwner2, &nGuest, &nOther} {
		if err := srv.db.Create(n).Error; err != nil {
			t.Fatal(err)
		}
	}

	// 1. Unknown / unauthorized pair fails closed immediately.
	if srv.relay.isAuthorizedFast("n-owner", "n-other", now) {
		t.Fatal("unauthorized pair must fail closed")
	}
	if srv.relay.isAuthorizedFast("n-owner", "does-not-exist", now) {
		t.Fatal("unknown node must fail closed")
	}

	// 2. Active share grant with hard expiry at now + 32s: SWR grace must NEVER extend past now + 32s.
	grantExp := now.Add(32 * time.Second)
	sc := ShareCodeModel{
		ID: "sc-1", Code: "CODE-PMTU-1", NodeID: nOwner.ID, OwnerUserID: uOwner.ID,
		CreatedAt: now, UpdatedAt: now,
	}
	grant := ShareGrantModel{
		ID: "sg-1", ShareCodeID: sc.ID, NodeID: nOwner.ID, OwnerUserID: uOwner.ID, GranteeUserID: uGuest.ID,
		ExpiresAt: &grantExp, CreatedAt: now, UpdatedAt: now,
	}
	if err := srv.db.Create(&sc).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Create(&grant).Error; err != nil {
		t.Fatal(err)
	}

	if !srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, now) {
		t.Fatal("expected active shared pair authorized")
	}
	key := canonicalPairKey(nOwner.ID, nGuest.ID)
	srv.relay.authMu.RLock()
	entry := srv.relay.authCache[key]
	srv.relay.authMu.RUnlock()
	if entry.hardExpiresAt.After(grantExp) {
		t.Fatalf("SWR hardExpiresAt (%v) exceeded grant ExpiresAt (%v)", entry.hardExpiresAt, grantExp)
	}
	// At exact grantExp (32s, inside normal 35s grace window!), must synchronously fail closed!
	if srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, grantExp) {
		t.Fatal("shared pair remained authorized at/past grant ExpiresAt")
	}

	// 3. Immediate cache invalidation on revocation (t+0) & ABA stale epoch protection.
	longExp := now.Add(1 * time.Hour)
	if err := srv.db.Model(&grant).Update("expires_at", &longExp).Error; err != nil {
		t.Fatal(err)
	}
	if !srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, now) {
		t.Fatal("expected extended grant authorized")
	}
	srv.relay.authMu.RLock()
	staleGen := srv.relay.authGen
	srv.relay.authMu.RUnlock()

	revokedAt := now
	if err := srv.db.Model(&grant).Update("revoked_at", &revokedAt).Error; err != nil {
		t.Fatal(err)
	}
	srv.relay.InvalidateAuthCache()
	if srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, now) {
		t.Fatal("revoked pair remained authorized after InvalidateAuthCache()")
	}
	// Verify stale epoch refresh cannot repopulate cache.
	srv.relay.scheduleAuthRefresh(key, nOwner.ID, nGuest.ID, staleGen, now)
	srv.relay.refreshWg.Wait()
	if srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, now) {
		t.Fatal("stale-epoch async refresh repopulated revoked pair")
	}

	// 4. Same-owner SWR proactive async refresh inside [25s, 35s) evicts disabled user cleanly.
	if !srv.relay.isAuthorizedFast(nOwner.ID, nOwner2.ID, now) {
		t.Fatal("expected same-owner pair authorized")
	}
	if err := srv.db.Model(&uOwner).Update("disabled", true).Error; err != nil {
		t.Fatal(err)
	}
	// Within SWR window without explicit invalidation: returns cached once and kicks off async refresh.
	_ = srv.relay.isAuthorizedFast(nOwner.ID, nOwner2.ID, now.Add(27*time.Second))
	srv.relay.refreshWg.Wait()
	if srv.relay.isAuthorizedFast(nOwner.ID, nOwner2.ID, now.Add(27*time.Second)) {
		t.Fatal("expected async SWR refresh to evict disabled owner pair")
	}

	// 5. Re-enable and verify past hardExpiresAt (now + 36s) fails closed even without explicit invalidation.
	if err := srv.db.Model(&uOwner).Update("disabled", false).Error; err != nil {
		t.Fatal(err)
	}
	if !srv.relay.isAuthorizedFast(nOwner.ID, nOwner2.ID, now) {
		t.Fatal("expected re-enabled same-owner pair authorized")
	}
	if err := srv.db.Model(&uOwner).Update("disabled", true).Error; err != nil {
		t.Fatal(err)
	}
	if srv.relay.isAuthorizedFast(nOwner.ID, nOwner2.ID, now.Add(36*time.Second)) {
		t.Fatal("pair remained authorized past hard SWR grace window")
	}

	// 6. ShareCode.ExpiresAt clamping.
	if err := srv.db.Model(&uOwner).Update("disabled", false).Error; err != nil {
		t.Fatal(err)
	}
	scExp := now.Add(15 * time.Second)
	if err := srv.db.Model(&sc).Update("expires_at", &scExp).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Model(&grant).Update("revoked_at", nil).Error; err != nil {
		t.Fatal(err)
	}
	srv.relay.InvalidateAuthCache()
	if !srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, now) {
		t.Fatal("expected pair authorized before ShareCode.ExpiresAt")
	}
	if srv.relay.isAuthorizedFast(nOwner.ID, nGuest.ID, scExp) {
		t.Fatal("pair remained authorized at/past ShareCode.ExpiresAt")
	}
}

func TestUDPRelayOwnerMetaSWRRevocationAndPooledHMAC(t *testing.T) {
	srv := newTestRelayServer(t)
	now := time.Now().UTC()

	u := UserModel{ID: "u-meta", Username: "meta", PasswordHash: "x", Role: "user", MaxNodes: 5, RelayKbpsCap: 500, TokenVersion: 1, CreatedAt: now, UpdatedAt: now}
	n := NodeModel{ID: "n-meta", OwnerUserID: u.ID, Name: "M", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	if err := srv.db.Create(&u).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Create(&n).Error; err != nil {
		t.Fatal(err)
	}

	uid, capKbps, ok := srv.udpRelay.resolveOwnerMeta(n.ID, now)
	if !ok || uid != u.ID || capKbps != 500 {
		t.Fatalf("resolveOwnerMeta = (%q, %d, %v), want (%q, 500, true)", uid, capKbps, ok, u.ID)
	}

	// Immediate invalidation on user disable + DisconnectUserNodes.
	if err := srv.db.Model(&u).Update("disabled", true).Error; err != nil {
		t.Fatal(err)
	}
	srv.udpRelay.DisconnectUserNodes(u.ID)
	if _, _, ok := srv.udpRelay.resolveOwnerMeta(n.ID, now); ok {
		t.Fatal("disabled user remained cached after DisconnectUserNodes")
	}

	// Re-enable, cache, then quarantine node and verify async SWR refresh evicts it.
	if err := srv.db.Model(&u).Update("disabled", false).Error; err != nil {
		t.Fatal(err)
	}
	if _, _, ok := srv.udpRelay.resolveOwnerMeta(n.ID, now); !ok {
		t.Fatal("expected node re-authorized")
	}
	if err := srv.db.Model(&n).Update("pending_approval", true).Error; err != nil {
		t.Fatal(err)
	}
	_, _, _ = srv.udpRelay.resolveOwnerMeta(n.ID, now.Add(27*time.Second))
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		srv.udpRelay.mu.RLock()
		_, still := srv.udpRelay.userMeta[n.ID]
		srv.udpRelay.mu.RUnlock()
		if !still {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if _, _, ok := srv.udpRelay.resolveOwnerMeta(n.ID, now.Add(27*time.Second)); ok {
		t.Fatal("expected pending_approval node evicted by async SWR refresh")
	}

	// Pooled HMAC matches reference HMAC-SHA256 concurrently under -race.
	refMAC := func(nodeID string, exp uint64) [16]byte {
		m := hmac.New(sha256.New, srv.udpRelay.hmacKey)
		m.Write([]byte("smur-v1|"))
		m.Write([]byte(nodeID))
		m.Write([]byte("|"))
		var b [8]byte
		binary.BigEndian.PutUint64(b[:], exp)
		m.Write(b[:])
		var out [16]byte
		copy(out[:], m.Sum(nil)[:16])
		return out
	}
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			nid := "node-hmac-1234567890"
			for i := 0; i < 200; i++ {
				exp := uint64(1700000000 + id*1000 + i)
				if got, want := srv.udpRelay.computeTokenMAC(nid, exp), refMAC(nid, exp); got != want {
					t.Errorf("pooled HMAC mismatch for exp=%d", exp)
					return
				}
			}
		}(g)
	}
	wg.Wait()
}

func TestUDPRelayServerPMTUCompatibilityAndAntiAmplification(t *testing.T) {
	srv := newTestRelayServer(t)
	now := time.Now().UTC()

	u := UserModel{ID: "u-pmtu", Username: "pmtu", PasswordHash: "x", Role: "user", MaxNodes: 5, TokenVersion: 1, CreatedAt: now, UpdatedAt: now}
	nV2 := NodeModel{ID: "node-v2", OwnerUserID: u.ID, Name: "V2", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	nV1 := NodeModel{ID: "node-v1", OwnerUserID: u.ID, Name: "V1", CreatedAt: now, UpdatedAt: now, LastSeenAt: now}
	if err := srv.db.Create(&u).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Create(&nV2).Error; err != nil {
		t.Fatal(err)
	}
	if err := srv.db.Create(&nV1).Error; err != nil {
		t.Fatal(err)
	}

	tokV2, _ := base64.RawURLEncoding.DecodeString(srv.udpRelay.IssueToken(nV2.ID, now))
	tokV1, _ := base64.RawURLEncoding.DecodeString(srv.udpRelay.IssueToken(nV1.ID, now))
	relayAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: srv.UDPRelayPort()}

	cV2, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer cV2.Close()
	cV1, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer cV1.Close()

	const baseRegLen = 6 + relayNodeIDHeaderLen + udpRelayTokenSize
	const clientDataHdr = 6 + relayNodeIDHeaderLen*2 + udpRelayTokenSize
	const serverDataHdr = 6 + relayNodeIDHeaderLen

	sendPlainReg := func(c *net.UDPConn, nid string, tok []byte) {
		var pkt [baseRegLen]byte
		copy(pkt[0:4], udpRelayMagic)
		pkt[4] = udpRelayVersion
		pkt[5] = udpRelayTypeRegister
		copy(pkt[6:6+relayNodeIDHeaderLen], nid)
		copy(pkt[6+relayNodeIDHeaderLen:], tok)
		if _, werr := c.WriteToUDP(pkt[:], relayAddr); werr != nil {
			t.Fatal(werr)
		}
		buf := make([]byte, 2048)
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, rerr := c.ReadFromUDP(buf)
		if rerr != nil || n != 14 || buf[5] != udpRelayTypePong {
			t.Fatalf("plain REGISTER pong for %s failed: n=%d err=%v", nid, n, rerr)
		}
	}

	// 1. Register v1 and v2 with plain 66B REGISTER -> both get exact 14B PONG.
	sendPlainReg(cV1, nV1.ID, tokV1)
	sendPlainReg(cV2, nV2.ID, tokV2)

	// 2. Anti-amplification: truncated probe (73B claiming probeCap=1360) must reply with 14B PONG, NOT 1402B!
	var shortProbe [baseRegLen + udpRelayPMTUHeaderLen]byte
	copy(shortProbe[0:4], udpRelayMagic)
	shortProbe[4] = udpRelayVersion
	shortProbe[5] = udpRelayTypeRegister
	copy(shortProbe[6:6+relayNodeIDHeaderLen], nV2.ID)
	copy(shortProbe[6+relayNodeIDHeaderLen:baseRegLen], tokV2)
	copy(shortProbe[baseRegLen:baseRegLen+4], udpRelayPMTUTag)
	binary.BigEndian.PutUint16(shortProbe[baseRegLen+4:baseRegLen+6], 1360)
	shortProbe[baseRegLen+6] = udpRelayPMTUFlagProbe
	_, _ = cV2.WriteToUDP(shortProbe[:], relayAddr)
	rx := make([]byte, 2048)
	_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err := cV2.ReadFromUDP(rx)
	if err != nil || n != 14 {
		t.Fatalf("truncated PMTU probe must return 14B PONG (anti-amplification), got n=%d err=%v", n, err)
	}

	// 3. Full authenticated 1302B PMTU probe (cap=1200) -> 1242B tagged padded PONG (< 1302B!).
	fullProbe := make([]byte, clientDataHdr+1200)
	copy(fullProbe[0:4], udpRelayMagic)
	fullProbe[4] = udpRelayVersion
	fullProbe[5] = udpRelayTypeRegister
	copy(fullProbe[6:6+relayNodeIDHeaderLen], nV2.ID)
	copy(fullProbe[6+relayNodeIDHeaderLen:baseRegLen], tokV2)
	copy(fullProbe[baseRegLen:baseRegLen+4], udpRelayPMTUTag)
	binary.BigEndian.PutUint16(fullProbe[baseRegLen+4:baseRegLen+6], 1200)
	fullProbe[baseRegLen+6] = udpRelayPMTUFlagProbe
	_, _ = cV2.WriteToUDP(fullProbe, relayAddr)
	_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err = cV2.ReadFromUDP(rx)
	if err != nil || n != serverDataHdr+1200 || string(rx[14:18]) != udpRelayPMTUTag {
		t.Fatalf("expected 1242B tagged PMTU PONG, got n=%d err=%v", n, err)
	}

	// 4. Before confirm, v2 peer S->C remains safely at 1120B (asymmetric path safety).
	payload1200 := make([]byte, 1200)
	_, _ = rand.Read(payload1200)
	if !srv.udpRelay.ForwardToUDP(nV1.ID, nV2.ID, payload1200) {
		t.Fatal("ForwardToUDP before confirm failed")
	}
	for i := 0; i < 2; i++ {
		_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, err = cV2.ReadFromUDP(rx)
		if err != nil || rx[5] != udpRelayTypeServerFrag {
			t.Fatalf("before confirm expected ServerFrag (%d), got type=%d err=%v", udpRelayTypeServerFrag, rx[5], err)
		}
	}

	// 5. Compact 73B confirm REGISTER (cap=1200) -> v2 peer receives single unfragmented 1200B DATA!
	var confirm [baseRegLen + udpRelayPMTUHeaderLen]byte
	copy(confirm[:baseRegLen], shortProbe[:baseRegLen])
	copy(confirm[baseRegLen:baseRegLen+4], udpRelayPMTUTag)
	binary.BigEndian.PutUint16(confirm[baseRegLen+4:baseRegLen+6], 1200)
	confirm[baseRegLen+6] = udpRelayPMTUFlagConfirm
	_, _ = cV2.WriteToUDP(confirm[:], relayAddr)
	_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err = cV2.ReadFromUDP(rx)
	if err != nil || n != 14 {
		t.Fatalf("confirm REGISTER expected 14B PONG, got n=%d err=%v", n, err)
	}

	// Send unfragmented 1200B DATA from cV1 -> nV2 and from cV2 -> nV1.
	sendData := func(c *net.UDPConn, src, dst string, tok, payload []byte) {
		f := make([]byte, clientDataHdr+len(payload))
		copy(f[0:4], udpRelayMagic)
		f[4] = udpRelayVersion
		f[5] = udpRelayTypeData
		copy(f[6:6+relayNodeIDHeaderLen], src)
		copy(f[6+relayNodeIDHeaderLen:6+relayNodeIDHeaderLen*2], dst)
		copy(f[6+relayNodeIDHeaderLen*2:clientDataHdr], tok)
		copy(f[clientDataHdr:], payload)
		if _, werr := c.WriteToUDP(f, relayAddr); werr != nil {
			t.Fatal(werr)
		}
	}

	sendData(cV1, nV1.ID, nV2.ID, tokV1, payload1200)
	_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, _, err = cV2.ReadFromUDP(rx)
	if err != nil || rx[5] != udpRelayTypeData || !bytes.Equal(rx[serverDataHdr:n], payload1200) {
		t.Fatalf("confirmed v2 peer expected single 1200B DATA frame, got type=%d n=%d err=%v", rx[5], n, err)
	}

	// Unprobed v1 peer still receives safe 2x 600B ServerFrag!
	sendData(cV2, nV2.ID, nV1.ID, tokV2, payload1200)
	for i := 0; i < 2; i++ {
		_ = cV1.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, err = cV1.ReadFromUDP(rx)
		if err != nil || rx[5] != udpRelayTypeServerFrag {
			t.Fatalf("unprobed v1 peer expected ServerFrag %d/2, got type=%d err=%v", i+1, rx[5], err)
		}
	}

	// 6. Plain 66B fallback REGISTER resets v2 peer back to 1120B fragmentation.
	sendPlainReg(cV2, nV2.ID, tokV2)
	sendData(cV1, nV1.ID, nV2.ID, tokV1, payload1200)
	for i := 0; i < 2; i++ {
		_ = cV2.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, _, err = cV2.ReadFromUDP(rx)
		if err != nil || rx[5] != udpRelayTypeServerFrag {
			t.Fatalf("after plain 66B REGISTER reset expected ServerFrag %d/2, got type=%d err=%v", i+1, rx[5], err)
		}
	}
}
