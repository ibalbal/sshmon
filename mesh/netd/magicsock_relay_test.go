package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"

	"github.com/gorilla/websocket"
)

func newTestMagicSock(t *testing.T, nodeID string) *MagicSock {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	ms, err := NewMagicSock(0, nodeID, pub, priv, nil, nil)
	if err != nil {
		t.Fatalf("NewMagicSock: %v", err)
	}
	t.Cleanup(func() { _ = ms.Close() })
	return ms
}

func randomUDPRelayToken(t *testing.T) ([]byte, string) {
	t.Helper()
	raw := make([]byte, udpRelayTokenSize)
	if _, err := rand.Read(raw); err != nil {
		t.Fatalf("rand.Read: %v", err)
	}
	return raw, base64.RawURLEncoding.EncodeToString(raw)
}

func TestMagicSockAsyncWSSDialSingleFlightAndNonBlockingWrite(t *testing.T) {
	ms := newTestMagicSock(t, "node-self-sf")
	ms.SetLazyRelayDial(true)

	var dialCount atomic.Int32
	dialStarted := make(chan struct{}, 4)
	dialCanceled := make(chan struct{}, 4)
	ms.relayDialer = &websocket.Dialer{
		HandshakeTimeout: 8 * time.Second,
		NetDialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			dialCount.Add(1)
			select {
			case dialStarted <- struct{}{}:
			default:
			}
			<-ctx.Done()
			select {
			case dialCanceled <- struct{}{}:
			default:
			}
			return nil, ctx.Err()
		},
	}

	ms.ConfigureRelay("http://127.0.0.1:1", "jwt-token", "node-self-sf")

	// Burst concurrent WriteTo & WriteMsgUDP calls while WSS dial is stalled.
	// None may block on the 8s dial timeout, and all must collapse into 1 single-flight dial.
	start := time.Now()
	const writers = 40
	var wg sync.WaitGroup
	wg.Add(writers)
	for i := 0; i < writers; i++ {
		i := i
		go func() {
			defer wg.Done()
			payload := []byte{byte(i), 1, 2, 3, 4}
			if i%2 == 0 {
				if n, err := ms.WriteTo(payload, RelayAddr{NodeID: "peer-target"}); err != nil || n != len(payload) {
					t.Errorf("WriteTo failed: n=%d err=%v", n, err)
				}
			} else {
				if n, _, err := ms.WriteMsgUDP(payload, nil, relayUDPAddr("peer-target")); err != nil || n != len(payload) {
					t.Errorf("WriteMsgUDP failed: n=%d err=%v", n, err)
				}
			}
		}()
	}
	wg.Wait()
	if elapsed := time.Since(start); elapsed > 200*time.Millisecond {
		t.Fatalf("relay writes blocked for %v while WSS dial was in flight", elapsed)
	}

	select {
	case <-dialStarted:
	case <-time.After(1 * time.Second):
		t.Fatal("expected async WSS dial to start")
	}
	time.Sleep(25 * time.Millisecond)
	if got := dialCount.Load(); got != 1 {
		t.Fatalf("expected single-flight dial count == 1, got %d", got)
	}

	// Overflow bounded outbound WSS queue and ensure drop-oldest stays non-blocking.
	ovStart := time.Now()
	for i := 0; i < relayTxQueueSize+64; i++ {
		if _, err := ms.WriteTo([]byte("overflow-frame"), RelayAddr{NodeID: "peer-target"}); err != nil {
			t.Fatalf("WriteTo overflow #%d returned error: %v", i, err)
		}
	}
	if elapsed := time.Since(ovStart); elapsed > 200*time.Millisecond {
		t.Fatalf("queue overflow blocked for %v", elapsed)
	}
	if drops := ms.relayTxDrops.Load(); drops == 0 {
		t.Fatal("expected non-zero relayTxDrops when exceeding bounded WSS queue")
	}
	if got := dialCount.Load(); got != 1 {
		t.Fatalf("expected dial count to stay 1 under burst, got %d", got)
	}

	// Closing MagicSock must cancel the in-flight dial immediately (no 8s hang / goroutine leak).
	if err := ms.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
		t.Fatalf("Close: %v", err)
	}
	select {
	case <-dialCanceled:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("in-flight async WSS dial context was not canceled on Close()")
	}
}

