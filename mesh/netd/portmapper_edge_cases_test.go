package netd

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestPortMapperUPnPOwnershipEdgeCasesAndThreeRequestSingleConnReuse covers R4 P0-1, P1-1, P2-1:
//   - 714 after hijack EOF settles with Uncertain=false, 0 deletes;
//   - other LAN client after convergence timeout settles with Uncertain=false, 0 deletes;
//   - same localIP with different NewInternalPort does NOT delete, settles Uncertain=false;
//   - malformed GetSpecificPortMappingEntry skips blind delete and reports Uncertain=true;
//   - serviceType-only mismatch aborts delete with 0 DeletePortMapping calls;
//   - 3-request single TCP connection reuse (GET rootDesc -> GetSpecific -> DeletePortMapping);
//   - trailing non-whitespace garbage after </Envelope> is rejected as unconfirmed.
func TestPortMapperUPnPOwnershipEdgeCasesAndThreeRequestSingleConnReuse(t *testing.T) {
	t.Run("eof_then_714_settles_uncertain_false_no_delete", func(t *testing.T) {
		var deleteCalls atomic.Int32
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.243"))
			case strings.Contains(action, "AddPortMapping"):
				if hj, ok := w.(http.Hijacker); ok {
					if conn, _, err := hj.Hijack(); err == nil {
						_ = conn.Close()
						return
					}
				}
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(714, "NoSuchEntryInArray"))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51902, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("expected EOF probe failure")
		}
		if deleteCalls.Load() != 0 {
			t.Fatalf("expected 0 deletes on 714 after EOF, got %d", deleteCalls.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("#34 §1 requires 714 after EOF to settle Uncertain=false, Succeeded=true: got %+v", del)
		}
	})

	t.Run("timeout_then_other_client_settles_uncertain_false_no_delete", func(t *testing.T) {
		var (
			deleteCalls atomic.Int32
			enterOnce   sync.Once
			enteredAdd  = make(chan struct{})
			releaseAdd  = make(chan struct{})
			handlerWG   sync.WaitGroup
		)
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			handlerWG.Add(1)
			defer handlerWG.Done()
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.244"))
			case strings.Contains(action, "AddPortMapping"):
				enterOnce.Do(func() { close(enteredAdd) })
				<-releaseAdd
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				_, _ = io.WriteString(w, testUPnPGetSpecificOKXML("192.168.1.201", 9001))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(func() {
			select {
			case <-releaseAdd:
			default:
				close(releaseAdd)
			}
			handlerWG.Wait()
			httpSrv.Close()
		})

		pm := NewPortMapper(51903, true)
		pm.convergenceTimeout = 60 * time.Millisecond
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

		probeDone := make(chan error, 1)
		go func() {
			_, err := pm.ProbeAndMap(context.Background())
			probeDone <- err
		}()
		waitBarrierOrFail(t, "timeout other-client AddPortMapping", enteredAdd, probeDone)
		pm.Close()
		close(releaseAdd)
		waitProbeErr(t, probeDone, ErrPortMapperClosed)

		if deleteCalls.Load() != 0 {
			t.Fatalf("expected 0 deletes when other client owns port after timeout, got %d", deleteCalls.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("#34 §1 requires other-client ownership after timeout to settle Uncertain=false: got %+v", del)
		}
	})

	t.Run("same_local_ip_different_internal_port_and_malformed_get_specific", func(t *testing.T) {
		for _, tc := range []struct {
			name          string
			getSpecBody   string
			wantSucceeded bool
			wantUncertain bool
		}{
			{
				name:          "same_ip_different_internal_port_no_delete_settled",
				getSpecBody:   testUPnPGetSpecificOKXML("192.168.1.50", 9999),
				wantSucceeded: true,
				wantUncertain: false,
			},
			{
				name:          "malformed_get_specific_no_blind_delete_uncertain",
				getSpecBody:   `<not-valid-soap/>`,
				wantSucceeded: false,
				wantUncertain: true,
			},
		} {
			t.Run(tc.name, func(t *testing.T) {
				var deleteCalls atomic.Int32
				httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Path == "/rootDesc.xml" {
						_, _ = io.WriteString(w, testUPnPRootDescXML)
						return
					}
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.245"))
					case strings.Contains(action, "AddPortMapping"):
						w.WriteHeader(http.StatusInternalServerError)
					case strings.Contains(action, "GetSpecificPortMappingEntry"):
						_, _ = io.WriteString(w, tc.getSpecBody)
					case strings.Contains(action, "DeletePortMapping"):
						deleteCalls.Add(1)
						_, _ = io.WriteString(w, testUPnPDeleteOKXML)
					}
				}))
				t.Cleanup(httpSrv.Close)

				pm := NewPortMapper(51904, true)
				pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
				pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
				disableUDPForTest(pm)
				attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
				t.Cleanup(pm.Close)

				if _, err := pm.ProbeAndMap(t.Context()); err == nil {
					t.Fatal("expected probe failure")
				}
				if deleteCalls.Load() != 0 {
					t.Fatalf("expected 0 DeletePortMapping calls, got %d", deleteCalls.Load())
				}
				del := pm.LastDeleteResult()
				if del.Succeeded != tc.wantSucceeded || del.Uncertain != tc.wantUncertain {
					t.Fatalf("got Succeeded=%v Uncertain=%v, want %v/%v (%+v)",
						del.Succeeded, del.Uncertain, tc.wantSucceeded, tc.wantUncertain, del)
				}
			})
		}
	})

	t.Run("service_type_only_mismatch_aborts_delete", func(t *testing.T) {
		var (
			svcVer      atomic.Value
			deleteCalls atomic.Int32
		)
		svcVer.Store("urn:schemas-upnp-org:service:WANIPConnection:1")
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, `<?xml version="1.0"?><root><device><UDN>uuid:svc-mismatch</UDN><serviceList><service><serviceType>`+svcVer.Load().(string)+`</serviceType><controlURL>/ctl/IPConn</controlURL></service></serviceList></device></root>`)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.246"))
			case strings.Contains(action, "AddPortMapping"):
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51905, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

		if _, err := pm.ProbeAndMap(t.Context()); err != nil {
			t.Fatal(err)
		}
		// Keep identical UDN and identical /ctl/IPConn, change ONLY serviceType to :2.
		svcVer.Store("urn:schemas-upnp-org:service:WANIPConnection:2")
		pm.Close()

		if deleteCalls.Load() != 0 {
			t.Fatalf("serviceType-only mismatch must abort before DeletePortMapping, got %d", deleteCalls.Load())
		}
		if del := pm.LastDeleteResult(); del.Succeeded || !del.Uncertain || !strings.Contains(del.Err, "identity mismatch") {
			t.Fatalf("expected serviceType mismatch failure with Uncertain=true, got %+v", del)
		}
	})

	t.Run("three_request_single_conn_reuse_and_trailing_garbage_unconfirmed", func(t *testing.T) {
		var (
			mu           sync.Mutex
			teardownOn   atomic.Bool
			addrs        = make(map[string]int)
			getSpecCalls atomic.Int32
			deleteCalls  atomic.Int32
		)
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if teardownOn.Load() {
				mu.Lock()
				addrs[r.RemoteAddr]++
				mu.Unlock()
			}
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.247"))
			case strings.Contains(action, "AddPortMapping"):
				teardownOn.Store(true)
				// Valid Envelope followed by trailing non-whitespace garbage -> MUST NOT be confirmed!
				_, _ = io.WriteString(w, testUPnPAddOKXML+"TRAILING_GARBAGE")
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				getSpecCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPGetSpecificOKXML("192.168.1.50", 51906))
			case strings.Contains(action, "DeletePortMapping"):
				deleteCalls.Add(1)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51906, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		disableUDPForTest(pm)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("trailing garbage after </Envelope> must NOT be confirmed")
		}
		if getSpecCalls.Load() != 1 || deleteCalls.Load() != 1 {
			t.Fatalf("expected unconfirmed trailing-garbage create to run GetSpecific then Delete: getSpec=%d del=%d",
				getSpecCalls.Load(), deleteCalls.Load())
		}
		mu.Lock()
		distinctConns := len(addrs)
		totalReqs := 0
		for _, n := range addrs {
			totalReqs += n
		}
		mu.Unlock()
		if totalReqs != 3 || distinctConns != 1 {
			t.Fatalf("expected GET rootDesc + GetSpecific + DeletePortMapping to reuse 1 TCP connection: reqs=%d conns=%d",
				totalReqs, distinctConns)
		}
	})
}

