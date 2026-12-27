package netd

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
)

func TestDaemonEgressPolicyDecouplesDirectSSHFromMesh(t *testing.T) {
	svc, err := connsvc.New(connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)

	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), ConnService: svc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	d.stateMu.Lock()
	d.session.ServerURL = "https://192.0.2.10"
	d.stateMu.Unlock()
	d.refreshMeshBypass()

	policy := d.EgressPolicy()

	// Fresh desktop defaults: DirectSSH and all Mesh purposes are DirectOS; public DNS/STUN off; coordinator STUN on.
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "srv-1"); dec.Mode != bypass.EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN || !dec.AllowCoordinatorSTUN {
		t.Fatalf("fresh directSSH = %+v", dec)
	}
	for _, p := range []bypass.EgressPurpose{bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressSTUN, bypass.EgressDNS} {
		dec := policy.ResolveDialPolicy(p, "")
		if dec.Mode != bypass.EgressDirectOS || dec.AllowPublicDNSFallback || dec.AllowPublicSTUN || !dec.AllowCoordinatorSTUN || dec.CanonicalHostKey != "" {
			t.Fatalf("fresh %s = %+v", p, dec)
		}
	}

	// Enabling DirectSSH bypass (global + per-host) MUST NOT enable Mesh bypass on daemon or MagicSock.
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{
		BypassTUN: true,
		PerHost:   map[string]proto.BypassOverride{"srv-1": proto.BypassOn},
	}, http.StatusOK, nil)
	if d.magicsock.BypassTUNEnabled() || d.isBypassTUNEnabled() {
		t.Fatalf("DirectSSH bypass leaked into Mesh: magicsock=%t daemon=%t", d.magicsock.BypassTUNEnabled(), d.isBypassTUNEnabled())
	}
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "srv-1"); dec.Mode != bypass.EgressBypassBestEffort {
		t.Fatalf("srv-1 directSSH = %+v, want bypassBestEffort", dec)
	}
	for _, p := range []bypass.EgressPurpose{bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressSTUN, bypass.EgressDNS} {
		if dec := policy.ResolveDialPolicy(p, ""); dec.Mode != bypass.EgressDirectOS {
			t.Fatalf("DirectSSH bypass leaked into %s: %+v", p, dec)
		}
	}

	// Enabling MeshBypassTUN + StrictEgress enables strict bypass on ALL Mesh purposes while DirectSSH stays DirectOS!
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{
		BypassTUN:     false,
		MeshBypassTUN: true,
		StrictEgress:  true,
	}, http.StatusOK, nil)
	if !d.magicsock.BypassTUNEnabled() || !d.isBypassTUNEnabled() {
		t.Fatalf("MeshBypassTUN did not activate on daemon/magicsock")
	}
	if dec := policy.ResolveDialPolicy(bypass.EgressDirectSSH, "srv-1"); dec.Mode != bypass.EgressDirectOS {
		t.Fatalf("MeshBypassTUN leaked into directSSH: %+v", dec)
	}
	for _, p := range []bypass.EgressPurpose{bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressSTUN, bypass.EgressDNS} {
		if dec := policy.ResolveDialPolicy(p, ""); dec.Mode != bypass.EgressBypassStrict {
			t.Fatalf("Mesh %s = %+v, want bypassStrict", p, dec)
		}
	}

	// Stale loopback session.ServerURL MUST NOT globally exempt coordination / Mesh / STUN
	// from EgressPolicy; loopback exemptions are evaluated per actual dial destination!
	d.stateMu.Lock()
	d.session.ServerURL = "http://127.0.0.1:18080"
	d.netPrefs.EnablePublicSTUN = true
	d.stateMu.Unlock()
	d.refreshMeshBypass()
	if dec := policy.ResolveDialPolicy(bypass.EgressCoordination, ""); dec.Mode != bypass.EgressBypassStrict {
		t.Fatalf("stale loopback session.ServerURL downgraded EgressCoordination: %+v", dec)
	}
	if dec := policy.ResolveDialPolicy(bypass.EgressSTUN, ""); dec.Mode != bypass.EgressBypassStrict || !dec.AllowPublicSTUN || !dec.AllowCoordinatorSTUN {
		t.Fatalf("STUN decision with EnablePublicSTUN=true = %+v", dec)
	}
}

func TestDaemonLoopbackSessionDoesNotExemptNewRemoteCoordinatorLogin(t *testing.T) {
	svc, err := connsvc.New(connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)

	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), ConnService: svc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })

	// Current session points to a loopback coordinator.
	d.stateMu.Lock()
	d.session.LoggedIn = true
	d.session.ServerURL = "http://127.0.0.1:18080"
	d.stateMu.Unlock()

	// Enable MeshBypassTUN + StrictEgress.
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{
		MeshBypassTUN: true,
		StrictEgress:  true,
	}, http.StatusOK, nil)

	// Attempting to login to a new remote Fake-IP coordinator BEFORE session.ServerURL updates
	// MUST enforce EgressBypassStrict and fail closed with ErrRouteUnavailable!
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := d.authenticate(ctx, false, "https://198.18.0.77:8443", "alice", "secret", "", "mac"); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("login to remote coordinator with stale loopback session = %v, want ErrRouteUnavailable", err)
	}

	// Meanwhile an actual loopback HTTP destination still succeeds via target-based loopback exemption.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, srv.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := d.httpClient.Do(req)
	if err != nil {
		t.Fatalf("actual loopback target failed under strict mode: %v", err)
	}
	_ = resp.Body.Close()
}

func TestEgressHTTPTransportRotatesActiveConnectionsOnPolicyChange(t *testing.T) {
	var serverAccepted atomic.Int32
	holdStream := make(chan struct{})
	streamEntered := make(chan struct{}, 1)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/stream" {
			w.WriteHeader(http.StatusOK)
			if f, ok := w.(http.Flusher); ok {
				f.Flush()
			}
			select {
			case streamEntered <- struct{}{}:
			default:
			}
			select {
			case <-holdStream:
			case <-r.Context().Done():
			}
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	srv.EnableHTTP2 = true
	srv.Config.ConnState = func(_ net.Conn, st http.ConnState) {
		if st == http.StateNew {
			serverAccepted.Add(1)
		}
	}
	srv.StartTLS()
	defer func() {
		close(holdStream)
		srv.Close()
	}()

	var dialCalls atomic.Int32
	egressTr := newEgressHTTPTransport(func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialCalls.Add(1)
		var d net.Dialer
		return d.DialContext(ctx, network, addr)
	})
	egressTr.tlsConfig = srv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	egressTr.RotatePolicyGeneration() // apply tlsConfig to initial generation
	client := &http.Client{Transport: egressTr}

	// 1. Open an ACTIVE HTTP/2 stream (response body kept open!) and verify multiplexed gen-1 reuse.
	streamResp, err := client.Get(srv.URL + "/stream")
	if err != nil {
		t.Fatalf("active HTTP/2 stream open failed: %v", err)
	}
	if streamResp.ProtoMajor != 2 {
		t.Fatalf("expected HTTP/2 active stream, got HTTP/%d", streamResp.ProtoMajor)
	}
	<-streamEntered

	resp2, err := client.Get(srv.URL + "/ping")
	if err != nil {
		t.Fatalf("multiplexed gen-1 HTTP/2 ping failed: %v", err)
	}
	_ = resp2.Body.Close()
	if got := dialCalls.Load(); got != 1 {
		t.Fatalf("expected 1 shared HTTP/2 TCP connection before rotation, got %d", got)
	}

	// 2. Rotate policy generation WHILE the HTTP/2 stream is still open:
	//    old active HTTP/2 TCP socket is closed and next request MUST dial a fresh HTTP/2 socket!
	egressTr.RotatePolicyGeneration()
	buf := make([]byte, 16)
	if _, rerr := streamResp.Body.Read(buf); rerr == nil {
		t.Fatal("expected active gen-1 HTTP/2 stream body read to fail after RotatePolicyGeneration")
	}
	_ = streamResp.Body.Close()

	resp3, err := client.Get(srv.URL + "/ping")
	if err != nil {
		t.Fatalf("post-rotation HTTP/2 request failed: %v", err)
	}
	if resp3.ProtoMajor != 2 {
		t.Fatalf("expected HTTP/2 after rotation, got HTTP/%d", resp3.ProtoMajor)
	}
	_ = resp3.Body.Close()
	if got := dialCalls.Load(); got != 2 || serverAccepted.Load() != 2 {
		t.Fatalf("expected fresh HTTP/2 TCP connection after RotatePolicyGeneration: dials=%d accepted=%d", dialCalls.Load(), serverAccepted.Load())
	}

	// 3. In-flight gen dial MUST be immediately cancelled when RotatePolicyGeneration() runs!
	dialStarted := make(chan struct{})
	dialCanceled := make(chan error, 1)
	slowTr := newEgressHTTPTransport(func(ctx context.Context, _, _ string) (net.Conn, error) {
		close(dialStarted)
		<-ctx.Done()
		dialCanceled <- ctx.Err()
		return nil, ctx.Err()
	})
	slowClient := &http.Client{Transport: slowTr}
	reqDone := make(chan error, 1)
	go func() {
		resp, derr := slowClient.Get("http://192.0.2.1:8080/hang")
		if resp != nil {
			_ = resp.Body.Close()
		}
		reqDone <- derr
	}()
	<-dialStarted
	slowTr.RotatePolicyGeneration()
	select {
	case err := <-dialCanceled:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("in-flight dial cancel err = %v, want context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("RotatePolicyGeneration did not cancel prior-generation in-flight HTTP dial")
	}
	<-reqDone
}

