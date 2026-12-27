package netd

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestPortMapperStatusChangedCallbackReentrantSafe(t *testing.T) {
	var deleted atomic.Bool
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rootDesc.xml":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.79"))
			case strings.Contains(action, "AddPortMapping"):
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				deleted.Store(true)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51849, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.79")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

	var callbackRan atomic.Bool
	pm.statusChanged = func() {
		if strings.HasPrefix(pm.StatusString(), "upnp:") && callbackRan.CompareAndSwap(false, true) {
			// Re-entrant synchronous Close + Status + ProbeAndMap inside observer MUST NOT deadlock.
			pm.Close()
			_ = pm.Status()
			_, _ = pm.ProbeAndMap(context.Background())
		}
	}

	done := make(chan struct{})
	go func() {
		_, _ = pm.ProbeAndMap(context.Background())
		close(done)
	}()
	waitDoneOrFail(t, "re-entrant statusChanged ProbeAndMap", done)
	if !callbackRan.Load() || !deleted.Load() {
		t.Fatalf("expected re-entrant Close inside statusChanged to delete mapping: cb=%v deleted=%v", callbackRan.Load(), deleted.Load())
	}
	if !pm.Status().Closed {
		t.Fatal("expected PortMapper closed after re-entrant Close")
	}
}

func TestPortMapperNATPMPErrorAndPCPTimeoutDeleteFailures(t *testing.T) {
	t.Run("natpmp_delete_refused", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 {
					writePCPResponse(gwConn, src, buf[:n], 1, 0, [4]byte{}, 0)
				} else if n == 2 && buf[0] == 0 && buf[1] == 0 {
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 67})
				} else if n >= 12 && buf[0] == 0 && buf[1] == 1 {
					intPort := binary.BigEndian.Uint16(buf[4:6])
					extPort := binary.BigEndian.Uint16(buf[6:8])
					lease := binary.BigEndian.Uint32(buf[8:12])
					code := uint16(0)
					if lease == 0 {
						code = 2
					}
					writeNATPMPMapResp(gwConn, src, code, intPort, extPort, lease)
				}
			}
		}()
		pm := NewPortMapper(51851, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.81")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		pm.Close()
		if del := pm.LastDeleteResult(); !del.Attempted || del.Succeeded || !strings.Contains(del.Err, "error code 2") {
			t.Fatalf("expected observable NAT-PMP delete error code 2, got %+v", del)
		}
	})

	t.Run("pcp_delete_bounded_timeout", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 && binary.BigEndian.Uint32(buf[4:8]) > 0 {
					writePCPResponse(gwConn, src, buf[:n], 0, binary.BigEndian.Uint32(buf[4:8]), [4]byte{203, 0, 113, 91}, 54329)
				}
			}
		}()
		pm := NewPortMapper(51852, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.82")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		pm.Close()
		if del := pm.LastDeleteResult(); !del.Attempted || del.Succeeded || del.Protocol != "pcp" || del.Err == "" {
			t.Fatalf("expected observable PCP delete timeout failure, got %+v", del)
		}
	})
}