// TestPortMapperHTTP300WithSOAPFaultTreatedAsUnconfirmed covers R4 P1-3.
func TestPortMapperHTTP300WithSOAPFaultTreatedAsUnconfirmed(t *testing.T) {
	var getSpecificCalls, deleteCalls atomic.Int32
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/rootDesc.xml" {
			_, _ = io.WriteString(w, testUPnPRootDescXML)
			return
		}
		action := r.Header.Get("SOAPACTION")
		switch {
		case strings.Contains(action, "GetExternalIPAddress"):
			_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.242"))
		case strings.Contains(action, "AddPortMapping"):
			w.WriteHeader(http.StatusMultipleChoices)
			_, _ = io.WriteString(w, testUPnPFaultXML(725, "OnlyPermanentLeasesSupported"))
		case strings.Contains(action, "GetSpecificPortMappingEntry"):
			getSpecificCalls.Add(1)
			_, _ = io.WriteString(w, testUPnPGetSpecificOKXML("192.168.1.50", 51901))
		case strings.Contains(action, "DeletePortMapping"):
			deleteCalls.Add(1)
			_, _ = io.WriteString(w, testUPnPDeleteOKXML)
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51901, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
	t.Cleanup(pm.Close)

	if _, err := pm.ProbeAndMap(t.Context()); err == nil {
		t.Fatal("expected HTTP 300 probe to fail")
	}
	if getSpecificCalls.Load() != 1 || deleteCalls.Load() != 1 {
		t.Fatalf("HTTP 300 with SOAP Fault must be classified unconfirmed and verified via GetSpecific: getSpecific=%d deletes=%d",
			getSpecificCalls.Load(), deleteCalls.Load())
	}
}