func TestMagicSockAsyncWSSQueueDeliveryAndOrderlyPong(t *testing.T) {
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	rxCh := make(chan []byte, 8)
	pongCh := make(chan string, 4)

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/relay" {
			http.NotFound(w, r)
			return
		}
		ws, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer ws.Close()
		ws.SetPongHandler(func(appData string) error {
			select {
			case pongCh <- appData:
			default:
			}
			return nil
		})
		_ = ws.WriteControl(websocket.PingMessage, []byte("ping-order-1"), time.Now().Add(2*time.Second))
		for {
			mt, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			if mt == websocket.BinaryMessage {
				cp := append([]byte(nil), data...)
				select {
				case rxCh <- cp:
				default:
				}
			}
		}
	}))
	defer ts.Close()

	ms := newTestMagicSock(t, "node-wss-cli")
	ms.SetLazyRelayDial(true)
	ms.ConfigureRelay(ts.URL, "valid-token", "node-wss-cli")

	firstPayload := []byte("queued-before-connect")
	if _, err := ms.WriteTo(firstPayload, RelayAddr{NodeID: "peer-dst"}); err != nil {
		t.Fatalf("WriteTo before connect: %v", err)
	}

	select {
	case frame := <-rxCh:
		if len(frame) != relayHeaderSize+len(firstPayload) {
			t.Fatalf("unexpected frame len %d", len(frame))
		}
		if !bytes.Equal(frame[relayHeaderSize:], firstPayload) {
			t.Fatalf("payload mismatch: got %q, want %q", frame[relayHeaderSize:], firstPayload)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for queued frame after async WSS connect")
	}

	select {
	case gotPong := <-pongCh:
		if gotPong != "ping-order-1" {
			t.Fatalf("pong payload = %q, want %q", gotPong, "ping-order-1")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for orderly Pong frame from writer goroutine")
	}
}

func TestMagicSockConfigureRelayRegionsAsyncCoalesceAndStickyLiveness(t *testing.T) {
	ms := newTestMagicSock(t, "node-sticky")
	_, tokB64 := randomUDPRelayToken(t)

	ep1 := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 44201}
	ep2 := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 44202}
	ep3 := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 44203}

	ms.ConfigureRelayRegions("https://relay.example.com", 44201, tokB64, []proto.RelayRegion{
		{ID: "us-west", Name: "US West", Host: "127.0.0.1", UDPRelayPort: ep1.Port},
	})

	// Simulate PONG from ep1 so ep1 is proven alive.
	var pong [14]byte
	copy(pong[0:4], udpRelayMagic)
	pong[4] = udpRelayVersion
	pong[5] = udpRelayTypePong
	binary.BigEndian.PutUint64(pong[6:14], uint64(time.Now().UnixNano()))
	ms.handleUDPRelayPacket(&net.UDPAddr{IP: append(net.IP(nil), ep1.IP...), Port: ep1.Port}, pong[:])

	if !ms.IsUDPRelayActive() {
		t.Fatal("expected UDP relay active after initial PONG")
	}
	prevPongNs := ms.lastUDPRelayPongNs.Load()
	if prevPongNs == 0 {
		t.Fatal("expected non-zero lastUDPRelayPongNs")
	}

	// Simulate round-robin / dual-stack DNS flip of "us-west" to ep2.
	ms.ConfigureRelayRegions("https://relay.example.com", 44202, tokB64, []proto.RelayRegion{
		{ID: "us-west", Name: "US West", Host: "127.0.0.1", UDPRelayPort: ep2.Port},
	})
	if !ms.IsUDPRelayActive() {
		t.Fatal("UDP relay dropped active state on DNS flip (spurious WSS fallback!)")
	}
	if got := ms.lastUDPRelayPongNs.Load(); got == 0 {
		t.Fatal("lastUDPRelayPongNs was zeroed across DNS flip while previous endpoint was alive")
	}
	target, _, ok := ms.selectUDPRelayTarget("peer-x")
	if !ok || target == nil || target.Port != ep1.Port {
		t.Fatalf("expected sticky routing to proven ep1 (%d), got %v (ok=%v)", ep1.Port, target, ok)
	}

	// Once ep2 responds with PONG, switch smoothly to ep2 and prune sticky ep1.
	binary.BigEndian.PutUint64(pong[6:14], uint64(time.Now().UnixNano()+100))
	ms.handleUDPRelayPacket(&net.UDPAddr{IP: append(net.IP(nil), ep2.IP...), Port: ep2.Port}, pong[:])

	target, _, ok = ms.selectUDPRelayTarget("peer-x")
	if !ok || target == nil || target.Port != ep2.Port {
		t.Fatalf("expected smooth switch to ep2 (%d) after PONG, got %v (ok=%v)", ep2.Port, target, ok)
	}
	ms.udpRelayMu.RLock()
	regionCount := len(ms.udpRelayRegions)
	ms.udpRelayMu.RUnlock()
	if regionCount != 1 {
		t.Fatalf("expected sticky duplicate pruned after new IP PONG, got %d regions", regionCount)
	}

	// Coalesce burst of async updates: final update (ep3) must win cleanly without blocking caller.
	start := time.Now()
	for i := 0; i < 10; i++ {
		port := 44210 + i
		if i == 9 {
			port = ep3.Port
		}
		ms.ConfigureRelayRegionsAsync("https://relay.example.com", port, tokB64, []proto.RelayRegion{
			{ID: "us-west", Name: "US West", Host: "127.0.0.1", UDPRelayPort: port},
		})
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("ConfigureRelayRegionsAsync blocked for %v", elapsed)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ms.udpRelayMu.RLock()
		foundEp3 := false
		for _, r := range ms.udpRelayRegions {
			if r.udpAddr != nil && r.udpAddr.Port == ep3.Port && !r.sticky {
				foundEp3 = true
				break
			}
		}
		ms.udpRelayMu.RUnlock()
		if foundEp3 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("timed out waiting for final coalesced async relay region update")
}