func TestDaemonCoordinationHTTPAndWSDialStrictFailClosed(t *testing.T) {
	svc, err := connsvc.New(connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)

	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), ConnService: svc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })

	// Enable MeshBypassTUN + StrictEgress before login (session.ServerURL == "").
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{
		BypassTUN:     false,
		MeshBypassTUN: true,
		StrictEgress:  true,
	}, http.StatusOK, nil)

	// Both HTTP coordination client and WS signal dialer must dial through EgressPolicy(EgressCoordination)
	// and fail closed with ErrRouteUnavailable on a Fake-IP target instead of falling back to TUN.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://198.18.0.5:8080/api/v1/hello", nil)
	if err != nil {
		t.Fatal(err)
	}
	if resp, err := d.httpClient.Do(req); !errors.Is(err, conn.ErrRouteUnavailable) {
		if resp != nil {
			_ = resp.Body.Close()
		}
		t.Fatalf("coordination HTTP client strict fail-closed err = %v, want ErrRouteUnavailable", err)
	}
	if c, _, err := d.wsDialer.DialContext(ctx, "ws://198.18.0.5:8080/signal", nil); !errors.Is(err, conn.ErrRouteUnavailable) {
		if c != nil {
			_ = c.Close()
		}
		t.Fatalf("coordination WS dialer strict fail-closed err = %v, want ErrRouteUnavailable", err)
	}
}

// TestObservableMagicSockSTUNRespectsPublicVsCoordinatorPolicy uses real local UDP
// sockets to prove zero third-party public STUN packets leave when AllowPublicSTUN=false
// while coordinator built-in STUN (AllowCoordinatorSTUN=true) succeeds.
func TestObservableMagicSockSTUNRespectsPublicVsCoordinatorPolicy(t *testing.T) {
	startMockSTUN := func(mapped netip.AddrPort) (*net.UDPConn, *atomic.Int32) {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = c.Close() })
		var count atomic.Int32
		go func() {
			buf := make([]byte, 512)
			for {
				n, addr, err := c.ReadFromUDP(buf)
				if err != nil {
					return
				}
				count.Add(1)
				if n >= 20 {
					var txID [12]byte
					copy(txID[:], buf[8:20])
					resp := buildMockSTUNResponse(txID, mapped)
					_, _ = c.WriteToUDP(resp, addr)
				}
			}
		}()
		return c, &count
	}

	coord1, coord1Count := startMockSTUN(netip.MustParseAddrPort("203.0.113.50:41820"))
	coord2, coord2Count := startMockSTUN(netip.MustParseAddrPort("203.0.113.50:41820"))
	pubTrap, pubTrapCount := startMockSTUN(netip.MustParseAddrPort("198.51.100.77:55555"))

	ms := newTestMagicSock(t, "node-stun-policy")

	// Install policy with AllowCoordinatorSTUN=true, AllowPublicSTUN=false (default!).
	allowPublic := atomic.Bool{}
	allowCoord := atomic.Bool{}
	allowCoord.Store(true)
	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{
			AllowPublicSTUN:         allowPublic.Load(),
			CoordinatorSTUNDisabled: !allowCoord.Load(),
		}
	}))

	// ProbeNATWithOptions with opts.EnablePublicSTUN=true MUST STILL obey EgressPolicy AllowPublicSTUN=false!
	// Pass a non-loopback dummy coord address? Wait: loopback coord1/coord2 short-circuits loopback check only if
	// isLoopbackSTUNAddr is true, so test both:
	// (a) Coordinator STUN on loopback succeeds while public STUN trap receives 0 packets;
	nat, _, _ := ms.ProbeNATWithOptions(context.Background(), coord1.LocalAddr().String(), coord2.LocalAddr().String(), NATProbeOptions{
		EnablePublicSTUN:  true,
		PublicSTUNServers: []string{pubTrap.LocalAddr().String()},
	})
	if nat != proto.NATEasyCone {
		t.Fatalf("coordinator dual-STUN NAT = %q, want easy_cone", nat)
	}
	if coord1Count.Load() == 0 || coord2Count.Load() == 0 {
		t.Fatalf("expected coordinator STUN probes, got c1=%d c2=%d", coord1Count.Load(), coord2Count.Load())
	}
	if pubTrapCount.Load() != 0 {
		t.Fatalf("third-party public STUN trap received %d packets while AllowPublicSTUN=false, want 0", pubTrapCount.Load())
	}

	// (b) When stunAddr1/stunAddr2 are empty (non-loopback) and AllowPublicSTUN=false, public STUN trap STILL gets 0 packets!
	ms.ProbeNATWithOptions(context.Background(), "", "", NATProbeOptions{
		EnablePublicSTUN:  true,
		PublicSTUNServers: []string{pubTrap.LocalAddr().String()},
	})
	time.Sleep(40 * time.Millisecond)
	if pubTrapCount.Load() != 0 {
		t.Fatalf("third-party public STUN trap received %d packets when policy AllowPublicSTUN=false, want 0", pubTrapCount.Load())
	}

	// (c) Explicit opt-in AllowPublicSTUN=true contacts the configured public STUN server.
	allowPublic.Store(true)
	ms.ProbeNATWithOptions(context.Background(), "", "", NATProbeOptions{
		EnablePublicSTUN:  true,
		PublicSTUNServers: []string{pubTrap.LocalAddr().String()},
	})
	if pubTrapCount.Load() == 0 {
		t.Fatal("expected explicit opt-in AllowPublicSTUN=true to probe configured public STUN server")
	}

	// (d) Disabling coordinator STUN sends 0 packets to coordinator STUN.
	allowPublic.Store(false)
	allowCoord.Store(false)
	c1Before, c2Before := coord1Count.Load(), coord2Count.Load()
	ms.ProbeNATWithOptions(context.Background(), coord1.LocalAddr().String(), coord2.LocalAddr().String(), NATProbeOptions{})
	if coord1Count.Load() != c1Before || coord2Count.Load() != c2Before {
		t.Fatalf("coordinator STUN received packets despite AllowCoordinatorSTUN=false")
	}
}

