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
	"time"
)

func TestPortMapperNATPMPRoundTripAndCloseDelete(t *testing.T) {
	gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock natpmp gateway: %v", err)
	}
	t.Cleanup(func() { _ = gwConn.Close() })

	var (
		mu     sync.Mutex
		active = make(map[uint16]bool)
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
				writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 42})
				continue
			}
			if n >= 12 && buf[0] == 0 && buf[1] == 1 {
				intPort := binary.BigEndian.Uint16(buf[4:6])
				extPort := binary.BigEndian.Uint16(buf[6:8])
				lease := binary.BigEndian.Uint32(buf[8:12])
				mu.Lock()
				if lease == 0 {
					delete(active, intPort)
				} else {
					active[intPort] = true
				}
				mu.Unlock()
				writeNATPMPMapResp(gwConn, src, 0, intPort, extPort, lease)
			}
		}
	}()

	pm := NewPortMapper(51820, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
	attachVirtualUDPGateway(pm, gwConn, nil)
	disableUPnPForTest(pm)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap NAT-PMP failed: %v", err)
	}
	if m.Protocol != "natpmp" || m.LeaseSeconds != defaultPortMapLeaseSeconds {
		t.Fatalf("unexpected natpmp mapping: %+v", m)
	}
	if m.ExternalAddr.String() != "198.51.100.42:51820" || !m.IsGlobalIP {
		t.Fatalf("unexpected external mapping: %+v", m)
	}
	if !strings.HasPrefix(pm.StatusString(), "natpmp: 198.51.100.42:51820") {
		t.Fatalf("unexpected status string: %s", pm.StatusString())
	}

	pm.Close()

	mu.Lock()
	remaining := len(active)
	mu.Unlock()
	if remaining != 0 {
		t.Fatalf("expected 0 active NAT-PMP mappings after Close(), got %d", remaining)
	}
	delRes := pm.LastDeleteResult()
	if !delRes.Attempted || !delRes.Succeeded || delRes.Uncertain || delRes.Protocol != "natpmp" || delRes.Err != "" {
		t.Fatalf("unexpected NAT-PMP delete result: %+v", delRes)
	}
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("expected CurrentMapping() false after Close()")
	}
}

func TestPortMapperPCPRoundTripRenewalAndCloseDelete(t *testing.T) {
	gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen mock pcp gateway: %v", err)
	}
	t.Cleanup(func() { _ = gwConn.Close() })

	var (
		mu     sync.Mutex
		active = make(map[[12]byte]uint16)
		nonces [][12]byte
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
			intPort := binary.BigEndian.Uint16(buf[40:42])
			var nonce [12]byte
			copy(nonce[:], buf[24:36])

			mu.Lock()
			if lease == 0 {
				delete(active, nonce)
			} else {
				active[nonce] = intPort
				nonces = append(nonces, nonce)
			}
			mu.Unlock()
			writePCPResponse(gwConn, src, buf[:n], 0, lease, [4]byte{203, 0, 113, 77}, 54321)
		}
	}()

	pm := NewPortMapper(51821, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.51")
	attachVirtualUDPGateway(pm, gwConn, nil)
	disableUPnPForTest(pm)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m1, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap PCP failed: %v", err)
	}
	if m1.Protocol != "pcp" || m1.ExternalAddr.String() != "203.0.113.77:54321" || !m1.IsGlobalIP || m1.LeaseSeconds != defaultPortMapLeaseSeconds {
		t.Fatalf("unexpected PCP mapping: %+v", m1)
	}

	m2, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("renewal ProbeAndMap PCP failed: %v", err)
	}
	if m2.pcpNonce != m1.pcpNonce {
		t.Fatalf("expected PCP renewal to reuse nonce")
	}
	mu.Lock()
	if len(active) != 1 || len(nonces) != 2 || nonces[0] != nonces[1] {
		mu.Unlock()
		t.Fatalf("expected 1 renewed PCP mapping with identical nonce, active=%d nonces=%d", len(active), len(nonces))
	}
	mu.Unlock()

	pm.Close()

	mu.Lock()
	remaining := len(active)
	mu.Unlock()
	if remaining != 0 {
		t.Fatalf("expected 0 active PCP mappings after Close(), got %d", remaining)
	}
	delRes := pm.LastDeleteResult()
	if !delRes.Attempted || !delRes.Succeeded || delRes.Uncertain || delRes.Protocol != "pcp" || delRes.Err != "" {
		t.Fatalf("unexpected PCP delete result: %+v", delRes)
	}
}