func TestPortMapperUDPResponseCorrelationAndStrictGetExternalIPSOAP(t *testing.T) {
	nonce := [12]byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	makePCP := func(resCode, proto byte, intPort, extPort uint16, lease uint32, ip [4]byte) []byte {
		resp := make([]byte, 60)
		resp[0] = 2
		resp[1] = 0x81
		resp[3] = resCode
		binary.BigEndian.PutUint32(resp[4:8], lease)
		copy(resp[24:36], nonce[:])
		resp[36] = proto
		binary.BigEndian.PutUint16(resp[40:42], intPort)
		binary.BigEndian.PutUint16(resp[42:44], extPort)
		resp[54] = 0xff
		resp[55] = 0xff
		copy(resp[56:60], ip[:])
		return resp
	}
	if _, _, v, _ := inspectPCPMapResponse(makePCP(0, 6, 51820, 51820, 1800, [4]byte{203, 0, 113, 1}), nonce, 51820); v != udpPacketIgnore {
		t.Fatalf("expected PCP TCP protocol ignored, got verdict %v", v)
	}
	if _, _, v, _ := inspectPCPMapResponse(makePCP(4, 6, 51820, 0, 0, [4]byte{}), nonce, 51820); v != udpPacketIgnore {
		t.Fatalf("expected PCP error with wrong protocol ignored, got verdict %v", v)
	}
	if _, _, v, _ := inspectPCPMapResponse(makePCP(4, 17, 9999, 0, 0, [4]byte{}), nonce, 51820); v != udpPacketIgnore {
		t.Fatalf("expected PCP error with wrong port ignored, got verdict %v", v)
	}
	if _, _, v, _ := inspectPCPMapResponse(makePCP(0, 17, 51820, 51820, 1800, [4]byte{0, 0, 0, 0}), nonce, 51820); v != udpPacketAnomalous {
		t.Fatalf("expected PCP unspecified external IP anomalous, got verdict %v", v)
	}
	if v, _ := inspectPCPDeleteResponse(makePCP(0, 6, 51820, 0, 0, [4]byte{}), nonce, 51820); v != udpPacketIgnore {
		t.Fatalf("expected PCP delete TCP protocol ignored, got verdict %v", v)
	}

	var natResp [16]byte
	natResp[0] = 0
	natResp[1] = 129
	binary.BigEndian.PutUint16(natResp[2:4], 2)
	binary.BigEndian.PutUint16(natResp[8:10], 9999)
	if _, _, v, _ := inspectNATPMPMapResponse(natResp[:], 51820); v != udpPacketIgnore {
		t.Fatalf("expected NAT-PMP error with wrong port ignored, got verdict %v", v)
	}
	binary.BigEndian.PutUint16(natResp[2:4], 0)
	if v, _ := inspectNATPMPDeleteResponse(natResp[:], 51820); v != udpPacketIgnore {
		t.Fatalf("expected NAT-PMP delete mismatched port ignored, got verdict %v", v)
	}

	// Verify strict SOAP namespace/uniqueness/Fault rules across actions.
	svc := upnpServiceTypes[1]
	for _, tc := range []struct {
		action string
		xml    string
	}{
		{"GetExternalIPAddress", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetExternalIPAddressResponse xmlns:u="urn:evil:1"><NewExternalIPAddress>198.51.100.1</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`},
		{"GetExternalIPAddress", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetExternalIPAddressResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewExternalIPAddress>198.51.100.1</NewExternalIPAddress><NewExternalIPAddress>198.51.100.2</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`},
		{"GetExternalIPAddress", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetExternalIPAddressResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewExternalIPAddress><s:Fault/></NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault/></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail><UPnPError xmlns="urn:wrong"><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Header/><s:Header/><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body><s:Header/></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>TRAILING`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1">stray</u:AddPortMappingResponse></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail><s:Fault/><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode><s:Fault/></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><extra/><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail>stray<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>`},
		{"AddPortMapping", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Header>stray</s:Header><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`},
	} {
		if _, err := parseUPnPSOAPEnvelope([]byte(tc.xml), svc, tc.action); err == nil {
			t.Fatalf("expected strict SOAP parser (%s) to reject %s", tc.action, tc.xml)
		}
	}
	// Text inside a child extension element under Header remains valid.
	validHeaderXML := `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Header><ext:Token xmlns:ext="urn:test">ok</ext:Token></s:Header><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`
	if parsed, err := parseUPnPSOAPEnvelope([]byte(validHeaderXML), svc, "AddPortMapping"); err != nil || !parsed.hasAction {
		t.Fatalf("expected valid SOAP Header extension element accepted, got %+v err=%v", parsed, err)
	}
}

// TestPortMapperCancelledRenewalSameSlotMergesUncertaintyOnClose covers P1-5.
func TestPortMapperCancelledRenewalSameSlotMergesUncertaintyOnClose(t *testing.T) {
	gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = gwConn.Close() })

	var (
		dropRenew  atomic.Bool
		enterOnce  sync.Once
		enteredRen = make(chan struct{})
	)
	go func() {
		buf := make([]byte, 128)
		for {
			n, src, rerr := gwConn.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			if n < 60 || buf[0] != 2 || buf[1] != 1 {
				continue
			}
			lease := binary.BigEndian.Uint32(buf[4:8])
			if lease > 0 && dropRenew.Load() {
				enterOnce.Do(func() { close(enteredRen) })
				continue
			}
			writePCPResponse(gwConn, src, buf[:n], 0, lease, [4]byte{203, 0, 113, 130}, 54430)
		}
	}()

	pm := NewPortMapper(51885, true)
	pm.convergenceTimeout = 60 * time.Millisecond
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.85")
	attachVirtualUDPGateway(pm, gwConn, nil)
	disableUPnPForTest(pm)

	if _, err := pm.ProbeAndMap(t.Context()); err != nil {
		t.Fatal(err)
	}
	dropRenew.Store(true)
	renCtx, cancelRen := context.WithCancel(context.Background())
	renDone := make(chan error, 1)
	go func() {
		_, rerr := pm.ProbeAndMap(renCtx)
		renDone <- rerr
	}()
	waitBarrierOrFail(t, "PCP renewal", enteredRen, renDone)
	cancelRen()
	waitProbeErr(t, renDone, context.Canceled)

	if _, ok := pm.CurrentMapping(); !ok {
		t.Fatal("expected existing active mapping preserved after caller-cancelled renewal")
	}
	// A subsequent confirmed renewal on the SAME slot MUST NOT clear the earlier unsettled uncertainty (P1-1).
	dropRenew.Store(false)
	if _, err := pm.ProbeAndMap(t.Context()); err != nil {
		t.Fatalf("subsequent same-slot renewal failed: %v", err)
	}
	pm.Close()
	if del := pm.LastDeleteResult(); !del.Attempted || !del.Uncertain || del.Succeeded {
		t.Fatalf("Close() lost same-slot renewal uncertainty after subsequent success: %+v", del)
	}
}

// TestPortMapperSSDPDiscoveryCapAndBoundedCloseCleanupBudget covers P1-6.
func TestPortMapperSSDPDiscoveryCapAndBoundedCloseCleanupBudget(t *testing.T) {
	var (
		seenMu      sync.Mutex
		seenUDNs    = make(map[string]bool)
		stallDelete atomic.Bool
	)
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rootDesc.xml":
			udn := r.URL.Query().Get("udn")
			seenMu.Lock()
			seenUDNs[udn] = true
			seenMu.Unlock()
			if stallDelete.Load() {
				select {
				case <-r.Context().Done():
				case <-time.After(2 * time.Second):
				}
				return
			}
			_, _ = io.WriteString(w, testUPnPRootDescXMLWith(udn, "/ctl/IPConn?udn="+udn))
		case "/ctl/IPConn":
			if strings.Contains(r.Header.Get("SOAPACTION"), "GetExternalIPAddress") {
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.140"))
				return
			}
			w.WriteHeader(http.StatusInternalServerError)
		}
	}))
	t.Cleanup(httpSrv.Close)

	routes := make(map[string]string)
	var discoveries []ssdpDiscovery
	for i := 1; i <= 8; i++ {
		ip := fmt.Sprintf("192.168.1.%d", i)
		routes[ip+":49152"] = httpSrv.Listener.Addr().String()
		discoveries = append(discoveries, ssdpDiscovery{
			Location: fmt.Sprintf("http://%s:49152/rootDesc.xml?udn=uuid:r-%d", ip, i),
			SourceIP: netip.MustParseAddr(ip),
		})
	}

	pm := NewPortMapper(51886, true)
	pm.cleanupBudget = 160 * time.Millisecond
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.86")
	disableUDPForTest(pm)
	attachVirtualUPnPRouter(pm, routes, discoveries)
	t.Cleanup(pm.Close)

	_, _ = pm.ProbeAndMap(t.Context())
	seenMu.Lock()
	uniqueCount := len(seenUDNs)
	seenMu.Unlock()
	if uniqueCount != maxUPnPDiscoveryCandidates {
		t.Fatalf("expected exactly %d capped SSDP endpoints contacted (out of 8), got %d", maxUPnPDiscoveryCandidates, uniqueCount)
	}

	stallDelete.Store(true)
	pm.mu.Lock()
	for i := 1; i <= 3; i++ {
		ip := fmt.Sprintf("192.168.1.%d", i)
		pm.pendingTeardown = append(pm.pendingTeardown, cleanupCandidate{
			confirmedCreate: true,
			mapping: PortMapping{
				Protocol:      "upnp",
				ExternalAddr:  netip.MustParseAddrPort(fmt.Sprintf("198.51.100.%d:51886", i)),
				InternalPort:  51886,
				upnpControl:   fmt.Sprintf("http://%s:49152/ctl/IPConn", ip),
				upnpDescURL:   fmt.Sprintf("http://%s:49152/rootDesc.xml?udn=uuid:r-%d", ip, i),
				upnpDeviceUDN: fmt.Sprintf("uuid:r-%d", i),
				upnpService:   upnpServiceTypes[1],
				upnpSourceIP:  netip.MustParseAddr(ip),
				localIP:       netip.MustParseAddr("192.168.1.86"),
			},
		})
	}
	pm.mu.Unlock()

	start := time.Now()
	pm.Close()
	elapsed := time.Since(start)
	if elapsed > 700*time.Millisecond {
		t.Fatalf("Close() exceeded single overall cleanup budget (160ms): took %v", elapsed)
	}
	sum := pm.LastCleanupSummary()
	if !sum.Attempted || sum.AllSucceeded || sum.FailedCount < 3 {
		t.Fatalf("expected budget exhaustion failures recorded, got %+v", sum)
	}
	var sawBudgetExhausted bool
	for _, r := range sum.Results {
		if !r.Attempted && r.Uncertain && strings.Contains(r.Err, "cleanup budget exhausted") {
			sawBudgetExhausted = true
		}
	}
	if !sawBudgetExhausted {
		t.Fatalf("expected skipped target to record cleanup budget exhaustion, got %+v", sum.Results)
	}
}