func TestMagicSockStrictEgressFailsClosedWithoutOSFallback(t *testing.T) {
	ms := newTestMagicSock(t, "node-strict-udp")
	ms.egressSupportsBind = func() bool { return true }
	ms.egressRoutingSnapFn = func() bypass.RoutingSnapshot { return bypass.RoutingSnapshot{} }
	ms.egressStrictCheckFn = func(bypass.RoutingSnapshot, bool) (int, bool, error) {
		return 0, false, bypass.RouteUnavailable(bypass.EgressMeshPeer, "no physical default uplink for proxy TUN", nil)
	}

	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{
			BypassTUNSupported: true,
			MeshBypass:         true,
			StrictEgress:       true,
		}
	}))

	wanTarget := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 25), Port: 41820}

	// 1. Primary UDP WriteTo MUST fail closed with conn.ErrRouteUnavailable!
	if _, err := ms.WriteTo([]byte("probe"), wanTarget); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict WriteTo err = %v, want ErrRouteUnavailable", err)
	}
	// 2. OOB WriteMsgUDP MUST ALSO fail closed with conn.ErrRouteUnavailable!
	if _, _, err := ms.WriteMsgUDP([]byte("probe"), nil, wanTarget); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict WriteMsgUDP err = %v, want ErrRouteUnavailable", err)
	}
	// 3. STUN query to non-loopback MUST fail closed with conn.ErrRouteUnavailable!
	if _, err := ms.querySTUNOnce(context.Background(), "203.0.113.25:3478"); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict STUN err = %v, want ErrRouteUnavailable", err)
	}
	// 4. Birthday aux socket bind helper MUST fail closed via strict target resolver!
	auxConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer auxConn.Close()
	ms.egressStrictTargetFn = func(netip.Addr, bypass.EgressPurpose) (int, bool, error) {
		return 0, false, bypass.RouteUnavailable(bypass.EgressMeshPeer, "narrow virtual route without physical default", nil)
	}
	if _, _, err := ms.bindAuxSocketForEgress(auxConn, wanTarget); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict bindAuxSocketForEgress err = %v, want ErrRouteUnavailable", err)
	}

	// 5. Simulate successful strict bind followed by guard trip (firewall blackhole):
	//    per #124 explicit ruling, tripBypassGuard MUST unbind the dead physical interface
	//    AND set qualified=false fail-closed so subsequent writes return ErrRouteUnavailable!
	var unbind4Calls, unbind6Calls atomic.Int32
	var failGuardUnbind atomic.Bool
	ms.egressStrictCheckFn = func(bypass.RoutingSnapshot, bool) (int, bool, error) {
		return 6, true, nil
	}
	ms.egressBindStrictFn = func(_ *net.UDPConn, isV6 bool, ifIdx int) error {
		if ifIdx == 0 {
			if isV6 {
				unbind6Calls.Add(1)
			} else {
				unbind4Calls.Add(1)
			}
			if failGuardUnbind.Load() {
				return errors.New("simulated EPERM on strict guard unbind")
			}
		}
		return nil
	}
	ms.RefreshBypassTUNBinding()
	if snap := ms.currentUDPEgressSnapshot(); !snap.qualified4 || ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("expected strict bind to succeed on ifIdx=6, got snap=%+v bound=%d", snap, ms.boundIfIdx4.Load())
	}
	ms.tripBypassGuard(false, "simulated strict_route blackhole")
	if snap := ms.currentUDPEgressSnapshot(); snap.qualified4 {
		t.Fatal("expected qualified4=false after strict tripBypassGuard")
	}
	if ms.boundIfIdx4.Load() != 0 || unbind4Calls.Load() != 1 {
		t.Fatalf("strict tripBypassGuard must unbind dead physical NIC and fail closed: bound=%d unbind4Calls=%d", ms.boundIfIdx4.Load(), unbind4Calls.Load())
	}
	if _, err := ms.WriteTo([]byte("after-trip"), wanTarget); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("WriteTo after strict guard trip = %v, want ErrRouteUnavailable", err)
	}

	// 5b. Strict when supportsBind flips to false MUST also unbind any previously bound sockets
	//     (both IPv4 and IPv6) and keep qualified4/6=false!
	ms.bypassGuard4.Reset()
	ms.RefreshBypassTUNBinding()
	if ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("expected rebind to ifIdx=6, got %d", ms.boundIfIdx4.Load())
	}
	unbind4Before, unbind6Before := unbind4Calls.Load(), unbind6Calls.Load()
	ms.egressSupportsBind = func() bool { return false }
	ms.RefreshBypassTUNBinding()
	if unbind4Calls.Load() != unbind4Before+1 || ms.boundIfIdx4.Load() != 0 || ms.currentUDPEgressSnapshot().qualified4 {
		t.Fatalf("strict !supportsBind must unbind previously bound IPv4 socket and stay unqualified: unbinds=%d->%d bound=%d snap=%+v",
			unbind4Before, unbind4Calls.Load(), ms.boundIfIdx4.Load(), ms.currentUDPEgressSnapshot())
	}
	if ms.udp6Conn != nil && (unbind6Calls.Load() != unbind6Before+1 || ms.boundIfIdx6.Load() != 0 || ms.currentUDPEgressSnapshot().qualified6) {
		t.Fatalf("strict !supportsBind must unbind previously bound IPv6 socket and stay unqualified: unbinds=%d->%d bound=%d snap=%+v",
			unbind6Before, unbind6Calls.Load(), ms.boundIfIdx6.Load(), ms.currentUDPEgressSnapshot())
	}

	// 5c. Strict tripBypassGuard when unbind fails retains boundIfIdx4=6 and fences even loopback writes!
	ms.egressSupportsBind = func() bool { return true }
	ms.RefreshBypassTUNBinding()
	failGuardUnbind.Store(true)
	ms.tripBypassGuard(false, "simulated strict blackhole with unbind EPERM")
	if ms.boundIfIdx4.Load() != 6 || ms.currentUDPEgressSnapshot().qualified4 {
		t.Fatalf("strict guard unbind failure must retain bound=6 & qualified=false: bound=%d snap=%+v",
			ms.boundIfIdx4.Load(), ms.currentUDPEgressSnapshot())
	}
	loopbackTarget := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41820}
	if _, err := ms.WriteTo([]byte("dirty-loopback"), loopbackTarget); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("loopback WriteTo on dirty unbind-failed socket = %v, want ErrRouteUnavailable", err)
	}
	failGuardUnbind.Store(false)
	ms.bypassGuard4.Reset()

	// 6. Strict WSS relay dial when physical bind unsupported fails closed with ErrRouteUnavailable!
	ms.egressSupportsBind = func() bool { return false }
	if _, err := ms.dialRelayWSS(context.Background(), "tcp4", "198.18.0.5:443"); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict dialRelayWSS Fake-IP err = %v, want ErrRouteUnavailable", err)
	}
	// 7. Strict UDP relay DNS resolution on Fake-IP target fails closed with ErrRouteUnavailable!
	if _, err := ms.resolveDualStackUDPRelayAddrCtx(context.Background(), "198.18.0.5", 3480); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict resolveDualStackUDPRelayAddrCtx Fake-IP err = %v, want ErrRouteUnavailable", err)
	}
	// 8. ProbeNATStrict surfaces ErrRouteUnavailable via return value AND LastSTUNEgressError().
	_, _, _, stunErr := ms.ProbeNATStrict(context.Background(), "198.18.0.5:3478", "", NATProbeOptions{})
	if !errors.Is(stunErr, conn.ErrRouteUnavailable) || !errors.Is(ms.LastSTUNEgressError(), conn.ErrRouteUnavailable) {
		t.Fatalf("strict ProbeNATStrict err=%v last=%v, want ErrRouteUnavailable", stunErr, ms.LastSTUNEgressError())
	}
	// 9. expandPunchTargetsWithPolicy routes hostnames through strict policy (never raw net.ResolveUDPAddr)
	//    and rejects Fake-IP / unresolvable hostnames cleanly.
	allTargets, _ := ms.expandPunchTargetsWithPolicy(context.Background(), []proto.CandidateEndpoint{
		{Addr: "peer.invalid.example:41820", Kind: "stun4"},
		{Addr: "198.18.0.9:41820", Kind: "stun4"},
	}, proto.NATEasyCone)
	// Literal 198.18.0.9 parses as literal IP (then rejected by checkPrimaryUDPWrite at send time),
	// while hostname peer.invalid.example fails closed at DNS resolution without touching OS DNS.
	for _, dst := range allTargets {
		if _, err := ms.WriteTo([]byte("punch"), dst); !errors.Is(err, conn.ErrRouteUnavailable) {
			t.Fatalf("strict punch target %s WriteTo = %v, want ErrRouteUnavailable", dst, err)
		}
	}
}