func TestPortMapperUPnPIGDRoundTripFiniteLease(t *testing.T) {
	var added, deleted atomic.Bool
	var seenLease atomic.Uint32
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rootDesc.xml":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.99"))
			case strings.Contains(action, "AddPortMapping"):
				if lease, ok := extractXMLTagUint32(bodyBytes, "NewLeaseDuration"); ok {
					seenLease.Store(lease)
				}
				added.Store(true)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				deleted.Store(true)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51822, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.52")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	m, err := pm.ProbeAndMap(ctx)
	if err != nil {
		t.Fatalf("ProbeAndMap UPnP failed: %v", err)
	}
	if m.Protocol != "upnp" || m.ExternalAddr.String() != "198.51.100.99:51822" || !added.Load() {
		t.Fatalf("unexpected UPnP mapping: %+v (added=%v)", m, added.Load())
	}
	if seenLease.Load() != defaultPortMapLeaseSeconds || m.LeaseSeconds != defaultPortMapLeaseSeconds {
		t.Fatalf("expected finite lease %d, got wire=%d mapping=%d", defaultPortMapLeaseSeconds, seenLease.Load(), m.LeaseSeconds)
	}

	pm.Close()
	if !deleted.Load() {
		t.Fatalf("expected UPnP DeletePortMapping on Close()")
	}
	delRes := pm.LastDeleteResult()
	if !delRes.Attempted || !delRes.Succeeded || delRes.Uncertain || delRes.Protocol != "upnp" || delRes.Err != "" {
		t.Fatalf("unexpected UPnP delete result: %+v", delRes)
	}
}

