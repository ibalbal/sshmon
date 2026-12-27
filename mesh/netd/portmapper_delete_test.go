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

// TestPortMapperCleanupOwnershipAcrossTimeoutMalformedZeroLeaseAndFallback covers P0-1, P0-2, P1-6:
// - PCP timeout + NAT-PMP fallback cleans delayed PCP & flags unconverged uncertainty;
// - PCP/NAT-PMP zero-lease cleaned up + preserved in LastProbeRejections;
// - Malformed PCP reply preserves unconverged=true;
// - UPnP post-commit EOF, HTTP 302 redirect, and HTTP 500 empty body all retain cleanup ownership.
func TestPortMapperCleanupOwnershipAcrossTimeoutMalformedZeroLeaseAndFallback(t *testing.T) {
	t.Run("pcp_timeout_then_natpmp_fallback_cleans_up_delayed_pcp", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu         sync.Mutex
			pcpActive  = make(map[[12]byte]bool)
			natActive  = make(map[uint16]bool)
			pcpDeletes atomic.Int32
		)
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 {
					lease := binary.BigEndian.Uint32(buf[4:8])
					var nonce [12]byte
					copy(nonce[:], buf[24:36])
					if lease > 0 {
						mu.Lock()
						pcpActive[nonce] = true
						mu.Unlock()
						continue
					}
					mu.Lock()
					delete(pcpActive, nonce)
					mu.Unlock()
					pcpDeletes.Add(1)
					writePCPResponse(gwConn, src, buf[:n], 0, 0, [4]byte{}, 0)
				} else if n == 2 && buf[0] == 0 && buf[1] == 0 {
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 12})
				} else if n >= 12 && buf[0] == 0 && buf[1] == 1 {
					intPort := binary.BigEndian.Uint16(buf[4:6])
					extPort := binary.BigEndian.Uint16(buf[6:8])
					lease := binary.BigEndian.Uint32(buf[8:12])
					mu.Lock()
					if lease == 0 {
						delete(natActive, intPort)
					} else {
						natActive[intPort] = true
					}
					mu.Unlock()
					writeNATPMPMapResp(gwConn, src, 0, intPort, extPort, lease)
				}
			}
		}()

		pm := NewPortMapper(51830, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.60")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)

		m, err := pm.ProbeAndMap(t.Context())
		if err != nil || m.Protocol != "natpmp" {
			t.Fatalf("expected NAT-PMP fallback success, got %+v err=%v", m, err)
		}
		mu.Lock()
		pcpRem := len(pcpActive)
		natRem := len(natActive)
		mu.Unlock()
		if pcpRem != 0 || pcpDeletes.Load() != 1 || natRem != 1 {
			t.Fatalf("expected timed-out PCP cleaned up while NAT-PMP stays active: pcpRem=%d pcpDel=%d natRem=%d",
				pcpRem, pcpDeletes.Load(), natRem)
		}
		if del := pm.LastDeleteResult(); !del.Uncertain || del.Succeeded || del.Protocol != "pcp" {
			t.Fatalf("expected unconverged PCP cleanup to report Uncertain=true, Succeeded=false, got %+v", del)
		}

		pm.Close()
		mu.Lock()
		pcpRem, natRem = len(pcpActive), len(natActive)
		mu.Unlock()
		if pcpRem != 0 || natRem != 0 {
			t.Fatalf("expected 0 leftovers after Close(), got pcp=%d natpmp=%d", pcpRem, natRem)
		}
	})

	t.Run("pcp_zero_lease_cleans_up_and_preserves_rejection_across_natpmp_fallback", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu         sync.Mutex
			pcpActive  = make(map[[12]byte]bool)
			pcpDeletes atomic.Int32
		)
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 {
					lease := binary.BigEndian.Uint32(buf[4:8])
					var nonce [12]byte
					copy(nonce[:], buf[24:36])
					if lease > 0 {
						mu.Lock()
						pcpActive[nonce] = true
						mu.Unlock()
						writePCPResponse(gwConn, src, buf[:n], 0, 0, [4]byte{203, 0, 113, 10}, 54321)
						continue
					}
					mu.Lock()
					delete(pcpActive, nonce)
					mu.Unlock()
					pcpDeletes.Add(1)
					writePCPResponse(gwConn, src, buf[:n], 0, 0, [4]byte{}, 0)
					continue
				}
				if n == 2 && buf[0] == 0 && buf[1] == 0 {
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 13})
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

		pm := NewPortMapper(51831, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.61")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		t.Cleanup(pm.Close)

		m, err := pm.ProbeAndMap(t.Context())
		if err != nil || m.Protocol != "natpmp" {
			t.Fatalf("expected finite NAT-PMP fallback after PCP zero-lease, got %+v err=%v", m, err)
		}
		mu.Lock()
		pcpRem := len(pcpActive)
		mu.Unlock()
		if pcpRem != 0 || pcpDeletes.Load() != 1 {
			t.Fatalf("expected PCP zero-lease mapping cleaned up, got active=%d deletes=%d", pcpRem, pcpDeletes.Load())
		}
		rejs := pm.LastProbeRejections()
		if len(rejs) == 0 || rejs[0].Protocol != "pcp" || !rejs[0].PermanentLeaseErr {
			t.Fatalf("expected PCP zero-lease rejection preserved in LastProbeRejections, got %+v", rejs)
		}
	})

	t.Run("natpmp_zero_lease_and_malformed_pcp_cleaned_up_with_uncertainty_preserved", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu        sync.Mutex
			pcpActive = make(map[[12]byte]bool)
			natActive = make(map[uint16]bool)
		)
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n >= 60 && buf[0] == 2 && buf[1] == 1 {
					lease := binary.BigEndian.Uint32(buf[4:8])
					var nonce [12]byte
					copy(nonce[:], buf[24:36])
					mu.Lock()
					if lease > 0 {
						pcpActive[nonce] = true
						mu.Unlock()
						_, _ = gwConn.WriteToUDP([]byte{2, 0x81, 0, 0}, src)
					} else {
						delete(pcpActive, nonce)
						mu.Unlock()
						writePCPResponse(gwConn, src, buf[:n], 0, 0, [4]byte{}, 0)
					}
				} else if n == 2 && buf[0] == 0 && buf[1] == 0 {
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 14})
				} else if n >= 12 && buf[0] == 0 && buf[1] == 1 {
					intPort := binary.BigEndian.Uint16(buf[4:6])
					extPort := binary.BigEndian.Uint16(buf[6:8])
					lease := binary.BigEndian.Uint32(buf[8:12])
					mu.Lock()
					if lease > 0 {
						natActive[intPort] = true
						mu.Unlock()
						writeNATPMPMapResp(gwConn, src, 0, intPort, extPort, 0)
					} else {
						delete(natActive, intPort)
						mu.Unlock()
						writeNATPMPMapResp(gwConn, src, 0, intPort, 0, 0)
					}
				}
			}
		}()

		pm := NewPortMapper(51832, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.62")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		t.Cleanup(pm.Close)

		_, err = pm.ProbeAndMap(t.Context())
		if !errors.Is(err, ErrPermanentLeaseRejected) {
			t.Fatalf("expected ErrPermanentLeaseRejected, got %v", err)
		}
		mu.Lock()
		pcpRem, natRem := len(pcpActive), len(natActive)
		mu.Unlock()
		if pcpRem != 0 || natRem != 0 {
			t.Fatalf("expected 0 leftover PCP & NAT-PMP mappings, got pcp=%d natpmp=%d", pcpRem, natRem)
		}
		// Malformed PCP response MUST stay unconverged (Uncertain=true, Succeeded=false).
		sum := pm.LastCleanupSummary()
		if sum.AllSucceeded || sum.UncertainCount < 1 {
			t.Fatalf("expected malformed PCP cleanup to preserve Uncertain=true, got %+v", sum)
		}
	})

	t.Run("upnp_post_commit_eof_redirect_and_empty_500_all_cleaned_up", func(t *testing.T) {
		for _, mode := range []string{"hijack_eof", "http_302_redirect", "http_500_empty"} {
			t.Run(mode, func(t *testing.T) {
				var mu sync.Mutex
				active := make(map[uint16]bool)
				var evilHits atomic.Int32
				evilSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					evilHits.Add(1)
					w.WriteHeader(http.StatusOK)
				}))
				t.Cleanup(evilSrv.Close)
				httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Path == "/rootDesc.xml" {
						_, _ = io.WriteString(w, testUPnPRootDescXML)
						return
					}
					bodyBytes, _ := io.ReadAll(r.Body)
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.15"))
					case strings.Contains(action, "AddPortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						active[uint16(extPort)] = true
						mu.Unlock()
						switch mode {
						case "hijack_eof":
							if hj, ok := w.(http.Hijacker); ok {
								if conn, _, err := hj.Hijack(); err == nil {
									_ = conn.Close()
									return
								}
							}
						case "http_302_redirect":
							http.Redirect(w, r, "http://192.168.1.2:49152/evil", http.StatusFound)
						case "http_500_empty":
							w.WriteHeader(http.StatusInternalServerError)
						}
					case strings.Contains(action, "GetSpecificPortMappingEntry"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						present := active[uint16(extPort)]
						mu.Unlock()
						if present {
							_, _ = io.WriteString(w, testUPnPGetSpecificOKXML("192.168.1.63", uint16(extPort)))
						} else {
							w.WriteHeader(http.StatusInternalServerError)
							_, _ = io.WriteString(w, testUPnPFaultXML(714, "NoSuchEntryInArray"))
						}
					case strings.Contains(action, "DeletePortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						delete(active, uint16(extPort))
						mu.Unlock()
						_, _ = io.WriteString(w, testUPnPDeleteOKXML)
					}
				}))
				t.Cleanup(httpSrv.Close)

				pm := NewPortMapper(51833, true)
				pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
				pm.localIPOverride = netip.MustParseAddr("192.168.1.63")
				disableUDPForTest(pm)
				attachVirtualUPnPRouter(pm,
					map[string]string{
						"192.168.1.1:49152": httpSrv.Listener.Addr().String(),
						"192.168.1.2:49152": evilSrv.Listener.Addr().String(),
					},
					[]ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}},
				)
				t.Cleanup(pm.Close)

				if _, err := pm.ProbeAndMap(t.Context()); err == nil {
					t.Fatalf("expected %s probe to fail", mode)
				}
				mu.Lock()
				leftover := len(active)
				mu.Unlock()
				if leftover != 0 || evilHits.Load() != 0 {
					t.Fatalf("mode %s leftover=%d evilHits=%d", mode, leftover, evilHits.Load())
				}
			})
		}
	})
}