func TestMagicSockPolicySwitchEvictsAuxResetsActiveWSSAndFencesUnbindFailure(t *testing.T) {
	ms := newTestMagicSock(t, "node-switch-barrier")
	ms.egressSupportsBind = func() bool { return true }
	ms.egressRoutingSnapFn = func() bypass.RoutingSnapshot { return bypass.RoutingSnapshot{} }

	var mode atomic.Int32 // 0=DirectOS, 1=Strict
	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		if mode.Load() == 1 {
			return bypass.PolicySnapshot{BypassTUNSupported: true, MeshBypass: true, StrictEgress: true}
		}
		return bypass.PolicySnapshot{BypassTUNSupported: true}
	}))

	// 1. Create an aux socket under DirectOS and encode its OOB address BEFORE policy switch!
	auxConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	wanDst := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 30), Port: 41820}
	gen, strictBound, err := ms.bindAuxSocketForEgress(auxConn, wanDst)
	if err != nil || strictBound {
		t.Fatalf("DirectOS bindAuxSocketForEgress = (%d, %t, %v)", gen, strictBound, err)
	}
	aux := newAuxSocket(auxConn)
	aux.owner = ms
	aux.egressGen = gen
	ms.registerAuxSocket(aux)
	preSwitchOOB := ms.toOOBUDPAddr(aux.packetAddr(wanDst))

	// 2. Establish an active WSS relay session receiving fresh traffic (<1s ago) AND a live UDP relay endpoint.
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	var wsClosed atomic.Bool
	wsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, uerr := upgrader.Upgrade(w, r, nil)
		if uerr != nil {
			return
		}
		defer c.Close()
		for {
			if _, _, rerr := c.ReadMessage(); rerr != nil {
				wsClosed.Store(true)
				return
			}
		}
	}))
	defer wsSrv.Close()
	ms.ConfigureRelay(wsSrv.URL, "tok-1", "node-switch-barrier")
	if _, err := ms.ensureRelayConnected(); err != nil {
		t.Fatalf("initial WSS relay connect failed: %v", err)
	}
	ms.lastRelayRxNs.Store(time.Now().UnixNano()) // fresh traffic < 10s!

	// Also mark a fresh UDP relay endpoint so we prove OnEgressPolicyChanged resets BOTH WSS and UDP relay!
	tokB64 := base64.RawURLEncoding.EncodeToString(make([]byte, udpRelayTokenSize))
	ms.ConfigureRelayRegions("http://127.0.0.1:8080", 3480, tokB64, nil)
	ms.lastUDPRelayPongNs.Store(time.Now().UnixNano())

	// 3. Switch DirectOS -> Strict (with strict bind succeeding on ifIdx 6).
	ms.egressStrictCheckFn = func(bypass.RoutingSnapshot, bool) (int, bool, error) { return 6, true, nil }
	var failUnbind atomic.Bool
	var unbindAttempts atomic.Int32
	ms.egressBindStrictFn = func(_ *net.UDPConn, _ bool, ifIdx int) error {
		if ifIdx == 0 {
			unbindAttempts.Add(1)
			if failUnbind.Load() {
				return errors.New("simulated unbind EPERM")
			}
		}
		return nil
	}
	mode.Store(1)
	ms.OnEgressPolicyChanged()

	// Old DirectOS aux socket MUST be closed; BOTH auxUDPAddr AND the pre-switch encoded OOB
	// address MUST fail closed with ErrRouteUnavailable (NEVER falling back to the primary socket!).
	select {
	case <-aux.closed:
	default:
		t.Fatal("DirectOS aux socket was not closed on switch to Strict")
	}
	if _, err := ms.WriteTo([]byte("leak"), aux.packetAddr(wanDst)); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("stale aux WriteTo after switch to Strict = %v, want ErrRouteUnavailable", err)
	}
	if _, _, err := ms.WriteMsgUDP([]byte("leak"), nil, preSwitchOOB); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("pre-switch encoded aux OOB WriteMsgUDP after switch to Strict = %v, want ErrRouteUnavailable", err)
	}
	// toOOBUDPAddr must NOT re-register a closed aux socket.
	_ = ms.toOOBUDPAddr(aux.packetAddr(wanDst))
	if ms.lookupAuxByID(aux.id) != nil {
		t.Fatal("toOOBUDPAddr re-registered closed aux socket")
	}

	// Old WSS relay session MUST be closed unconditionally (even with lastRx < 10s and active UDP relay!).
	if ms.IsWSSRelayConnected() {
		t.Fatal("active WSS relay session survived OnEgressPolicyChanged")
	}
	deadline := time.Now().Add(2 * time.Second)
	for !wsClosed.Load() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !wsClosed.Load() {
		t.Fatal("server never observed old WSS relay connection closing after OnEgressPolicyChanged")
	}

	// Paused UDP relay probe/data write holding pre-switch generation MUST fail closed for BOTH
	// WAN and loopback targets (loopback NEVER bypasses wantGen check!).
	if _, err := ms.writePrimaryUDPTrackedForGen([]byte("stale-relay"), wanDst, false, bypass.EgressRelayUDP, gen); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("stale-generation WAN UDP relay write = %v, want ErrRouteUnavailable", err)
	}
	loopbackDst := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3480}
	if _, err := ms.writePrimaryUDPTrackedForGen([]byte("stale-relay-lb"), loopbackDst, false, bypass.EgressRelayUDP, gen); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("stale-generation loopback UDP relay write = %v, want ErrRouteUnavailable", err)
	}

	// Valid cold-start WSS under strict mode (physical bind supported, non-Fake-IP URL) MUST NOT
	// falsely return ErrRouteUnavailable before dial has run!
	ms.DisconnectRelay()
	ms.relayMu.Lock()
	ms.relayURL = wsSrv.URL
	ms.relayToken = "tok-cold"
	ms.updateRelayConfiguredLocked()
	ms.relayMu.Unlock()
	if err := ms.writeRelayPacket("peer-target", []byte("cold-start-payload")); err != nil {
		t.Fatalf("valid cold-start strict WSS writeRelayPacket = %v, want nil", err)
	}

	// Strict Fake-IP WSS URL MUST return ErrRouteUnavailable immediately!
	ms.DisconnectRelay()
	ms.relayMu.Lock()
	ms.relayURL = "http://198.18.0.5:8080"
	ms.relayToken = "tok-strict"
	ms.updateRelayConfiguredLocked()
	ms.relayMu.Unlock()
	if err := ms.writeRelayPacket("peer-target", []byte("strict-payload")); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("strict Fake-IP WSS writeRelayPacket = %v, want ErrRouteUnavailable", err)
	}

	// 4. UDP-only relay (WSS unconfigured): ConfigureRelayRegions hitting strict Fake-IP refusal MUST
	//    clear stale fresh endpoint AND preserve ErrRouteUnavailable on writeRelayPacket (NOT "relay is not configured")!
	ms.DisconnectRelay()
	ms.udpRelayMu.Lock()
	ms.udpRelayRegions = []*udpRelayRegionEndpoint{{
		id: "default", udpAddr: &net.UDPAddr{IP: net.IPv4(203, 0, 113, 9), Port: 3480},
		hasToken: true, lastPongNs: time.Now().UnixNano(), egressGen: ms.currentUDPEgressSnapshot().gen,
	}}
	ms.udpRelayAddr = ms.udpRelayRegions[0].udpAddr
	ms.udpRelayAddrGen = ms.currentUDPEgressSnapshot().gen
	ms.udpRelayHasToken = true
	ms.lastUDPRelayPongNs.Store(time.Now().UnixNano())
	ms.udpRelayMu.Unlock()
	ms.ConfigureRelayRegions("http://198.18.0.5:8080", 3480, tokB64, nil)
	if ms.IsUDPRelayActive() {
		t.Fatal("strict DNS refusal preserved stale fresh UDP relay endpoint")
	}
	if err := ms.writeRelayPacket("peer-target", []byte("udp-only-strict")); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("UDP-only relay after strict DNS refusal = %v, want ErrRouteUnavailable", err)
	}
	// P1 #3: Submitting an empty region config under the SAME egress generation MUST clear the
	// stale udpRelayStrictErr so subsequent sends report "relay is not configured" (not ErrRouteUnavailable)!
	ms.ConfigureRelayRegions("", 0, "", nil)
	if err := ms.writeRelayPacket("peer-target", []byte("after-empty-region")); err == nil || errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("empty region config left stale ErrRouteUnavailable: err = %v", err)
	}

	// 5. Switching Strict -> DirectOS when unbind(0) fails MUST fence socket (including loopback!)
	//    and never report success or clear boundIfIdx4!
	failUnbind.Store(true)
	mode.Store(0)
	ms.OnEgressPolicyChanged()
	if snap := ms.currentUDPEgressSnapshot(); snap.qualified4 || ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("failed unbind must keep boundIfIdx4=6 and qualified4=false, got snap=%+v bound=%d", snap, ms.boundIfIdx4.Load())
	}
	if _, err := ms.WriteTo([]byte("stale-bind-leak"), wanDst); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("WriteTo after failed unbind = %v, want ErrRouteUnavailable", err)
	}
	if _, err := ms.WriteTo([]byte("stale-bind-loopback"), loopbackDst); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("loopback WriteTo after failed unbind = %v, want ErrRouteUnavailable", err)
	}

	// 6. Even when supportsBind flips to false (simulating darwinBindRejected), DirectOS MUST still
	//    attempt unbind whenever boundIfIdx4 > 0 and clear it cleanly once unbind succeeds!
	failUnbind.Store(false)
	ms.egressSupportsBind = func() bool { return false }
	beforeUnbinds := unbindAttempts.Load()
	ms.OnEgressPolicyChanged()
	if unbindAttempts.Load() <= beforeUnbinds || ms.boundIfIdx4.Load() != 0 || !ms.currentUDPEgressSnapshot().qualified4 {
		t.Fatalf("DirectOS skipped unbind when supportsBind=false: attempts=%d->%d bound=%d snap=%+v",
			beforeUnbinds, unbindAttempts.Load(), ms.boundIfIdx4.Load(), ms.currentUDPEgressSnapshot())
	}
}

