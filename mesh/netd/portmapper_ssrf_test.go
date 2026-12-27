package netd

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

func TestPortMapperUPnPSSRFRedirectOriginBindingAndDisallowedDelete(t *testing.T) {
	for _, disallowed := range []string{
		"http://127.0.0.1:49152/rootDesc.xml",
		"http://127.0.0.2:1900/ctl",
		"http://8.8.8.8:1900/rootDesc.xml",
		"http://100.64.0.1:49152/rootDesc.xml",
		"http://router.local:49152/rootDesc.xml",
		"http://user:pass@192.168.1.1:49152/rootDesc.xml",
	} {
		if _, ok := isSafeLocalUPnPURL(disallowed); ok {
			t.Fatalf("production SSRF guard must reject %q", disallowed)
		}
	}
	if _, ok := isSafeLocalUPnPURL("http://192.168.1.1:49152/rootDesc.xml"); !ok {
		t.Fatal("RFC1918 router URL must be allowed")
	}

	// Production HTTP client must disable env proxies, disable keep-alives (for per-call localIP bind), and forbid redirects.
	prodClient := newPortMapperHTTPClient(nil)
	tr, ok := prodClient.Transport.(*http.Transport)
	if !ok || tr.Proxy != nil || !tr.DisableKeepAlives {
		t.Fatalf("expected dedicated http.Transport with Proxy==nil and DisableKeepAlives==true, got %#v", prodClient.Transport)
	}
	if prodClient.CheckRedirect == nil || prodClient.CheckRedirect(&http.Request{}, nil) == nil {
		t.Fatal("expected production UPnP HTTP client to forbid redirects")
	}

	t.Run("redirect_target_never_contacted", func(t *testing.T) {
		var evilHits atomic.Int32
		evilSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			evilHits.Add(1)
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(evilSrv.Close)

		redirectSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "http://192.168.1.2:49152/secret", http.StatusFound)
		}))
		t.Cleanup(redirectSrv.Close)

		pm := NewPortMapper(51870, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachVirtualUPnPRouter(pm,
			map[string]string{
				"192.168.1.1:49152": redirectSrv.Listener.Addr().String(),
				"192.168.1.2:49152": evilSrv.Listener.Addr().String(),
			},
			[]ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}},
		)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil || !strings.Contains(err.Error(), "redirects are forbidden") {
			t.Fatalf("expected redirect rejection error, got %v", err)
		}
		if evilHits.Load() != 0 {
			t.Fatalf("redirect target was contacted %d time(s)", evilHits.Load())
		}
	})

	t.Run("ssdp_origin_mismatch_and_disallowed_delete_blocked", func(t *testing.T) {
		var hits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hits.Add(1)
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(srv.Close)

		pm := NewPortMapper(51871, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachVirtualUPnPRouter(pm,
			map[string]string{"192.168.1.1:49152": srv.Listener.Addr().String()},
			[]ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.99")}},
		)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil || !strings.Contains(err.Error(), "does not match source") {
			t.Fatalf("expected SSDP origin mismatch error, got %v", err)
		}
		if hits.Load() != 0 {
			t.Fatalf("mismatched origin server contacted %d time(s)", hits.Load())
		}

		for _, bad := range []*PortMapping{
			{Protocol: "upnp", ExternalAddr: netip.MustParseAddrPort("198.51.100.1:51871"), upnpControl: "http://127.0.0.1:49152/ctl", upnpDescURL: "http://127.0.0.1:49152/rootDesc.xml", upnpDeviceUDN: "uuid:a", upnpService: upnpServiceTypes[1], upnpSourceIP: netip.MustParseAddr("127.0.0.1"), localIP: netip.MustParseAddr("192.168.1.50")},
			{Protocol: "upnp", ExternalAddr: netip.MustParseAddrPort("198.51.100.1:51871"), upnpControl: "http://8.8.8.8:49152/ctl", upnpDescURL: "http://8.8.8.8:49152/rootDesc.xml", upnpDeviceUDN: "uuid:a", upnpService: upnpServiceTypes[1], upnpSourceIP: netip.MustParseAddr("8.8.8.8"), localIP: netip.MustParseAddr("192.168.1.50")},
			{Protocol: "upnp", ExternalAddr: netip.MustParseAddrPort("198.51.100.1:51871"), upnpControl: "http://192.168.1.1:49152/ctl", upnpDescURL: "http://192.168.1.1:49152/rootDesc.xml", upnpDeviceUDN: "uuid:a", upnpService: upnpServiceTypes[1], upnpSourceIP: netip.MustParseAddr("192.168.1.2"), localIP: netip.MustParseAddr("192.168.1.50")},
		} {
			if err, unc := pm.upnpCleanupCandidate(t.Context(), &cleanupCandidate{mapping: *bad, confirmedCreate: true}); err == nil || !unc {
				t.Fatalf("expected disallowed UPnP delete %+v to fail with uncertain=true", bad)
			}
		}
		if hits.Load() != 0 {
			t.Fatalf("disallowed delete targets dialed server %d time(s)", hits.Load())
		}
	})
}

