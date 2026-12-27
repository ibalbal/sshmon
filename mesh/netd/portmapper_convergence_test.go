package netd

import (
	"context"
	"encoding/binary"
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

// TestPortMapperUDPConvergenceWindowExtendsPastStepTimeout covers P0-1 & P2-1:
// PCP (450ms > 350ms stepTimeout) and NAT-PMP (480ms > 400ms stepTimeout) committing
// inside the 600ms convergence window after Close() seals MUST converge before delete
// with zero leftover router mappings.
func TestPortMapperUDPConvergenceWindowExtendsPastStepTimeout(t *testing.T) {
	t.Run("pcp_late_commit_450ms_inside_600ms_window", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu          sync.Mutex
			active      = make(map[[12]byte]bool)
			deleteCount atomic.Int32
			enterOnce   sync.Once
			handlerWG   sync.WaitGroup
		)
		enteredMap := make(chan struct{})
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				pkt := append([]byte(nil), buf[:n]...)
				handlerWG.Add(1)
				go func(p []byte, dst *net.UDPAddr) {
					defer handlerWG.Done()
					if len(p) < 60 || p[0] != 2 || p[1] != 1 {
						return
					}
					lease := binary.BigEndian.Uint32(p[4:8])
					var nonce [12]byte
					copy(nonce[:], p[24:36])
					if lease > 0 {
						enterOnce.Do(func() { close(enteredMap) })
						// Delay 450ms (past 350ms pcpStepTimeout, inside 600ms convergenceTimeout).
						time.Sleep(450 * time.Millisecond)
						mu.Lock()
						active[nonce] = true
						mu.Unlock()
						writePCPResponse(gwConn, dst, p, 0, lease, [4]byte{203, 0, 113, 101}, 54401)
						return
					}
					mu.Lock()
					delete(active, nonce)
					mu.Unlock()
					deleteCount.Add(1)
					writePCPResponse(gwConn, dst, p, 0, 0, [4]byte{}, 0)
				}(pkt, src)
			}
		}()

		pm := NewPortMapper(51880, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.80")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)

		probeDone := make(chan error, 1)
		go func() {
			_, perr := pm.ProbeAndMap(context.Background())
			probeDone <- perr
		}()
		waitBarrierOrFail(t, "PCP 450ms late commit", enteredMap, probeDone)

		pm.Close()
		waitProbeErr(t, probeDone, ErrPortMapperClosed)
		handlerWG.Wait()

		mu.Lock()
		leftover := len(active)
		mu.Unlock()
		if leftover != 0 || deleteCount.Load() != 1 {
			t.Fatalf("PCP late commit inside 600ms window leaked: leftover=%d deletes=%d", leftover, deleteCount.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("expected converged PCP delete success, got %+v", del)
		}
	})

	t.Run("natpmp_late_commit_480ms_inside_600ms_window", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = gwConn.Close() })

		var (
			mu          sync.Mutex
			active      = make(map[uint16]bool)
			deleteCount atomic.Int32
			enterOnce   sync.Once
			handlerWG   sync.WaitGroup
		)
		enteredMap := make(chan struct{})
		go func() {
			buf := make([]byte, 128)
			for {
				n, src, rerr := gwConn.ReadFromUDP(buf)
				if rerr != nil {
					return
				}
				pkt := append([]byte(nil), buf[:n]...)
				handlerWG.Add(1)
				go func(p []byte, dst *net.UDPAddr) {
					defer handlerWG.Done()
					if len(p) >= 60 && p[0] == 2 && p[1] == 1 {
						writePCPResponse(gwConn, dst, p, 1, 0, [4]byte{}, 0)
						return
					}
					if len(p) == 2 && p[0] == 0 && p[1] == 0 {
						writeNATPMPAddrResp(gwConn, dst, [4]byte{198, 51, 100, 102})
						return
					}
					if len(p) >= 12 && p[0] == 0 && p[1] == 1 {
						intPort := binary.BigEndian.Uint16(p[4:6])
						extPort := binary.BigEndian.Uint16(p[6:8])
						lease := binary.BigEndian.Uint32(p[8:12])
						if lease > 0 {
							enterOnce.Do(func() { close(enteredMap) })
							// Delay 480ms (past 400ms natPMPStepTimeout, inside 600ms convergenceTimeout).
							time.Sleep(480 * time.Millisecond)
							mu.Lock()
							active[intPort] = true
							mu.Unlock()
							writeNATPMPMapResp(gwConn, dst, 0, intPort, extPort, lease)
							return
						}
						mu.Lock()
						delete(active, intPort)
						mu.Unlock()
						deleteCount.Add(1)
						writeNATPMPMapResp(gwConn, dst, 0, intPort, 0, 0)
					}
				}(pkt, src)
			}
		}()

		pm := NewPortMapper(51881, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.81")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)

		probeDone := make(chan error, 1)
		go func() {
			_, perr := pm.ProbeAndMap(context.Background())
			probeDone <- perr
		}()
		waitBarrierOrFail(t, "NAT-PMP 480ms late commit", enteredMap, probeDone)

		pm.Close()
		waitProbeErr(t, probeDone, ErrPortMapperClosed)
		handlerWG.Wait()

		mu.Lock()
		leftover := len(active)
		mu.Unlock()
		if leftover != 0 || deleteCount.Load() != 1 {
			t.Fatalf("NAT-PMP late commit inside 600ms window leaked: leftover=%d deletes=%d", leftover, deleteCount.Load())
		}
		if del := pm.LastDeleteResult(); !del.Attempted || !del.Succeeded || del.Uncertain {
			t.Fatalf("expected converged NAT-PMP delete success, got %+v", del)
		}
	})
}