func TestMagicSockLogoutAndPolicySwitchNeverResurrectsRelayCredentials(t *testing.T) {
	ms := newTestMagicSock(t, "node-logout-race")
	// Valid 24-byte (udpRelayTokenSize) token so ConfigureRelayRegions actually establishes endpoints!
	rawTok := make([]byte, udpRelayTokenSize)
	for i := range rawTok {
		rawTok[i] = byte('a' + i)
	}
	tokB64 := base64.RawURLEncoding.EncodeToString(rawTok)

	// 1. Verify initial region configuration ACTUALLY establishes a live UDP relay endpoint.
	ms.ConfigureRelayRegions("http://127.0.0.1:8080", 3480, tokB64, nil)
	ms.udpRelayMu.RLock()
	initialCount := len(ms.udpRelayRegions)
	initialHasTok := initialCount > 0 && ms.udpRelayRegions[0].hasToken
	ms.udpRelayMu.RUnlock()
	if initialCount != 1 || !initialHasTok {
		t.Fatalf("initial ConfigureRelayRegions did not establish live UDP relay endpoint: count=%d hasTok=%t", initialCount, initialHasTok)
	}

	// 2. Deterministic barrier: hold policy-switch re-resolution inside resolveUDPRelayAddr until
	//    AFTER DisconnectRelay() completes, proving regionCfgSeq + lastRegionCfg==nil prevent
	//    any credential resurrection without relying on sleeps!
	entered := make(chan struct{})
	release := make(chan struct{})
	workerDone := make(chan struct{})
	var enteredOnce sync.Once
	var capturedSeq uint64
	ms.egressResolveUDPFn = func(_ context.Context, _ string, _ string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
		enteredOnce.Do(func() {
			ms.regionCfgMu.Lock()
			capturedSeq = ms.regionCfgSeq
			ms.regionCfgMu.Unlock()
			close(entered)
			<-release
		})
		return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3480}, nil
	}

	// Trigger policy-switch re-resolution (which spawns runRelayRegionConfigWorker on capturedSeq).
	ms.OnEgressPolicyChanged()
	<-entered

	// Concurrent logout while policy-switch re-resolution is paused mid-flight!
	ms.DisconnectRelay()
	close(release)

	// Synchronize on worker exit deterministically.
	go func() {
		defer close(workerDone)
		for {
			ms.regionCfgMu.Lock()
			running := ms.regionCfgRunning
			ms.regionCfgMu.Unlock()
			if !running {
				return
			}
			time.Sleep(2 * time.Millisecond)
		}
	}()
	select {
	case <-workerDone:
	case <-time.After(2 * time.Second):
		t.Fatal("region config worker did not terminate after DisconnectRelay")
	}

	// 3. Even if a stale re-resolution finishes with a non-cancelled context and attempts to apply
	//    capturedSeq after DisconnectRelay, regionCfgSeq + lastRegionCfg==nil MUST reject it!
	ms.configureRelayRegionsWithContext(context.Background(), capturedSeq, "http://127.0.0.1:8080", 3480, tokB64, nil)

	ms.regionCfgMu.Lock()
	lastCfg := ms.lastRegionCfg
	pending := ms.regionCfgPending
	ms.regionCfgMu.Unlock()
	ms.udpRelayMu.RLock()
	hasRegions := len(ms.udpRelayRegions) > 0 || ms.udpRelayAddr != nil
	ms.udpRelayMu.RUnlock()
	if lastCfg != nil || pending != nil || hasRegions {
		t.Fatalf("DisconnectRelay resurrected relay config: lastCfg=%v pending=%v hasRegions=%t",
			lastCfg != nil, pending != nil, hasRegions)
	}

	// 4. Independent regionCfgSeq fence proof (with lastRegionCfg != nil):
	//    After logout, install a NEW relay region with distinct port (3490) and distinct 24-byte
	//    token B, then replay the stale capturedSeq with a non-cancelled context -> active
	//    endpoint and token MUST remain strictly the NEW config!
	rawTokB := make([]byte, udpRelayTokenSize)
	for i := range rawTokB {
		rawTokB[i] = byte('A' + i)
	}
	tokBB64 := base64.RawURLEncoding.EncodeToString(rawTokB)
	ms.egressResolveUDPFn = func(_ context.Context, _ string, hostPort string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
		if hostPort == "127.0.0.1:3490" {
			return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3490}, nil
		}
		return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 3480}, nil
	}
	ms.ConfigureRelayRegions("http://127.0.0.1:9090", 3490, tokBB64, nil)
	ms.configureRelayRegionsWithContext(context.Background(), capturedSeq, "http://127.0.0.1:8080", 3480, tokB64, nil)

	ms.regionCfgMu.Lock()
	activeLast := ms.lastRegionCfg
	ms.regionCfgMu.Unlock()
	ms.udpRelayMu.RLock()
	activeRegions := append([]*udpRelayRegionEndpoint(nil), ms.udpRelayRegions...)
	ms.udpRelayMu.RUnlock()
	if activeLast == nil || activeLast.defaultPort != 3490 || len(activeRegions) != 1 || activeRegions[0].udpAddr == nil || activeRegions[0].udpAddr.Port != 3490 {
		t.Fatalf("stale capturedSeq overwrote newer relay config: last=%+v regions=%d", activeLast, len(activeRegions))
	}
	if string(activeRegions[0].token[:]) != string(rawTokB) {
		t.Fatalf("stale capturedSeq overwrote newer relay token: got=%x want=%x", activeRegions[0].token[:], rawTokB)
	}
}

func TestMagicSockStrictSameGenRefreshFencesIPv4BeforeUnbind(t *testing.T) {
	ms := newTestMagicSock(t, "node-pre-unbind-fence")
	if ms.udp6Conn == nil {
		t.Fatal("expected IPv6 UDP socket available for deterministic IPv4/IPv6 refresh barrier")
	}
	var unbindObservedFenced atomic.Bool
	var unbind4Seen atomic.Int32
	ms.egressSupportsBind = func() bool { return true }
	ms.egressRoutingSnapFn = func() bypass.RoutingSnapshot { return bypass.RoutingSnapshot{} }
	ms.egressBindStrictFn = func(_ *net.UDPConn, isV6 bool, ifIdx int) error {
		if !isV6 && ifIdx == 0 {
			unbind4Seen.Add(1)
			// Verify pre-unbind fence ALREADY published qualified4=false BEFORE setsockopt(0) returns!
			if !ms.currentUDPEgressSnapshot().qualified4 {
				unbindObservedFenced.Store(true)
			}
		}
		return nil
	}

	var v4Fail atomic.Bool
	v6Entered := make(chan struct{})
	v6Release := make(chan struct{})
	var pauseV6 atomic.Bool
	var v6Once sync.Once
	ms.egressStrictCheckFn = func(_ bypass.RoutingSnapshot, isV6 bool) (int, bool, error) {
		if !isV6 {
			if v4Fail.Load() {
				return 0, false, bypass.RouteUnavailable(bypass.EgressMeshPeer, "v4 physical uplink lost", nil)
			}
			return 6, true, nil
		}
		if pauseV6.Load() {
			v6Once.Do(func() {
				close(v6Entered)
				<-v6Release
			})
		}
		return 6, true, nil
	}

	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{BypassTUNSupported: true, MeshBypass: true, StrictEgress: true}
	}))
	if snap := ms.currentUDPEgressSnapshot(); !snap.qualified4 || ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("expected initial strict IPv4 bind ifIdx=6, got snap=%+v bound=%d", snap, ms.boundIfIdx4.Load())
	}

	// Trigger same-generation RefreshBypassTUNBinding() where IPv4 loses physical route (unbinds!)
	// and IPv6 blocks on deterministic barrier BEFORE the final snapshot is stored.
	v4Fail.Store(true)
	pauseV6.Store(true)
	refreshDone := make(chan struct{})
	go func() {
		defer close(refreshDone)
		ms.RefreshBypassTUNBinding()
	}()
	<-v6Entered

	// IPv4 has already unbound while RefreshBypassTUNBinding is still inside IPv6 check:
	// pre-unbind fence MUST already have published qualified4=false so WriteTo fails closed!
	wanDst := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 88), Port: 41820}
	if snap := ms.currentUDPEgressSnapshot(); snap.qualified4 {
		close(v6Release)
		<-refreshDone
		t.Fatalf("pre-unbind fence missing during same-gen refresh: snap=%+v bound4=%d", snap, ms.boundIfIdx4.Load())
	}
	if _, err := ms.WriteTo([]byte("mid-refresh-leak"), wanDst); !errors.Is(err, conn.ErrRouteUnavailable) {
		close(v6Release)
		<-refreshDone
		t.Fatalf("WriteTo during mid-refresh IPv4 unbind = %v, want ErrRouteUnavailable", err)
	}
	close(v6Release)
	<-refreshDone
	if unbind4Seen.Load() != 1 || !unbindObservedFenced.Load() {
		t.Fatalf("expected IPv4 unbind to observe qualified4=false BEFORE setsockopt(0) returned: unbind4Seen=%d observedFenced=%t",
			unbind4Seen.Load(), unbindObservedFenced.Load())
	}
}