func TestPortMapperNetworkChangeLocalIPRouterIdentityAndURLAliases(t *testing.T) {
	t.Run("upnp_network_switch_same_lan_ip_different_router_udn_never_deletes_router_b", func(t *testing.T) {
		var (
			mu         sync.Mutex
			routerAAct = make(map[uint16]bool)
			routerBAct = make(map[uint16]bool)
			routerBDel atomic.Int32
			onNetB     atomic.Bool
		)
		makeRouter := func(udn, extIP string, active map[uint16]bool, delCounter *atomic.Int32) *httptest.Server {
			return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/rootDesc.xml":
					_, _ = io.WriteString(w, testUPnPRootDescXMLWith(udn, "/ctl/IPConn"))
				case "/ctl/IPConn":
					bodyBytes, _ := io.ReadAll(r.Body)
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML(extIP))
					case strings.Contains(action, "AddPortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						active[uint16(extPort)] = true
						mu.Unlock()
						w.WriteHeader(http.StatusOK)
						_, _ = io.WriteString(w, testUPnPAddOKXML)
					case strings.Contains(action, "DeletePortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						delete(active, uint16(extPort))
						mu.Unlock()
						if delCounter != nil {
							delCounter.Add(1)
						}
						w.WriteHeader(http.StatusOK)
						_, _ = io.WriteString(w, testUPnPDeleteOKXML)
					}
				}
			}))
		}
		srvA := makeRouter("uuid:physical-router-A", "198.51.100.1", routerAAct, nil)
		t.Cleanup(srvA.Close)
		srvB := makeRouter("uuid:physical-router-B", "198.51.100.2", routerBAct, &routerBDel)
		t.Cleanup(srvB.Close)

		pm := NewPortMapper(51875, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50") // SAME localIP & SAME 192.168.1.1 on both networks!
		disableUDPForTest(pm)
		attachVirtualUPnPRouterWithDial(pm, func(localIP netip.Addr, addr string) (string, error) {
			if addr != "192.168.1.1:49152" {
				return "", errors.New("unexpected addr")
			}
			if onNetB.Load() {
				return srvB.Listener.Addr().String(), nil
			}
			return srvA.Listener.Addr().String(), nil
		}, []ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}})
		t.Cleanup(pm.Close)

		mA, err := pm.ProbeAndMap(t.Context())
		if err != nil || mA.upnpDeviceUDN != "uuid:physical-router-a" {
			t.Fatalf("expected Router A mapping, got %+v err=%v", mA, err)
		}

		// Switch physical network to Router B (identical LAN IP 192.168.1.1 and localIP 192.168.1.50, different UDN).
		onNetB.Store(true)
		mB, err := pm.ProbeAndMap(t.Context())
		if err != nil || mB.upnpDeviceUDN != "uuid:physical-router-b" {
			t.Fatalf("expected Router B mapping, got %+v err=%v", mB, err)
		}
		// Cleanup for Router A MUST NOT send DeletePortMapping to Router B and must report identity mismatch.
		if routerBDel.Load() != 0 {
			t.Fatalf("Router B received %d spurious DeletePortMapping call(s) intended for Router A!", routerBDel.Load())
		}
		mu.Lock()
		bHasMap := routerBAct[51875]
		mu.Unlock()
		if !bHasMap {
			t.Fatal("Router B's active mapping was deleted by Router A's cleanup")
		}
		sum := pm.LastCleanupSummary()
		if !sum.Attempted || sum.AllSucceeded || !strings.Contains(sum.LastFailure.Err, "identity mismatch") {
			t.Fatalf("expected explicit router identity mismatch failure for Router A teardown, got %+v", sum)
		}
	})

	t.Run("upnp_network_switch_vanished_local_ip_fails_pre_send_and_never_contacts_router_b", func(t *testing.T) {
		var bHitsOnOldIP atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/rootDesc.xml":
				_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:router-vanish-test", "/ctl/IPConn"))
			case "/ctl/IPConn":
				action := r.Header.Get("SOAPACTION")
				switch {
				case strings.Contains(action, "GetExternalIPAddress"):
					_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.9"))
				case strings.Contains(action, "AddPortMapping"):
					_, _ = io.WriteString(w, testUPnPAddOKXML)
				case strings.Contains(action, "DeletePortMapping"):
					bHitsOnOldIP.Add(1)
					_, _ = io.WriteString(w, testUPnPDeleteOKXML)
				}
			}
		}))
		t.Cleanup(srv.Close)

		oldIP := netip.MustParseAddr("192.168.1.50")
		var oldIPVanished atomic.Bool
		pm := NewPortMapper(51876, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = oldIP
		disableUDPForTest(pm)
		attachVirtualUPnPRouterWithDial(pm, func(localIP netip.Addr, addr string) (string, error) {
			if oldIPVanished.Load() && localIP == oldIP {
				return "", errors.New("bind: can't assign requested address")
			}
			return srv.Listener.Addr().String(), nil
		}, []ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}})

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		oldIPVanished.Store(true)
		pm.Close()

		if bHitsOnOldIP.Load() != 0 {
			t.Fatalf("vanished localIP must fail pre-send without issuing DeletePortMapping, got %d", bHitsOnOldIP.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || del.Succeeded || !strings.Contains(del.Err, "assign requested address") {
			t.Fatalf("expected observable vanished-localIP UPnP delete failure, got %+v", del)
		}
	})

	t.Run("upnp_url_alias_fragment_and_case_no_self_delete", func(t *testing.T) {
		var (
			ctrlPath    atomic.Value
			deleteCalls atomic.Int32
		)
		ctrlPath.Store("/ctl/IPConn")
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/rootDesc.xml":
				_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:same-physical-router", ctrlPath.Load().(string)))
			case "/ctl/IPConn":
				action := r.Header.Get("SOAPACTION")
				switch {
				case strings.Contains(action, "GetExternalIPAddress"):
					_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.32"))
				case strings.Contains(action, "AddPortMapping"):
					_, _ = io.WriteString(w, testUPnPAddOKXML)
				case strings.Contains(action, "DeletePortMapping"):
					deleteCalls.Add(1)
					_, _ = io.WriteString(w, testUPnPDeleteOKXML)
				}
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51873, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		// Same router returns aliased control URL with leading-zero numeric port, #fragment, and uppercase scheme.
		ctrlPath.Store("HTTP://192.168.1.1:049152/ctl/IPConn#v2")
		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("UPnP URL alias (:049152/#fragment/case) caused self-deletion: deletes=%d", deleteCalls.Load())
		}
	})

	t.Run("natpmp_same_gateway_different_local_ip_and_vanished_interface", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu          sync.Mutex
			dialedPairs [][2]netip.Addr
			vanishOldIP atomic.Bool
		)
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 {
					writePCPResponse(gwConn, src, buf[:n], 1, 0, [4]byte{}, 0)
					continue
				}
				if n == 2 && buf[0] == 0 && buf[1] == 0 {
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 31})
					continue
				}
				if n >= 12 && buf[0] == 0 && buf[1] == 1 {
					intPort := binary.BigEndian.Uint16(buf[4:6])
					extPort := binary.BigEndian.Uint16(buf[6:8])
					lease := binary.BigEndian.Uint32(buf[8:12])
					writeNATPMPMapResp(gwConn, src, 0, intPort, extPort, lease)
				}
			}
		}()

		oldIP := netip.MustParseAddr("192.168.1.50")
		newIP := netip.MustParseAddr("192.168.1.99")
		gwIP := netip.MustParseAddr("192.168.1.1")

		pm := NewPortMapper(51872, true)
		pm.gatewayOverride = gwIP
		pm.localIPOverride = oldIP
		disableUPnPForTest(pm)
		attachVirtualUDPGateway(pm, gwConn, func(localIP, gatewayIP netip.Addr) error {
			mu.Lock()
			dialedPairs = append(dialedPairs, [2]netip.Addr{localIP, gatewayIP})
			mu.Unlock()
			if vanishOldIP.Load() && localIP == oldIP {
				return errors.New("bind: can't assign requested address")
			}
			return nil
		})
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatalf("initial NAT-PMP map failed: %v", err)
		}
		vanishOldIP.Store(true)
		pm.mu.Lock()
		pm.localIPOverride = newIP
		pm.mu.Unlock()

		m2, err := pm.ProbeAndMap(t.Context())
		if err != nil || m2.localIP != newIP {
			t.Fatalf("expected new NAT-PMP mapping on %s, got %+v err=%v", newIP, m2, err)
		}
		sum := pm.LastCleanupSummary()
		if !sum.Attempted || sum.AllSucceeded || sum.FailedCount != 1 || !strings.Contains(sum.LastFailure.Err, "assign requested address") {
			t.Fatalf("expected observable old-interface cleanup failure, got %+v", sum)
		}
		mu.Lock()
		sawOld := false
		for _, pair := range dialedPairs {
			if pair[0] == oldIP && pair[1] == gwIP {
				sawOld = true
			}
		}
		mu.Unlock()
		if !sawOld {
			t.Fatal("expected old mapping teardown to bind to recorded old localIP")
		}
	})
}