func TestPortMapperObservableDeleteFailureAndDualCleanupSummary(t *testing.T) {
	t.Run("upnp_delete_http_200_soap_fault_empty_and_wrong_action", func(t *testing.T) {
		for _, tc := range []struct {
			name    string
			delBody string
			wantSub string
		}{
			{"http_200_fault_501", testUPnPFaultXML(501, "ActionFailed"), "501"},
			{"http_200_empty", "", "empty upnp soap response"},
			{"http_200_wrong_action", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:AddPortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>`, "unexpected soap Body element"},
			{"http_200_wrong_namespace", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:DeletePortMappingResponse xmlns:u="urn:evil:service:1"/></s:Body></s:Envelope>`, "unexpected soap Body element"},
			{"http_200_nested_child_in_delete_response", `<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:DeletePortMappingResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><u:AddPortMappingResponse/></u:DeletePortMappingResponse></s:Body></s:Envelope>`, "unexpected child element"},
		} {
			t.Run(tc.name, func(t *testing.T) {
				httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Path == "/rootDesc.xml" {
						_, _ = io.WriteString(w, testUPnPRootDescXML)
						return
					}
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.66"))
					case strings.Contains(action, "AddPortMapping"):
						_, _ = io.WriteString(w, testUPnPAddOKXML)
					case strings.Contains(action, "DeletePortMapping"):
						_, _ = io.WriteString(w, tc.delBody)
					}
				}))
				t.Cleanup(httpSrv.Close)

				pm := NewPortMapper(51850, true)
				pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
				pm.localIPOverride = netip.MustParseAddr("192.168.1.80")
				disableUDPForTest(pm)
				attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

				if _, err := pm.ProbeAndMap(t.Context()); err != nil {
					t.Fatalf("ProbeAndMap failed: %v", err)
				}
				pm.Close()
				delRes := pm.LastDeleteResult()
				if !delRes.Attempted || delRes.Succeeded || !delRes.Uncertain || !strings.Contains(delRes.Err, tc.wantSub) {
					t.Fatalf("expected observable uncertain UPnP delete failure containing %q, got %+v", tc.wantSub, delRes)
				}
			})
		}
	})

	t.Run("dual_cleanup_executes_pcp_fail_before_upnp_succeed_and_preserves_failure", func(t *testing.T) {
		pcpConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = pcpConn.Close() })

		var (
			pcpRejectCreate atomic.Bool
			orderMu         sync.Mutex
			deleteOrder     []string
		)
		recordDelete := func(proto string) {
			orderMu.Lock()
			deleteOrder = append(deleteOrder, proto)
			orderMu.Unlock()
		}
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := pcpConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				if n < 60 || buf[0] != 2 || buf[1] != 1 {
					continue
				}
				lease := binary.BigEndian.Uint32(buf[4:8])
				if lease == 0 {
					recordDelete("pcp")
					writePCPResponse(pcpConn, src, buf[:n], 2, 0, [4]byte{}, 0)
				} else if pcpRejectCreate.Load() {
					writePCPResponse(pcpConn, src, buf[:n], 2, 0, [4]byte{}, 0)
				} else {
					writePCPResponse(pcpConn, src, buf[:n], 0, lease, [4]byte{203, 0, 113, 40}, 54340)
				}
			}
		}()

		enteredAdd := make(chan struct{})
		releaseAdd := make(chan struct{})
		var enterOnce sync.Once
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.40"))
			case strings.Contains(action, "AddPortMapping"):
				enterOnce.Do(func() { close(enteredAdd) })
				<-releaseAdd
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				recordDelete("upnp")
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51862, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.92")
		attachVirtualUDPGateway(pm, pcpConn, nil)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

		if m1, err := pm.ProbeAndMap(t.Context()); err != nil || m1.Protocol != "pcp" {
			t.Fatalf("expected initial PCP mapping, got %+v err=%v", m1, err)
		}

		pcpRejectCreate.Store(true)
		probeDone := make(chan error, 1)
		go func() {
			_, perr := pm.ProbeAndMap(context.Background())
			probeDone <- perr
		}()
		waitBarrierOrFail(t, "dual cleanup UPnP", enteredAdd, probeDone)

		closeDone := make(chan struct{})
		go func() {
			pm.Close()
			close(closeDone)
		}()
		waitDoneOrFail(t, "Close committed closedCh", pm.closedCh)
		waitActiveProbeSealed(t, pm)
		close(releaseAdd)
		waitDoneOrFail(t, "Close() dual cleanup", closeDone)
		waitProbeErr(t, probeDone, ErrPortMapperClosed)

		orderMu.Lock()
		gotOrder := append([]string(nil), deleteOrder...)
		orderMu.Unlock()
		if len(gotOrder) != 2 || gotOrder[0] != "pcp" || gotOrder[1] != "upnp" {
			t.Fatalf("expected exact cleanup order [pcp, upnp] so PCP failure precedes UPnP success, got %v", gotOrder)
		}
		sum := pm.LastCleanupSummary()
		if !sum.Attempted || sum.AllSucceeded || len(sum.Results) != 2 || sum.Results[0].Protocol != "pcp" || sum.Results[0].Succeeded || sum.Results[1].Protocol != "upnp" || !sum.Results[1].Succeeded || sum.FailedCount != 1 || sum.LastFailure == nil || sum.LastFailure.Protocol != "pcp" {
			t.Fatalf("expected dual cleanup summary to preserve earlier PCP failure after later UPnP success, got %+v", sum)
		}
		if del := pm.LastDeleteResult(); del.Succeeded || del.Protocol != "pcp" {
			t.Fatalf("LastDeleteResult() must preserve earlier failed PCP delete despite later UPnP success, got %+v", del)
		}
	})
}