func TestMagicSockSTUNRetryRevalidatesAuthAndGeneration(t *testing.T) {
	startDropServer := func() (*net.UDPConn, *atomic.Int32, <-chan struct{}) {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = c.Close() })
		var count atomic.Int32
		firstCh := make(chan struct{})
		var once sync.Once
		go func() {
			buf := make([]byte, 512)
			for {
				if _, _, rerr := c.ReadFromUDP(buf); rerr != nil {
					return
				}
				count.Add(1)
				once.Do(func() { close(firstCh) })
				// Intentionally drop without replying so querySTUNOnceWithScope enters 450ms retry wait.
			}
		}()
		return c, &count, firstCh
	}

	t.Run("revoking_public_stun_during_450ms_wait_blocks_attempt_2", func(t *testing.T) {
		dropSrv, dropCount, firstCh := startDropServer()
		ms := newTestMagicSock(t, "node-stun-revoke")
		// Pin IPv6 discovery off so hosts with public IPv6 never add a parallel udp6 probe into the IPv4 mock server.
		ms.egressHasPublicIPv6 = func() bool { return false }
		var allowPub atomic.Bool
		allowPub.Store(true)
		ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return bypass.PolicySnapshot{
				AllowPublicSTUN:         allowPub.Load(),
				CoordinatorSTUNDisabled: true,
			}
		}))
		ms.egressResolveUDPFn = func(_ context.Context, _, _ string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
			return dropSrv.LocalAddr().(*net.UDPAddr), nil
		}

		errCh := make(chan error, 1)
		go func() {
			_, _, _, serr := ms.ProbeNATStrict(context.Background(), "", "", NATProbeOptions{
				EnablePublicSTUN:  true,
				PublicSTUNServers: []string{"pub-drop.example:3478"},
			})
			errCh <- serr
		}()

		select {
		case <-firstCh:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for public STUN attempt 1")
		}
		// Revoke AllowPublicSTUN while probe is in 450ms retry wait (without changing egress gen!).
		allowPub.Store(false)

		select {
		case serr := <-errCh:
			if !errors.Is(serr, conn.ErrRouteUnavailable) {
				t.Fatalf("revoked public STUN err = %v, want ErrRouteUnavailable", serr)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("ProbeNATStrict did not complete after public STUN revocation")
		}
		time.Sleep(50 * time.Millisecond)
		if got := dropCount.Load(); got != 1 {
			t.Fatalf("revoked public STUN fired attempt 2: received %d packets, want exact 1", got)
		}
	})

	t.Run("directos_to_strict_flip_blocks_loopback_resolved_attempt_2", func(t *testing.T) {
		dropSrv, dropCount, firstCh := startDropServer()
		ms := newTestMagicSock(t, "node-stun-flip-strict")
		ms.egressSupportsBind = func() bool { return true }
		ms.egressRoutingSnapFn = func() bypass.RoutingSnapshot { return bypass.RoutingSnapshot{} }
		ms.egressStrictCheckFn = func(bypass.RoutingSnapshot, bool) (int, bool, error) { return 6, true, nil }
		ms.egressBindStrictFn = func(*net.UDPConn, bool, int) error { return nil }

		var strictMode atomic.Bool
		ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return bypass.PolicySnapshot{
				BypassTUNSupported: true,
				MeshBypass:         strictMode.Load(),
				StrictEgress:       strictMode.Load(),
			}
		}))
		// DirectOS hostname resolves to loopback dropSrv; policy then flips to Strict before attempt 2.
		ms.egressResolveUDPFn = func(_ context.Context, _, _ string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
			return dropSrv.LocalAddr().(*net.UDPAddr), nil
		}

		errCh := make(chan error, 1)
		go func() {
			_, err := ms.querySTUNOnceWithScope(context.Background(), "udp4", "loopback-stun.example:3478", false, false)
			errCh <- err
		}()

		select {
		case <-firstCh:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for DirectOS STUN attempt 1")
		}
		strictMode.Store(true)
		ms.OnEgressPolicyChanged()

		select {
		case err := <-errCh:
			if !errors.Is(err, conn.ErrRouteUnavailable) {
				t.Fatalf("STUN attempt 2 after DirectOS->Strict flip err = %v, want ErrRouteUnavailable", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("querySTUNOnceWithScope did not complete after DirectOS->Strict flip")
		}
		time.Sleep(50 * time.Millisecond)
		if got := dropCount.Load(); got != 1 {
			t.Fatalf("STUN attempt 2 leaked to loopback after DirectOS->Strict flip: received %d packets, want exact 1", got)
		}
	})

	t.Run("same_policy_generation_bump_blocks_attempt_2_via_wantGen", func(t *testing.T) {
		dropSrv, dropCount, firstCh := startDropServer()
		ms := newTestMagicSock(t, "node-stun-same-policy-gen-bump")
		ms.egressHasPublicIPv6 = func() bool { return false }
		// Policy authorization, mode (DirectOS), and DNS flags remain 100% identical across the wait;
		// ONLY OnEgressPolicyChanged() advances egressGen, independently proving wantGen enforcement!
		ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return bypass.PolicySnapshot{BypassTUNSupported: true}
		}))
		ms.egressResolveUDPFn = func(_ context.Context, _, _ string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
			return dropSrv.LocalAddr().(*net.UDPAddr), nil
		}

		errCh := make(chan error, 1)
		go func() {
			_, err := ms.querySTUNOnceWithScope(context.Background(), "udp4", "same-policy-stun.example:3478", false, false)
			errCh <- err
		}()

		select {
		case <-firstCh:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for same-policy STUN attempt 1")
		}
		ms.OnEgressPolicyChanged()

		select {
		case err := <-errCh:
			if !errors.Is(err, conn.ErrRouteUnavailable) {
				t.Fatalf("STUN attempt 2 after same-policy generation bump err = %v, want ErrRouteUnavailable", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("querySTUNOnceWithScope did not complete after same-policy generation bump")
		}
		time.Sleep(50 * time.Millisecond)
		if got := dropCount.Load(); got != 1 {
			t.Fatalf("STUN attempt 2 bypassed wantGen after same-policy generation bump: received %d packets, want exact 1", got)
		}
	})
}