func TestPortMapperUPnPFiniteLeaseRejectionAndStrictSOAPValidation(t *testing.T) {
	cases := []struct {
		name           string
		httpStatus     int
		body           string
		wantSentinel   bool
		wantErrSubstrs []string
		expectCleanup  bool
	}{
		{
			name:           "http_500_upnp_725_only_permanent_leases",
			httpStatus:     http.StatusInternalServerError,
			body:           testUPnPFaultXML(725, "OnlyPermanentLeasesSupported"),
			wantSentinel:   true,
			wantErrSubstrs: []string{"725", "OnlyPermanentLeasesSupported"},
		},
		{
			name:           "http_200_soap_fault_725_rejected_never_published",
			httpStatus:     http.StatusOK,
			body:           testUPnPFaultXML(725, "OnlyPermanentLeasesSupported"),
			wantSentinel:   true,
			wantErrSubstrs: []string{"725", "OnlyPermanentLeasesSupported"},
		},
		{
			name:           "http_500_generic_501_no_lease_zero_fallback",
			httpStatus:     http.StatusInternalServerError,
			body:           testUPnPFaultXML(501, "ActionFailed"),
			wantErrSubstrs: []string{"501", "ActionFailed"},
		},
		{
			name:           "http_200_empty_body_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           "",
			wantErrSubstrs: []string{"empty upnp soap response"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_wrong_action_response_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:GetStatusInfoResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"unexpected soap Body element"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_wrong_service_namespace_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:2"/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"unexpected soap Body element"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_wrong_envelope_namespace_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://evil.example/soap"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"unexpected soap root"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_duplicate_body_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"multiple soap Body"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_mixed_action_and_fault_in_body_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/><s:Fault/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"exactly one child"},
			expectCleanup:  true,
		},
		{
			name:           "http_500_empty_fault_treated_as_unconfirmed_not_rejected",
			httpStatus:     http.StatusInternalServerError,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault/></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"without valid SOAP fault"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_nested_child_in_add_response_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><u:DeletePortMappingResponse/></u:AddPortMappingResponse></s:Body></s:Envelope>`,
			wantErrSubstrs: []string{"unexpected child element"},
			expectCleanup:  true,
		},
		{
			name:           "http_200_header_after_body_rejected_and_cleaned_up",
			httpStatus:     http.StatusOK,
			body:           `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body><s:Header/></s:Envelope>`,
			wantErrSubstrs: []string{"Header must precede Body"},
			expectCleanup:  true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var addCalls, leaseZeroCalls, deleteCalls atomic.Int32
			httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/rootDesc.xml":
					w.Header().Set("Content-Type", "text/xml")
					_, _ = io.WriteString(w, testUPnPRootDescXML)
				case "/ctl/IPConn":
					bodyBytes, _ := io.ReadAll(r.Body)
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.88"))
					case strings.Contains(action, "AddPortMapping"):
						addCalls.Add(1)
						lease, ok := extractXMLTagUint32(bodyBytes, "NewLeaseDuration")
						if !ok || lease == 0 {
							leaseZeroCalls.Add(1)
							w.WriteHeader(http.StatusOK)
							_, _ = io.WriteString(w, testUPnPAddOKXML)
							return
						}
						w.WriteHeader(tc.httpStatus)
						_, _ = io.WriteString(w, tc.body)
					case strings.Contains(action, "GetSpecificPortMappingEntry"):
						// Report our own localIP/localPort so ownership is verified before delete.
						_, _ = io.WriteString(w, testUPnPGetSpecificOKXML("192.168.1.53", 51823))
					case strings.Contains(action, "DeletePortMapping"):
						deleteCalls.Add(1)
						w.WriteHeader(http.StatusOK)
						_, _ = io.WriteString(w, testUPnPDeleteOKXML)
					}
				}
			}))
			t.Cleanup(httpSrv.Close)

			pm := NewPortMapper(51823, true)
			pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
			pm.localIPOverride = netip.MustParseAddr("192.168.1.53")
			disableUDPForTest(pm)
			attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
			t.Cleanup(pm.Close)

			_, err := pm.ProbeAndMap(t.Context())
			if err == nil {
				t.Fatal("expected ProbeAndMap to fail")
			}
			if tc.wantSentinel && !errors.Is(err, ErrPermanentLeaseRejected) {
				t.Fatalf("expected ErrPermanentLeaseRejected, got %v", err)
			}
			if leaseZeroCalls.Load() != 0 {
				t.Fatalf("permanent lease=0 UPnP request must NEVER be sent, got %d", leaseZeroCalls.Load())
			}
			if addCalls.Load() != 1 {
				t.Fatalf("expected exactly 1 AddPortMapping attempt, got %d", addCalls.Load())
			}
			if tc.expectCleanup && deleteCalls.Load() != 1 {
				t.Fatalf("expected uncertain SOAP anomaly to trigger 1 cleanup delete, got %d", deleteCalls.Load())
			}
			if !tc.expectCleanup && deleteCalls.Load() != 0 {
				t.Fatalf("explicit SOAP Fault rejection must not trigger spurious delete, got %d", deleteCalls.Load())
			}
			if _, ok := pm.CurrentMapping(); ok {
				t.Fatal("mapping must not be stored")
			}
			if pm.StatusString() != "unavailable" {
				t.Fatalf("StatusString = %q, want unavailable", pm.StatusString())
			}
			lastErr := pm.LastError()
			for _, sub := range tc.wantErrSubstrs {
				if !strings.Contains(lastErr, sub) {
					t.Fatalf("LastError %q missing expected substring %q", lastErr, sub)
				}
			}
		})
	}
}

func TestPortMapperUPnPMultiEndpointPreserves725AndSSDPDiscoveryRecordsSource(t *testing.T) {
	srv1 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rootDesc.xml":
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			if strings.Contains(r.Header.Get("SOAPACTION"), "GetExternalIPAddress") {
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.81"))
				return
			}
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = io.WriteString(w, testUPnPFaultXML(725, "OnlyPermanentLeasesSupported"))
		}
	}))
	t.Cleanup(srv1.Close)
	srv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	t.Cleanup(srv2.Close)

	pm := NewPortMapper(51824, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.54")
	disableUDPForTest(pm)
	attachVirtualUPnPRouter(pm,
		map[string]string{
			"192.168.1.1:49152": srv1.Listener.Addr().String(),
			"192.168.1.2:49152": srv2.Listener.Addr().String(),
		},
		[]ssdpDiscovery{
			{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")},
			{Location: "http://192.168.1.2:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.2")},
		},
	)
	t.Cleanup(pm.Close)

	_, err := pm.ProbeAndMap(t.Context())
	if !errors.Is(err, ErrPermanentLeaseRejected) {
		t.Fatalf("expected ErrPermanentLeaseRejected preserved when second UPnP endpoint returns 404, got %v", err)
	}
	rejs := pm.LastProbeRejections()
	var saw725, saw404 bool
	for _, r := range rejs {
		if r.PermanentLeaseErr && strings.Contains(r.Err, "725") {
			saw725 = true
		}
		if strings.Contains(r.Err, "404") {
			saw404 = true
		}
	}
	if !saw725 || !saw404 {
		t.Fatalf("expected both 725 and 404 diagnostics preserved, got %+v", rejs)
	}

	ssdpSrv, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ssdpSrv.Close() })
	go func() {
		buf := make([]byte, 2048)
		for {
			n, src, rerr := ssdpSrv.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			if strings.Contains(string(buf[:n]), "M-SEARCH") {
				_, _ = ssdpSrv.WriteToUDP([]byte("HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.1:49152/rootDesc.xml\r\n\r\n"), src)
			}
		}
	}()
	clientConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = clientConn.Close() })
	found := discoverUPnPLocationsOnConn(t.Context(), clientConn, ssdpSrv.LocalAddr().(*net.UDPAddr))
	if len(found) != 1 || found[0].Location != "http://192.168.1.1:49152/rootDesc.xml" || found[0].SourceIP != netip.MustParseAddr("127.0.0.1") {
		t.Fatalf("unexpected SSDP discovery result: %+v", found)
	}
}