// TestPortMapperConcurrentThreeBarrierRaceClean synchronizes deterministically on
// enter, Close committed + activeProbe sealed, commit, and delete barriers (zero sleeps).
func TestPortMapperConcurrentThreeBarrierRaceClean(t *testing.T) {
	var (
		mu          sync.Mutex
		active      = make(map[uint16]bool)
		addCount    atomic.Int32
		deleteCount atomic.Int32
		enterOnce   sync.Once
		commitOnce  sync.Once
		delOnce     sync.Once
		handlerWG   sync.WaitGroup
	)
	enteredAdd := make(chan struct{})
	releaseAdd := make(chan struct{})
	committedAdd := make(chan struct{})
	deletedCh := make(chan struct{})

	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlerWG.Add(1)
		defer handlerWG.Done()
		switch r.URL.Path {
		case "/rootDesc.xml":
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.44"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				addCount.Add(1)
				enterOnce.Do(func() { close(enteredAdd) })
				<-releaseAdd
				mu.Lock()
				active[uint16(extPort)] = true
				mu.Unlock()
				commitOnce.Do(func() { close(committedAdd) })
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				mu.Lock()
				delete(active, uint16(extPort))
				mu.Unlock()
				deleteCount.Add(1)
				delOnce.Do(func() { close(deletedCh) })
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51861, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.91")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, _ = pm.ProbeAndMap(context.Background())
		}()
	}

	// Barrier 1: AddPortMapping entered router.
	waitDoneOrFail(t, "enteredAdd barrier", enteredAdd)

	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			pm.Close()
		}()
	}
	// Deterministic seal barrier: prove Close() committed closed=true AND sealed activeProbe BEFORE releasing commit!
	waitDoneOrFail(t, "Close committed closedCh", pm.closedCh)
	waitActiveProbeSealed(t, pm)

	// Barrier 2: release AddPortMapping commit while Close() is converging.
	close(releaseAdd)
	waitDoneOrFail(t, "committedAdd barrier", committedAdd)
	// Barrier 3: verify DeletePortMapping executed and all goroutines + server handlers finished.
	waitDoneOrFail(t, "deletedCh barrier", deletedCh)
	wg.Wait()
	handlerWG.Wait()

	mu.Lock()
	leftover := len(active)
	mu.Unlock()
	if addCount.Load() != 1 || deleteCount.Load() != 1 || leftover != 0 {
		t.Fatalf("unexpected 3-barrier stress state: adds=%d deletes=%d leftover=%d", addCount.Load(), deleteCount.Load(), leftover)
	}
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("expected CurrentMapping() false after Close()")
	}
}