func startMockSMURServer(t *testing.T, mode string) (*net.UDPAddr, chan []byte, func()) {
	t.Helper()
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock SMUR: %v", err)
	}
	dataCh := make(chan []byte, 64)
	stopCh := make(chan struct{})
	var seq atomic.Uint64
	go func() {
		buf := make([]byte, 4096)
		for {
			n, src, err := conn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			if n < 6 || string(buf[0:4]) != udpRelayMagic || buf[4] != udpRelayVersion {
				continue
			}
			// Simulate strict 1280B IPv6 tunnel (max outer UDP payload 1232B).
			if mode == "strict1280" && n > 1232 {
				continue
			}
			switch buf[5] {
			case udpRelayTypeRegister:
				const baseLen = 6 + relayHeaderSize + udpRelayTokenSize
				const clientDataHdr = 6 + relayHeaderSize*2 + udpRelayTokenSize
				const serverDataHdr = 6 + relayHeaderSize
				ts := uint64(time.Now().UnixNano()) + seq.Add(1000)
				if mode == "v2" && n >= baseLen+udpRelayPMTUHeaderLen && string(buf[baseLen:baseLen+4]) == udpRelayPMTUTag {
					reqCap := int(binary.BigEndian.Uint16(buf[baseLen+4 : baseLen+6]))
					flags := buf[baseLen+6]
					if flags&udpRelayPMTUFlagProbe != 0 && n >= clientDataHdr+reqCap {
						pong := make([]byte, serverDataHdr+reqCap)
						copy(pong[0:4], udpRelayMagic)
						pong[4] = udpRelayVersion
						pong[5] = udpRelayTypePong
						binary.BigEndian.PutUint64(pong[6:14], ts)
						copy(pong[14:18], udpRelayPMTUTag)
						binary.BigEndian.PutUint16(pong[18:20], uint16(reqCap))
						_, _ = conn.WriteToUDP(pong, src)
						continue
					}
					if flags&udpRelayPMTUFlagConfirm != 0 {
						cp := append([]byte(nil), buf[:n]...)
						select {
						case dataCh <- cp:
						default:
						}
					}
				}
				var pong [14]byte
				copy(pong[0:4], udpRelayMagic)
				pong[4] = udpRelayVersion
				pong[5] = udpRelayTypePong
				binary.BigEndian.PutUint64(pong[6:14], ts)
				_, _ = conn.WriteToUDP(pong[:], src)
			case udpRelayTypeData, udpRelayTypeClientFrag:
				cp := append([]byte(nil), buf[:n]...)
				select {
				case dataCh <- cp:
				default:
				}
			}
		}
	}()
	return conn.LocalAddr().(*net.UDPAddr), dataCh, func() {
		select {
		case <-stopCh:
		default:
			close(stopCh)
		}
		_ = conn.Close()
	}
}

