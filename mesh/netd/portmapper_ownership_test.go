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

// TestPortMapperUPnPOwnershipVerificationPreventsBlindDelete covers #34 §1 & §2.2 (P0-3, P0-4):
//   - Unconfirmed UPnP creates NEVER blindly delete another LAN client's entry;
//   - 714 NoSuchEntry settles cleanly without delete;
//   - Unsupported GetSpecificPortMappingEntry (401) refuses blind delete & reports Uncertain=true;
//   - Confirmed teardown reuses ONE single TCP connection (keep-alive) across GET rootDesc.xml
//     and POST DeletePortMapping, and aborts if re-fetched controlURL/service mismatches.
func TestPortMapperUPnPOwnershipVerificationPreventsBlindDelete(t *testing.T) {
	t.Run("other_lan_client_owns_port_never_deleted", func(t *testing.T) {
		var (
			mu          sync.Mutex
			ownerClient = "192.168.1.200"
			deleteCalls atomic.Int32
		)
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.201"))
			case strings.Contains(action, "AddPortMapping"):
				w.WriteHeader(http.StatusInternalServerError) // empty 500 on port conflict
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				mu.Lock()
				c := ownerClient
				mu.Unlock()
				_, _ = io.WriteString(w, testUPnPGetSpecificOKXML(c, 9000))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				mu.Lock()
				ownerClient = ""
				mu.Unlock()
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51890, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("expected unconfirmed HTTP 500 probe to fail")
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("MUST NOT delete another LAN client's mapping, got %d DeletePortMapping calls", deleteCalls.Load())
		}
		mu.Lock()
		stillOwned := ownerClient == "192.168.1.200"
		mu.Unlock()
		if !stillOwned {
			t.Fatal("other LAN client's mapping was destroyed")
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("expected clean settlement without delete when another client owns port, got %+v", del)
		}
	})

	t.Run("fault_714_no_such_entry_settled_without_delete", func(t *testing.T) {
		var deleteCalls atomic.Int32
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.202"))
			case strings.Contains(action, "AddPortMapping"):
				w.WriteHeader(http.StatusInternalServerError)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(714, "NoSuchEntryInArray"))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51891, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("expected unconfirmed HTTP 500 probe to fail")
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("714 NoSuchEntry must settle without DeletePortMapping, got %d", deleteCalls.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("expected clean 714 settlement, got %+v", del)
		}
	})

	t.Run("get_specific_unsupported_401_skips_blind_delete_reports_uncertain", func(t *testing.T) {
		var deleteCalls atomic.Int32
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.203"))
			case strings.Contains(action, "AddPortMapping"):
				w.WriteHeader(http.StatusInternalServerError)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(401, "InvalidAction"))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51892, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("expected probe failure")
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("unsupported GetSpecificPortMappingEntry must NOT trigger blind DeletePortMapping, got %d", deleteCalls.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || del.Succeeded || !del.Uncertain || !strings.Contains(del.Err, "401") {
			t.Fatalf("expected Uncertain=true, Succeeded=false when ownership check fails, got %+v", del)
		}
	})

	t.Run("single_tcp_connection_keepalive_reuse_and_endpoint_mismatch_abort", func(t *testing.T) {
		var (
			mu            sync.Mutex
			teardownPhase atomic.Bool
			teardownAddrs = make(map[string]int)
			ctrlPath      atomic.Value
			deleteCalls   atomic.Int32
		)
		ctrlPath.Store("/ctl/IPConn")
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if teardownPhase.Load() {
				mu.Lock()
				teardownAddrs[r.RemoteAddr]++
				mu.Unlock()
			}
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:single-conn-igd", ctrlPath.Load().(string)))
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.204"))
			case strings.Contains(action, "AddPortMapping"):
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51893, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

		m, err := pm.ProbeAndMap(t.Context())
		if err != nil {
			t.Fatal(err)
		}

		// Part A: Re-fetched controlURL mismatch must abort before issuing DeletePortMapping.
		ctrlPath.Store("/ctl/OtherControl")
		if err, unc := pm.upnpCleanupCandidate(t.Context(), &cleanupCandidate{mapping: m, confirmedCreate: true}); err == nil || !unc || !strings.Contains(err.Error(), "identity mismatch") {
			t.Fatalf("expected controlURL mismatch abort with uncertain=true, got err=%v unc=%v", err, unc)
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("expected 0 DeletePortMapping calls on controlURL mismatch, got %d", deleteCalls.Load())
		}

		// Part B: Matching endpoint reuses ONE single TCP connection across GET rootDesc.xml + POST DeletePortMapping.
		ctrlPath.Store("/ctl/IPConn")
		teardownPhase.Store(true)
		pm.Close()

		mu.Lock()
		distinctConns := len(teardownAddrs)
		totalReqs := 0
		for _, c := range teardownAddrs {
			totalReqs += c
		}
		mu.Unlock()
		if deleteCalls.Load() != 1 || totalReqs != 2 || distinctConns != 1 {
			t.Fatalf("expected GET rootDesc + POST DeletePortMapping to reuse 1 TCP connection: deletes=%d reqs=%d conns=%d",
				deleteCalls.Load(), totalReqs, distinctConns)
		}
	})
}