// TestPortMapperUDPMismatchedErrorIgnoredUntilCorrelatedCommitOrUncertain covers P1-2:
// Non-zero error packets with wrong internalPort/protocol are ignored so real commits
// succeed and real mappings never lose cleanup ownership.
func TestPortMapperUDPMismatchedErrorIgnoredUntilCorrelatedCommitOrUncertain(t *testing.T) {
	t.Run("pcp_ignores_wrong_port_error_and_accepts_real_commit", func(t *testing.T) {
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
				if n < 60 || buf[0] != 2 || buf[1] != 1 {
					continue
				}
				lease := binary.BigEndian.Uint32(buf[4:8])
				if lease > 0 {
					// First send stray non-zero error for wrong port 9999 -> must be ignored.
					bad := append([]byte(nil), buf[:n]...)
					binary.BigEndian.PutUint16(bad[40:42], 9999)
					writePCPResponse(gwConn, src, bad, 4, 0, [4]byte{}, 0)
					// Then send genuine correlated success.
					writePCPResponse(gwConn, src, buf[:n], 0, lease, [4]byte{203, 0, 113, 110}, 54410)
					continue
				}
				writePCPResponse(gwConn, src, buf[:n], 0, 0, [4]byte{}, 0)
			}
		}()

		pm := NewPortMapper(51882, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.82")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		t.Cleanup(pm.Close)

		m, err := pm.ProbeAndMap(t.Context())
		if err != nil || m.Protocol != "pcp" {
			t.Fatalf("expected PCP to ignore wrong-port error and accept real reply, got %+v err=%v", m, err)
		}
	})

	t.Run("natpmp_only_wrong_port_error_preserves_cleanup_and_uncertainty", func(t *testing.T) {
		gwConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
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
					writeNATPMPAddrResp(gwConn, src, [4]byte{198, 51, 100, 111})
					continue
				}
				if n >= 12 && buf[0] == 0 && buf[1] == 1 {
					intPort := binary.BigEndian.Uint16(buf[4:6])
					lease := binary.BigEndian.Uint32(buf[8:12])
					mu.Lock()
					if lease > 0 {
						active[intPort] = true
						mu.Unlock()
						// Reply with non-zero error for wrong port 9999 -> must NOT drop cleanup!
						writeNATPMPMapResp(gwConn, src, 2, 9999, 0, 0)
						continue
					}
					delete(active, intPort)
					mu.Unlock()
					writeNATPMPMapResp(gwConn, src, 0, intPort, 0, 0)
				}
			}
		}()

		pm := NewPortMapper(51883, true)
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.83")
		attachVirtualUDPGateway(pm, gwConn, nil)
		disableUPnPForTest(pm)
		t.Cleanup(pm.Close)

		if _, err := pm.ProbeAndMap(t.Context()); err == nil {
			t.Fatal("expected probe failure when only wrong-port error arrives")
		}
		mu.Lock()
		leftover := len(active)
		mu.Unlock()
		if leftover != 0 {
			t.Fatalf("expected NAT-PMP mapping cleaned up after wrong-port error, leftover=%d", leftover)
		}
		if del := pm.LastDeleteResult(); !del.Uncertain || del.Succeeded {
			t.Fatalf("expected Uncertain=true, Succeeded=false after uncorrelated error reply, got %+v", del)
		}
	})
}