func TestMagicSockSMURBackwardsCompatiblePMTUAndFragFallback(t *testing.T) {
	payload1200 := make([]byte, 1200)
	_, _ = rand.Read(payload1200)

	t.Run("V2ServerUnfragmented1200B", func(t *testing.T) {
		addr, rxCh, cleanup := startMockSMURServer(t, "v2")
		defer cleanup()

		ms := newTestMagicSock(t, "node-v2-cli")
		_, tokB64 := randomUDPRelayToken(t)
		ms.ConfigureRelayRegions("http://127.0.0.1", addr.Port, tokB64, []proto.RelayRegion{
			{ID: "r1", Host: "127.0.0.1", UDPRelayPort: addr.Port},
		})

		// Wait for PMTU probe PONG + confirm REGISTER.
		var gotConfirm bool
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			select {
			case pkt := <-rxCh:
				if pkt[5] == udpRelayTypeRegister && len(pkt) == 6+relayHeaderSize+udpRelayTokenSize+udpRelayPMTUHeaderLen {
					gotConfirm = true
				}
			case <-time.After(10 * time.Millisecond):
			}
			if gotConfirm {
				break
			}
		}
		if !gotConfirm {
			t.Fatal("expected v2 client to emit compact PMTU confirm REGISTER after padded PONG")
		}

		if _, err := ms.WriteTo(payload1200, RelayAddr{NodeID: "peer-b"}); err != nil {
			t.Fatalf("WriteTo 1200B: %v", err)
		}
		select {
		case pkt := <-rxCh:
			const hdrLen = 6 + relayHeaderSize*2 + udpRelayTokenSize
			if pkt[5] != udpRelayTypeData {
				t.Fatalf("expected unfragmented udpRelayTypeData (%d), got type %d", udpRelayTypeData, pkt[5])
			}
			if !bytes.Equal(pkt[hdrLen:], payload1200) {
				t.Fatalf("1200B unfragmented payload mismatch: got %d bytes", len(pkt)-hdrLen)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for unfragmented 1200B DATA frame")
		}
	})

	t.Run("V1ServerUnfragmented1200B", func(t *testing.T) {
		addr, rxCh, cleanup := startMockSMURServer(t, "v1")
		defer cleanup()

		ms := newTestMagicSock(t, "node-v1-compat")
		_, tokB64 := randomUDPRelayToken(t)
		ms.ConfigureRelayRegions("http://127.0.0.1", addr.Port, tokB64, []proto.RelayRegion{
			{ID: "r1", Host: "127.0.0.1", UDPRelayPort: addr.Port},
		})

		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			_, _, _, maxInner, ok := ms.selectUDPRelayTargetWithMTU("peer-b")
			if ok && maxInner >= 1200 {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		if _, _, _, maxInner, ok := ms.selectUDPRelayTargetWithMTU("peer-b"); !ok || maxInner < 1200 {
			t.Fatalf("expected v1-compatible PMTU unlock >= 1200, got ok=%v maxInner=%d", ok, maxInner)
		}

		if _, err := ms.WriteTo(payload1200, RelayAddr{NodeID: "peer-b"}); err != nil {
			t.Fatalf("WriteTo 1200B against v1 server: %v", err)
		}
		select {
		case pkt := <-rxCh:
			if pkt[5] != udpRelayTypeData {
				t.Fatalf("expected single udpRelayTypeData frame against v1 server, got type %d", pkt[5])
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for 1200B frame against v1 server")
		}
	})

	t.Run("Strict1280BTunnelFallbackTo1120BFrags", func(t *testing.T) {
		addr, rxCh, cleanup := startMockSMURServer(t, "strict1280")
		defer cleanup()

		ms := newTestMagicSock(t, "node-1280")
		_, tokB64 := randomUDPRelayToken(t)
		ms.ConfigureRelayRegions("http://127.0.0.1", addr.Port, tokB64, []proto.RelayRegion{
			{ID: "r1", Host: "127.0.0.1", UDPRelayPort: addr.Port},
		})
		// Fire a second back-to-back REGISTER to ensure multiple small PONGs never falsely unlock 1200B.
		ms.sendUDPRelayRegister()

		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) && !ms.IsUDPRelayActive() {
			time.Sleep(10 * time.Millisecond)
		}
		if !ms.IsUDPRelayActive() {
			t.Fatal("expected UDP relay active via small 66B REGISTER on strict 1280B path")
		}
		time.Sleep(40 * time.Millisecond)
		if _, _, _, maxInner, _ := ms.selectUDPRelayTargetWithMTU("peer-b"); maxInner != udpRelayMaxInnerPayload {
			t.Fatalf("false-positive PMTU unlock on strict 1280B tunnel: got %d, want %d", maxInner, udpRelayMaxInnerPayload)
		}

		if _, err := ms.WriteTo(payload1200, RelayAddr{NodeID: "peer-b"}); err != nil {
			t.Fatalf("WriteTo 1200B on 1280B tunnel: %v", err)
		}
		const fragHdrLen = 6 + relayHeaderSize*2 + udpRelayTokenSize + 4
		var frags [][]byte
		for i := 0; i < 2; i++ {
			select {
			case pkt := <-rxCh:
				if pkt[5] != udpRelayTypeClientFrag {
					t.Fatalf("expected udpRelayTypeClientFrag (%d) on 1280B tunnel, got %d", udpRelayTypeClientFrag, pkt[5])
				}
				if len(pkt)-fragHdrLen > udpRelayMaxInnerPayload {
					t.Fatalf("fragment slice %d exceeds 1120B safe cap", len(pkt)-fragHdrLen)
				}
				frags = append(frags, pkt)
			case <-time.After(2 * time.Second):
				t.Fatalf("timed out waiting for fragment %d/2", i+1)
			}
		}
		if len(frags) != 2 {
			t.Fatalf("expected 2 fragments, got %d", len(frags))
		}
	})

	t.Run("PathMTUDropRevertsTo1120B", func(t *testing.T) {
		addr, _, cleanup := startMockSMURServer(t, "strict1280")
		defer cleanup()

		ms := newTestMagicSock(t, "node-revert")
		_, tokB64 := randomUDPRelayToken(t)
		ms.ConfigureRelayRegions("http://127.0.0.1", addr.Port, tokB64, []proto.RelayRegion{
			{ID: "r1", Host: "127.0.0.1", UDPRelayPort: addr.Port},
		})
		ms.udpRelayMu.Lock()
		r := ms.udpRelayRegions[0]
		atomic.StoreInt64(&r.lastPongNs, time.Now().UnixNano())
		atomic.StoreInt32(&r.pmtuCap, udpRelayProbedInnerPayload)
		r.pmtuV2 = true
		r.pendingPaddedRegs = 1
		r.lastProbeSentNs = time.Now().Add(-11 * time.Second).UnixNano()
		ms.udpRelayMu.Unlock()

		// Missed wave 1 -> still 1200 (pmtuProbesMissed = 1).
		ms.sendUDPRelayRegister()
		ms.udpRelayMu.Lock()
		r.lastProbeSentNs = time.Now().Add(-11 * time.Second).UnixNano()
		ms.udpRelayMu.Unlock()

		// Missed wave 2 -> automatic revert to 1120B.
		ms.sendUDPRelayRegister()
		if _, _, _, maxInner, _ := ms.selectUDPRelayTargetWithMTU("peer-b"); maxInner != udpRelayMaxInnerPayload {
			t.Fatalf("expected PMTU revert to %d after 2 missed probe waves, got %d", udpRelayMaxInnerPayload, maxInner)
		}
	})
}

func TestClientFragReassemblerCapacityAndReuse(t *testing.T) {
	var asm clientFragReassembler
	now := time.Now()

	// Exceed old 64-slot table with 160 interleaved out-of-order 2-fragment datagrams.
	const count = 160
	expected := make([][]byte, count)
	for i := 0; i < count; i++ {
		p := make([]byte, 1200)
		binary.BigEndian.PutUint16(p[0:2], uint16(i))
		binary.BigEndian.PutUint16(p[1198:1200], uint16(i^0xffff))
		expected[i] = p
		if out := asm.push("peer-a", uint16(i+1), 1, 2, p[600:], now); out != nil {
			t.Fatalf("msg %d completed early", i)
		}
	}
	for i := 0; i < count; i++ {
		out := asm.push("peer-a", uint16(i+1), 0, 2, expected[i][:600], now)
		if !bytes.Equal(out, expected[i]) {
			t.Fatalf("msg %d reassembly mismatch (got len %d)", i, len(out))
		}
	}

	// Verify max 8-fragment reassembly (mask wrap-around check).
	big := make([]byte, 8*400)
	_, _ = rand.Read(big)
	for idx := byte(7); idx > 0; idx-- {
		if out := asm.push("peer-8", 777, idx, 8, big[int(idx)*400:int(idx+1)*400], now); out != nil {
			t.Fatalf("8-frag msg completed early at idx %d", idx)
		}
	}
	gotBig, poolBuf := asm.pushWithPool("peer-8", 777, 0, 8, big[:400], now, true)
	if poolBuf != nil {
		rxPacketBufPool.Put(poolBuf)
	}
	if !bytes.Equal(gotBig, big) {
		t.Fatalf("8-frag reassembly mismatch: got %d bytes, want %d", len(gotBig), len(big))
	}
}

func TestMagicSockSMURDataRXConcurrentNoRegionRepick(t *testing.T) {
	ms := newTestMagicSock(t, "node-rx-fast")
	_, tokB64 := randomUDPRelayToken(t)
	ep := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 44301}
	ms.ConfigureRelayRegions("http://127.0.0.1", ep.Port, tokB64, []proto.RelayRegion{
		{ID: "r1", Host: "127.0.0.1", UDPRelayPort: ep.Port},
	})

	var homeChanges atomic.Int32
	ms.SetHomeRelayCallback(func(string, time.Duration) {
		homeChanges.Add(1)
	})
	ms.udpRelayMu.Lock()
	ms.homeRelayID = "other-region"
	ms.udpRelayMu.Unlock()

	frame := make([]byte, 6+relayHeaderSize+16)
	copy(frame[0:4], udpRelayMagic)
	frame[4] = udpRelayVersion
	frame[5] = udpRelayTypeData
	copy(frame[6:6+relayHeaderSize], "peer-sender")
	copy(frame[6+relayHeaderSize:], []byte("0123456789abcdef"))

	var wg sync.WaitGroup
	wg.Add(3)
	go func() {
		defer wg.Done()
		for i := 0; i < 500; i++ {
			ms.handleUDPRelayPacket(&net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: ep.Port}, frame)
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 500; i++ {
			_, _, _ = ms.selectUDPRelayTarget("peer-sender")
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 500; i++ {
			_ = ms.IsUDPRelayActive()
		}
	}()
	wg.Wait()
	time.Sleep(20 * time.Millisecond)

	if homeChanges.Load() != 0 {
		t.Fatalf("DATA packets must not re-run pickBestUDPRelayRegionLocked, got %d changes", homeChanges.Load())
	}
	if !ms.IsUDPRelayActive() {
		t.Fatal("expected DATA packets to refresh UDP relay liveness atomically")
	}

	// Verify PONG DOES trigger region selection.
	var pong [14]byte
	copy(pong[0:4], udpRelayMagic)
	pong[4] = udpRelayVersion
	pong[5] = udpRelayTypePong
	binary.BigEndian.PutUint64(pong[6:14], uint64(time.Now().UnixNano()))
	ms.handleUDPRelayPacket(&net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: ep.Port}, pong[:])
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) && homeChanges.Load() == 0 {
		time.Sleep(5 * time.Millisecond)
	}
	if homeChanges.Load() != 1 {
		t.Fatalf("expected PONG to trigger home relay selection once, got %d", homeChanges.Load())
	}
}