// TestPortMapperSameRouterLocalIPChangeAndDifferentGatewaySwitch restores the 2 network-change
// regression tests (P2-2) and covers the P0-5 same-router DHCP change during renewal Close().
func TestPortMapperSameRouterLocalIPChangeAndDifferentGatewaySwitch(t *testing.T) {
	t.Run("same_router_local_ip_update_and_close_via_new_local_ip", func(t *testing.T) {
		var (
			mu          sync.Mutex
			active      = make(map[uint16]string)
			deleteCalls atomic.Int32
			vanishOldIP atomic.Bool
		)
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:dhcp-router", "/ctl/IPConn"))
				return
			}
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.210"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				client, _ := extractXMLTagString(bodyBytes, "NewInternalClient")
				mu.Lock()
				active[uint16(extPort)] = client
				mu.Unlock()
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				mu.Lock()
				delete(active, uint16(extPort))
				mu.Unlock()
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		oldIP := netip.MustParseAddr("192.168.1.50")
		newIP := netip.MustParseAddr("192.168.1.99")
		pm := NewPortMapper(51894, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = oldIP
		disableUDPForTest(pm)
		attachVirtualUPnPRouterWithDial(pm, func(localIP netip.Addr, _ string) (string, error) {
			if vanishOldIP.Load() && localIP == oldIP {
				return "", errors.New("bind: can't assign requested address")
			}
			return httpSrv.Listener.Addr().String(), nil
		}, []ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}})

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		vanishOldIP.Store(true)
		pm.mu.Lock()
		pm.localIPOverride = newIP
		pm.mu.Unlock()
		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("same-router DHCP update must not self-delete, got %d", deleteCalls.Load())
		}
		mu.Lock()
		gotClient := active[51894]
		mu.Unlock()
		if gotClient != "192.168.1.99" {
			t.Fatalf("expected active slot updated to 192.168.1.99, got %q", gotClient)
		}
		pm.Close()
		mu.Lock()
		leftover := len(active)
		mu.Unlock()
		if leftover != 0 || !pm.LastDeleteResult().Succeeded {
			t.Fatalf("expected clean Close via new localIP 192.168.1.99: leftover=%d del=%+v", leftover, pm.LastDeleteResult())
		}
	})

	t.Run("same_router_local_ip_change_close_during_renewal_uses_newest_local_ip", func(t *testing.T) {
		var (
			mu          sync.Mutex
			active      = make(map[uint16]string)
			blockRenew  atomic.Bool
			vanishOldIP atomic.Bool
			enterOnce   sync.Once
			enteredAdd  = make(chan struct{})
			releaseAdd  = make(chan struct{})
		)
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:p0-5-router", "/ctl/IPConn"))
				return
			}
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.211"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				client, _ := extractXMLTagString(bodyBytes, "NewInternalClient")
				if blockRenew.Load() {
					enterOnce.Do(func() { close(enteredAdd) })
					<-releaseAdd
				}
				mu.Lock()
				active[uint16(extPort)] = client
				mu.Unlock()
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				mu.Lock()
				delete(active, uint16(extPort))
				mu.Unlock()
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		oldIP := netip.MustParseAddr("192.168.1.50")
		newIP := netip.MustParseAddr("192.168.1.99")
		pm := NewPortMapper(51895, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = oldIP
		disableUDPForTest(pm)
		attachVirtualUPnPRouterWithDial(pm, func(localIP netip.Addr, _ string) (string, error) {
			if vanishOldIP.Load() && localIP == oldIP {
				return "", errors.New("bind: can't assign requested address")
			}
			return httpSrv.Listener.Addr().String(), nil
		}, []ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}})

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		// Old IP vanishes; renewal runs on newIP while Close() detaches oldIP mapping first.
		vanishOldIP.Store(true)
		blockRenew.Store(true)
		pm.mu.Lock()
		pm.localIPOverride = newIP
		pm.mu.Unlock()

		probeDone := make(chan error, 1)
		go func() {
			_, perr := pm.ProbeAndMap(context.Background())
			probeDone <- perr
		}()
		waitBarrierOrFail(t, "P0-5 renewal AddPortMapping", enteredAdd, probeDone)

		closeDone := make(chan struct{})
		go func() {
			pm.Close()
			close(closeDone)
		}()
		waitDoneOrFail(t, "Close committed closedCh", pm.closedCh)
		waitActiveProbeSealed(t, pm)
		close(releaseAdd)
		waitDoneOrFail(t, "Close() P0-5", closeDone)
		waitProbeErr(t, probeDone, ErrPortMapperClosed)

		mu.Lock()
		leftover := len(active)
		mu.Unlock()
		if leftover != 0 || !pm.LastDeleteResult().Succeeded {
			t.Fatalf("same-slot dedup must use newest reachable localIP metadata: leftover=%d del=%+v", leftover, pm.LastDeleteResult())
		}
	})

	t.Run("different_gateway_switch_deletes_old_gateway_mapping", func(t *testing.T) {
		gw1Conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gw1Conn.Close() })
		gw2Conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gw2Conn.Close() })

		servePCP := func(conn *net.UDPConn, extIP [4]byte, active *atomic.Int32) {
			buf := make([]byte, 128)
			for {
				n, src, rerr := conn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n < 60 || buf[0] != 2 || buf[1] != 1 {
					continue
				}
				lease := binary.BigEndian.Uint32(buf[4:8])
				if lease == 0 {
					active.Add(-1)
				} else {
					active.Add(1)
				}
				writePCPResponse(conn, src, buf[:n], 0, lease, extIP, 54350)
			}
		}
		var gw1Active, gw2Active atomic.Int32
		go servePCP(gw1Conn, [4]byte{203, 0, 113, 1}, &gw1Active)
		go servePCP(gw2Conn, [4]byte{203, 0, 113, 2}, &gw2Active)

		gw1 := netip.MustParseAddr("192.168.1.1")
		gw2 := netip.MustParseAddr("192.168.2.1")
		pm := NewPortMapper(51896, true)
		pm.gatewayOverride = gw1
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUPnPForTest(pm)
		pm.dialUDPFunc = func(_, gatewayIP netip.Addr, _ int) (net.Conn, error) {
			if gatewayIP == gw1 {
				return net.DialUDP("udp4", nil, gw1Conn.LocalAddr().(*net.UDPAddr))
			}
			return net.DialUDP("udp4", nil, gw2Conn.LocalAddr().(*net.UDPAddr))
		}

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		pm.mu.Lock()
		pm.gatewayOverride = gw2
		pm.localIPOverride = netip.MustParseAddr("192.168.2.50")
		pm.mu.Unlock()
		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		if gw1Active.Load() != 0 || gw2Active.Load() != 1 {
			t.Fatalf("expected gw1 deleted and gw2 active, got gw1=%d gw2=%d", gw1Active.Load(), gw2Active.Load())
		}
		pm.Close()
		if gw1Active.Load() != 0 || gw2Active.Load() != 0 {
			t.Fatalf("expected 0 active on both gateways after Close, got gw1=%d gw2=%d", gw1Active.Load(), gw2Active.Load())
		}
	})
}