func TestMagicSockLazyWSSRecoversAfterStrictRefusal(t *testing.T) {
	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	frameReceived := make(chan []byte, 4)
	wsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer c.Close()
		for {
			_, msg, rerr := c.ReadMessage()
			if rerr != nil {
				return
			}
			select {
			case frameReceived <- msg:
			default:
			}
		}
	}))
	defer wsSrv.Close()

	ms := newTestMagicSock(t, "node-lazy-wss-recover")
	ms.lazyRelayDial.Store(true)
	ms.egressSupportsBind = func() bool { return true }
	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{BypassTUNSupported: true, MeshBypass: true, StrictEgress: true}
	}))

	// Attempt 1 fails strictly (e.g. transient physical NIC unavailable); attempt 2 succeeds.
	var dialAttempts atomic.Int32
	var failDial atomic.Bool
	failDial.Store(true)
	ms.relayMu.Lock()
	ms.relayDialer = &websocket.Dialer{
		HandshakeTimeout: 5 * time.Second,
		NetDialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			dialAttempts.Add(1)
			if failDial.Load() {
				return nil, bypass.RouteUnavailable(bypass.EgressRelayWSS, "transient strict physical NIC down", nil)
			}
			var d net.Dialer
			return d.DialContext(ctx, network, addr)
		},
	}
	ms.relayMu.Unlock()

	ms.ConfigureRelay(wsSrv.URL, "tok-recover", "node-lazy-wss-recover")

	// 1. Cold-start lazy send triggers async dial #1 which fails strictly and caches lastRelayEgressErr.
	if err := ms.writeRelayPacket("peer-target", []byte("first")); err != nil {
		t.Fatalf("cold-start writeRelayPacket = %v, want nil", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ms.relayMu.Lock()
		gotErr := ms.lastRelayEgressErr
		ms.relayMu.Unlock()
		if errors.Is(gotErr, conn.ErrRouteUnavailable) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := ms.writeRelayPacket("peer-target", []byte("during-cooldown")); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("writeRelayPacket during cooldown = %v, want ErrRouteUnavailable", err)
	}

	// 2. Physical NIC recovers & cooldown expires (NO egress generation change!):
	//    lazy writeRelayPacket MUST trigger backoff-gated re-dial #2 and recover!
	failDial.Store(false)
	ms.relayMu.Lock()
	ms.relayNextDialAfter = time.Now().Add(-time.Second)
	ms.relayMu.Unlock()
	if err := ms.writeRelayPacket("peer-target", []byte("trigger-retry")); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("writeRelayPacket triggering async retry = %v, want ErrRouteUnavailable while reconnecting", err)
	}
	deadline = time.Now().Add(2 * time.Second)
	for !ms.IsWSSRelayConnected() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !ms.IsWSSRelayConnected() || dialAttempts.Load() < 2 {
		t.Fatalf("lazy WSS failed to self-heal after cooldown: connected=%t attempts=%d", ms.IsWSSRelayConnected(), dialAttempts.Load())
	}
	if err := ms.writeRelayPacket("peer-target", []byte("recovered-payload")); err != nil {
		t.Fatalf("writeRelayPacket after self-heal = %v, want nil", err)
	}
	select {
	case <-frameReceived:
	case <-time.After(2 * time.Second):
		t.Fatal("WSS server never received recovered frame after lazy self-heal")
	}

	// 3. DisconnectRelay + ConfigureRelay(validURL) MUST also clear cached lastRelayEgressErr
	//    immediately without waiting for an egress-generation bump, reconnect, and deliver payload!
	failDial.Store(true)
	ms.DisconnectRelay()
	ms.ConfigureRelay(wsSrv.URL, "tok-recover-2", "node-lazy-wss-recover")
	if err := ms.writeRelayPacket("peer-target", []byte("fail-again")); err != nil {
		t.Fatalf("cold-start after reconfigure = %v, want nil", err)
	}
	var cachedReconfigErr error
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ms.relayMu.Lock()
		cachedReconfigErr = ms.lastRelayEgressErr
		ms.relayMu.Unlock()
		if errors.Is(cachedReconfigErr, conn.ErrRouteUnavailable) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !errors.Is(cachedReconfigErr, conn.ErrRouteUnavailable) {
		t.Fatalf("step 3 failed to cache strict refusal before reconfigure: lastErr=%v", cachedReconfigErr)
	}
	failDial.Store(false)
	ms.DisconnectRelay()
	ms.ConfigureRelay(wsSrv.URL, "tok-recover-3", "node-lazy-wss-recover")
	if err := ms.writeRelayPacket("peer-target", []byte("after-reconfig")); err != nil {
		t.Fatalf("writeRelayPacket after DisconnectRelay+ConfigureRelay = %v, want nil (stale error not cleared)", err)
	}
	deadline = time.Now().Add(2 * time.Second)
	for !ms.IsWSSRelayConnected() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !ms.IsWSSRelayConnected() {
		t.Fatal("WSS relay did not reconnect after DisconnectRelay + ConfigureRelay")
	}
	select {
	case frame := <-frameReceived:
		if len(frame) < relayHeaderSize || string(frame[relayHeaderSize:]) != "after-reconfig" {
			t.Fatalf("unexpected reconfigured WSS payload: %q", string(frame))
		}
	case <-time.After(2 * time.Second):
		t.Fatal("WSS server never received 'after-reconfig' frame after DisconnectRelay + ConfigureRelay")
	}
}

func TestMagicSockBestEffortAndGuardUnbindFailureFencesWrites(t *testing.T) {
	ms := newTestMagicSock(t, "node-be-unbind")
	ms.egressSupportsBind = func() bool { return true }
	ms.egressRoutingSnapFn = func() bypass.RoutingSnapshot { return bypass.RoutingSnapshot{} }
	ms.egressStrictCheckFn = func(bypass.RoutingSnapshot, bool) (int, bool, error) { return 6, true, nil }

	var failUnbind atomic.Bool
	ms.egressBindStrictFn = func(_ *net.UDPConn, _ bool, ifIdx int) error {
		if ifIdx == 0 && failUnbind.Load() {
			return errors.New("simulated EPERM on unbind")
		}
		return nil
	}

	var strictFlag atomic.Bool
	strictFlag.Store(true)
	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{
			BypassTUNSupported: true,
			MeshBypass:         true,
			StrictEgress:       strictFlag.Load(),
		}
	}))
	if ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("expected initial strict bind ifIdx=6, got %d", ms.boundIfIdx4.Load())
	}

	wanDst := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 44), Port: 41820}

	// Switch Strict -> BestEffort (routing snapshot has no proxy TUN -> wants unbind 0) while unbind fails!
	failUnbind.Store(true)
	strictFlag.Store(false)
	ms.OnEgressPolicyChanged()
	if snap := ms.currentUDPEgressSnapshot(); snap.qualified4 || ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("BestEffort unbind failure must fence socket: snap=%+v bound=%d", snap, ms.boundIfIdx4.Load())
	}
	if _, err := ms.WriteTo([]byte("leak"), wanDst); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("BestEffort WriteTo after failed unbind = %v, want ErrRouteUnavailable", err)
	}

	// BestEffort guard trip when unbind fails MUST also fence socket instead of leaving stale bind open!
	ms.tripBypassGuard(false, "simulated guard trip")
	if snap := ms.currentUDPEgressSnapshot(); snap.qualified4 || ms.boundIfIdx4.Load() != 6 {
		t.Fatalf("BestEffort guard unbind failure must keep socket fenced: snap=%+v bound=%d", snap, ms.boundIfIdx4.Load())
	}
	if _, err := ms.WriteTo([]byte("leak-after-guard"), wanDst); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("WriteTo after failed guard unbind = %v, want ErrRouteUnavailable", err)
	}

	// P0 #2: After a prior unbind failure (boundIfIdx4=6, qualified4=false), a subsequent BestEffort
	// reconcile whose rebind to another physical interface (ifIdx=7) ALSO fails MUST keep qualified4=false!
	ms.bypassGuard4.Reset()
	ms.egressBindStrictFn = func(_ *net.UDPConn, _ bool, ifIdx int) error {
		return errors.New("simulated EPERM on both unbind and rebind")
	}
	boundAfterFail, qualAfterFail, _ := ms.reconcileBestEffortFamilyLocked(ms.udpConn, false, &ms.boundIfIdx4, false, 7)
	if qualAfterFail || boundAfterFail != 6 {
		t.Fatalf("BestEffort failed rebind to ifIdx=7 after failed unbind must stay fenced: bound=%d qual=%t", boundAfterFail, qualAfterFail)
	}
	prevDirty := &udpEgressSnapshot{gen: 99, mode: bypass.EgressBypassBestEffort, qualified4: qualAfterFail, boundIf4: boundAfterFail}
	ms.udpEgressState.Store(prevDirty)
	if err := ms.checkPrimaryUDPWrite(wanDst, false, bypass.EgressMeshPeer); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("dirty BestEffort socket must remain fenced: err=%v", err)
	}
	if err := ms.checkPrimaryUDPWrite(&net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 41820}, false, bypass.EgressMeshPeer); !errors.Is(err, conn.ErrRouteUnavailable) {
		t.Fatalf("dirty BestEffort socket must fence loopback too: err=%v", err)
	}
	// Once rebind to ifIdx=7 actually succeeds, the fence clears cleanly!
	ms.egressBindStrictFn = func(_ *net.UDPConn, _ bool, ifIdx int) error { return nil }
	boundAfterOK, qualAfterOK, _ := ms.reconcileBestEffortFamilyLocked(ms.udpConn, false, &ms.boundIfIdx4, false, 7)
	if !qualAfterOK || boundAfterOK != 7 {
		t.Fatalf("BestEffort successful rebind to ifIdx=7 must clear fence: bound=%d qual=%t", boundAfterOK, qualAfterOK)
	}
}