// TestPortMapperParentCancelAndProbeTimeoutNeverPublishLateCommit covers P1-1.
func TestPortMapperParentCancelAndProbeTimeoutNeverPublishLateCommit(t *testing.T) {
	for _, mode := range []string{"parent_cancel", "probe_timeout"} {
		t.Run(mode, func(t *testing.T) {
			var (
				mu          sync.Mutex
				active      = make(map[uint16]bool)
				deleteCount atomic.Int32
				enterOnce   sync.Once
			)
			enteredAdd := make(chan struct{})
			releaseAdd := make(chan struct{})

			httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/rootDesc.xml":
					_, _ = io.WriteString(w, testUPnPRootDescXML)
				case "/ctl/IPConn":
					bodyBytes, _ := io.ReadAll(r.Body)
					action := r.Header.Get("SOAPACTION")
					switch {
					case strings.Contains(action, "GetExternalIPAddress"):
						_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.120"))
					case strings.Contains(action, "AddPortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						enterOnce.Do(func() { close(enteredAdd) })
						<-releaseAdd
						mu.Lock()
						active[uint16(extPort)] = true
						mu.Unlock()
						_, _ = io.WriteString(w, testUPnPAddOKXML)
					case strings.Contains(action, "DeletePortMapping"):
						extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
						mu.Lock()
						delete(active, uint16(extPort))
						mu.Unlock()
						deleteCount.Add(1)
						_, _ = io.WriteString(w, testUPnPDeleteOKXML)
					}
				}
			}))
			t.Cleanup(httpSrv.Close)

			pm := NewPortMapper(51884, true)
			pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
			pm.localIPOverride = netip.MustParseAddr("192.168.1.84")
			if mode == "probe_timeout" {
				pm.probeTimeout = 80 * time.Millisecond
			}
			disableUDPForTest(pm)
			attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
			t.Cleanup(pm.Close)

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			probeDone := make(chan error, 1)
			go func() {
				_, err := pm.ProbeAndMap(ctx)
				probeDone <- err
			}()

			waitBarrierOrFail(t, mode+" AddPortMapping", enteredAdd, probeDone)
			if mode == "parent_cancel" {
				cancel()
			}
			// Wait until probeControl is sealed (by parent cancel or probeTimeout), then let router commit!
			waitActiveProbeSealed(t, pm)
			close(releaseAdd)

			wantErr := context.Canceled
			if mode == "probe_timeout" {
				wantErr = context.DeadlineExceeded
			}
			waitProbeErr(t, probeDone, wantErr)

			if _, ok := pm.CurrentMapping(); ok {
				t.Fatalf("mode %s MUST NOT publish late-converged mapping after abort", mode)
			}
			mu.Lock()
			leftover := len(active)
			mu.Unlock()
			if leftover != 0 || deleteCount.Load() != 1 {
				t.Fatalf("mode %s failed to clean up late-converged mapping: leftover=%d deletes=%d", mode, leftover, deleteCount.Load())
			}
		})
	}
}