func TestDaemonRefreshNATProbeSurfacesStrictSTUNError(t *testing.T) {
	svc, err := connsvc.New(connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)

	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), ConnService: svc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })

	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{
		MeshBypassTUN: true,
		StrictEgress:  true,
	}, http.StatusOK, nil)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _, _ = d.refreshNATProbe(ctx, "https://198.18.0.5:8443")
	if !errors.Is(d.LastSTUNEgressError(), conn.ErrRouteUnavailable) {
		t.Fatalf("Daemon.refreshNATProbe LastSTUNEgressError = %v, want ErrRouteUnavailable", d.LastSTUNEgressError())
	}
}

func TestRelayOnlyReturnsTypedPrivacyModeConflict(t *testing.T) {
	ms, err := newMagicSock(0, "node-relay-only", nil, nil, nil, nil, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	defer ms.Close()

	wanDst := &net.UDPAddr{IP: net.IPv4(203, 0, 113, 25), Port: 41820}
	if _, err := ms.WriteTo([]byte("direct"), wanDst); !errors.Is(err, conn.ErrPrivacyModeConflict) {
		t.Fatalf("relayOnly WriteTo err = %v, want ErrPrivacyModeConflict", err)
	} else if apiErr := conn.ToAPIError(err, ""); apiErr.Code != conn.ErrCodePrivacyModeConflict || apiErr.Retryable {
		t.Fatalf("relayOnly WriteTo APIError = %+v", apiErr)
	}
	if _, _, err := ms.WriteMsgUDP([]byte("direct"), nil, wanDst); !errors.Is(err, conn.ErrPrivacyModeConflict) {
		t.Fatalf("relayOnly WriteMsgUDP err = %v, want ErrPrivacyModeConflict", err)
	}
}

func TestMagicSockSTUNIPv6DecouplesCoordinatorFromPublicAuthorization(t *testing.T) {
	// Verify all 4 (AllowCoordinatorSTUN, AllowPublicSTUN) combinations independently across BOTH
	// IPv4 and IPv6 in a single ProbeNATStrict call per case, with ZERO test-only production flags
	// and EXACT per-server UDP packet counts (== 1 when authorized, == 0 when unauthorized).
	ms := newTestMagicSock(t, "node-stun-v6-matrix")
	ms.egressHasPublicIPv6 = func() bool { return true }

	startSTUN := func(network, addr string, mapped netip.AddrPort) (*net.UDPConn, *atomic.Int32) {
		ua, err := net.ResolveUDPAddr(network, addr)
		if err != nil {
			t.Fatalf("ResolveUDPAddr(%s, %s): %v", network, addr, err)
		}
		c, err := net.ListenUDP(network, ua)
		if err != nil {
			t.Fatalf("ListenUDP(%s, %s): %v", network, addr, err)
		}
		t.Cleanup(func() { _ = c.Close() })
		var count atomic.Int32
		go func() {
			buf := make([]byte, 512)
			for {
				n, raddr, err := c.ReadFromUDP(buf)
				if err != nil {
					return
				}
				count.Add(1)
				if n >= 20 {
					var txID [12]byte
					copy(txID[:], buf[8:20])
					_, _ = c.WriteToUDP(buildMockSTUNResponse(txID, mapped), raddr)
				}
			}
		}()
		return c, &count
	}

	coordV4, coordV4Count := startSTUN("udp4", "127.0.0.1:0", netip.MustParseAddrPort("203.0.113.50:41820"))
	pubV4, pubV4Count := startSTUN("udp4", "127.0.0.1:0", netip.MustParseAddrPort("198.51.100.77:55555"))
	coordV6, coordV6Count := startSTUN("udp6", "[::1]:0", netip.MustParseAddrPort("[2001:db8::50]:41820"))
	pubV6, pubV6Count := startSTUN("udp6", "[::1]:0", netip.MustParseAddrPort("[2001:db8::77]:55555"))
	if ms.udp6Conn == nil {
		t.Fatal("expected MagicSock udp6Conn available for IPv6 STUN matrix test (do not silently skip)")
	}

	// Non-loopback STUN hostnames flow through production !isLoopbackSTUNAddr(stunAddr1) untouched;
	// egressResolveUDPFn routes them to the 4 real local IPv4/IPv6 mock STUN UDP sockets.
	const coordHost = "coord-stun.example:3478"
	const pubHost = "pub-stun.example:3478"
	ms.egressResolveUDPFn = func(_ context.Context, network, hostPort string, _ bypass.EgressPurpose, _ bypass.DialEgressDecision) (*net.UDPAddr, error) {
		switch {
		case hostPort == coordHost && network == "udp4":
			return coordV4.LocalAddr().(*net.UDPAddr), nil
		case hostPort == coordHost && network == "udp6":
			return coordV6.LocalAddr().(*net.UDPAddr), nil
		case hostPort == pubHost && network == "udp4":
			return pubV4.LocalAddr().(*net.UDPAddr), nil
		case hostPort == pubHost && network == "udp6":
			return pubV6.LocalAddr().(*net.UDPAddr), nil
		default:
			return nil, errors.New("unexpected STUN target: " + network + "/" + hostPort)
		}
	}

	var allowCoord, allowPub atomic.Bool
	ms.SetEgressPolicy(bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return bypass.PolicySnapshot{
			AllowPublicSTUN:         allowPub.Load(),
			CoordinatorSTUNDisabled: !allowCoord.Load(),
		}
	}))

	cases := []struct {
		name      string
		coord     bool
		pub       bool
		wantCoord int32
		wantPub   int32
	}{
		{"coord_only_TF", true, false, 1, 0},
		{"pub_only_FT", false, true, 0, 1},
		{"both_enabled_TT", true, true, 1, 1},
		{"both_disabled_FF", false, false, 0, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			allowCoord.Store(tc.coord)
			allowPub.Store(tc.pub)
			coordV4Count.Store(0)
			coordV6Count.Store(0)
			pubV4Count.Store(0)
			pubV6Count.Store(0)

			ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
			_, _, _, _ = ms.ProbeNATStrict(ctx, coordHost, "", NATProbeOptions{
				EnablePublicSTUN:  true,
				PublicSTUNServers: []string{pubHost},
			})
			cancel()

			if got := coordV4Count.Load(); got != tc.wantCoord {
				t.Fatalf("%s IPv4 coord STUN packets = %d, want exact %d", tc.name, got, tc.wantCoord)
			}
			if got := coordV6Count.Load(); got != tc.wantCoord {
				t.Fatalf("%s IPv6 coord STUN packets = %d, want exact %d", tc.name, got, tc.wantCoord)
			}
			if got := pubV4Count.Load(); got != tc.wantPub {
				t.Fatalf("%s IPv4 public STUN packets = %d, want exact %d", tc.name, got, tc.wantPub)
			}
			if got := pubV6Count.Load(); got != tc.wantPub {
				t.Fatalf("%s IPv6 public STUN packets = %d, want exact %d", tc.name, got, tc.wantPub)
			}
		})
	}
}

func buildMockSTUNResponse(txID [12]byte, mapped netip.AddrPort) []byte {
	const magicCookie = 0x2112A442
	u := mapped.Addr().Unmap()
	var cookieBytes [4]byte
	binary.BigEndian.PutUint32(cookieBytes[:], magicCookie)
	var attr []byte
	if u.Is6() {
		ip16 := u.As16()
		attr = make([]byte, 24)
		binary.BigEndian.PutUint16(attr[0:2], 0x0020) // XOR-MAPPED-ADDRESS
		binary.BigEndian.PutUint16(attr[2:4], 20)
		attr[5] = 0x02 // IPv6
		binary.BigEndian.PutUint16(attr[6:8], mapped.Port()^uint16(magicCookie>>16))
		var mask [16]byte
		copy(mask[0:4], cookieBytes[:])
		copy(mask[4:16], txID[:])
		for i := 0; i < 16; i++ {
			attr[8+i] = ip16[i] ^ mask[i]
		}
	} else {
		ip4 := u.As4()
		attr = make([]byte, 12)
		binary.BigEndian.PutUint16(attr[0:2], 0x0020) // XOR-MAPPED-ADDRESS
		binary.BigEndian.PutUint16(attr[2:4], 8)
		attr[5] = 0x01 // IPv4
		binary.BigEndian.PutUint16(attr[6:8], mapped.Port()^uint16(magicCookie>>16))
		for i := 0; i < 4; i++ {
			attr[8+i] = ip4[i] ^ cookieBytes[i]
		}
	}
	resp := make([]byte, 20+len(attr))
	binary.BigEndian.PutUint16(resp[0:2], 0x0101) // Binding Success Response
	binary.BigEndian.PutUint16(resp[2:4], uint16(len(attr)))
	binary.BigEndian.PutUint32(resp[4:8], magicCookie)
	copy(resp[8:20], txID[:])
	copy(resp[20:], attr)
	return resp
}
