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
	"syscall"
	"testing"
	"time"
)

// TestPortMapperPreSendUPnPDialAbortsImmediatelyOnClose covers #34 §2.4 (P1-5).
func TestPortMapperPreSendUPnPDialAbortsImmediatelyOnClose(t *testing.T) {
	var addHits atomic.Int32
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/rootDesc.xml" {
			_, _ = io.WriteString(w, testUPnPRootDescXML)
			return
		}
		action := r.Header.Get("SOAPACTION")
		if strings.Contains(action, "GetExternalIPAddress") {
			_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.220"))
			return
		}
		addHits.Add(1)
		_, _ = io.WriteString(w, testUPnPAddOKXML)
	}))
	t.Cleanup(httpSrv.Close)

	var (
		dialCount    atomic.Int32
		enteredAddDl = make(chan struct{})
		enterOnce    sync.Once
	)
	pm := NewPortMapper(51897, true)
	pm.convergenceTimeout = 600 * time.Millisecond
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
	disableUDPForTest(pm)
	dialFn := func(ctx context.Context, _ string, _ string) (net.Conn, error) {
		dialCtx := upnpDialContext(ctx)
		// Call #1 = GET rootDesc.xml, Call #2 = GetExternalIPAddress, Call #3 = AddPortMapping TCP dial.
		if dialCount.Add(1) == 3 {
			enterOnce.Do(func() { close(enteredAddDl) })
			<-dialCtx.Done()
			return nil, preSendDialError{err: dialCtx.Err()}
		}
		var d net.Dialer
		return d.DialContext(dialCtx, "tcp4", httpSrv.Listener.Addr().String())
	}
	pm.upnpDialFunc = dialFn
	pm.httpClient = newPortMapperHTTPClient(dialFn)
	pm.ssdpScanFunc = func(context.Context) ([]ssdpDiscovery, error) {
		return []ssdpDiscovery{{Location: "http://192.168.1.1:49152/rootDesc.xml", SourceIP: netip.MustParseAddr("192.168.1.1")}}, nil
	}

	probeDone := make(chan error, 1)
	go func() {
		_, err := pm.ProbeAndMap(context.Background())
		probeDone <- err
	}()
	waitBarrierOrFail(t, "pre-send AddPortMapping TCP dial", enteredAddDl, probeDone)

	start := time.Now()
	pm.Close()
	elapsed := time.Since(start)
	waitProbeErr(t, probeDone, ErrPortMapperClosed)

	if elapsed > 250*time.Millisecond {
		t.Fatalf("Close() waited for convergence timeout instead of aborting pre-send TCP dial immediately: %v", elapsed)
	}
	if addHits.Load() != 0 {
		t.Fatalf("sealed pre-send TCP dial must NEVER send AddPortMapping POST, got %d", addHits.Load())
	}
}

// TestPortMapperCloseSharesSingleCleanupBudgetAndPreservesPriorRoundFailure covers #34 §2.5 (P1-2).
func TestPortMapperCloseSharesSingleCleanupBudgetAndPreservesPriorRoundFailure(t *testing.T) {
	runScenario := func(t *testing.T, stallPCPDelete bool) (*PortMapper, time.Duration) {
		pcpConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = pcpConn.Close() })

		var (
			pcpRejectCreate atomic.Bool
			pcpDelEntered   = make(chan struct{})
			pcpDelOnce      sync.Once
		)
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
					pcpDelOnce.Do(func() { close(pcpDelEntered) })
					if !stallPCPDelete {
						writePCPResponse(pcpConn, src, buf[:n], 2, 0, [4]byte{}, 0)
					}
					continue
				}
				if pcpRejectCreate.Load() {
					writePCPResponse(pcpConn, src, buf[:n], 2, 0, [4]byte{}, 0)
					continue
				}
				writePCPResponse(pcpConn, src, buf[:n], 0, lease, [4]byte{203, 0, 113, 230}, 54500)
			}
		}()

		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/rootDesc.xml" {
				_, _ = io.WriteString(w, testUPnPRootDescXML)
				return
			}
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.230"))
			case strings.Contains(action, "AddPortMapping"):
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "DeletePortMapping"):
				if stallPCPDelete {
					select {
					case <-r.Context().Done():
					case <-time.After(2 * time.Second):
					}
					return
				}
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}))
		t.Cleanup(httpSrv.Close)

		pm := NewPortMapper(51898, true)
		pm.cleanupBudget = 160 * time.Millisecond
		pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
		pm.localIPOverride = netip.MustParseAddr("192.168.1.90")
		attachVirtualUDPGateway(pm, pcpConn, nil)
		attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

		if m1, err := pm.ProbeAndMap(t.Context()); err != nil || m1.Protocol != "pcp" {
			t.Fatalf("expected initial PCP mapping, got %+v err=%v", m1, err)
		}
		pcpRejectCreate.Store(true)
		if stallPCPDelete {
			probeDone := make(chan error, 1)
			go func() {
				_, perr := pm.ProbeAndMap(context.Background())
				probeDone <- perr
			}()
			waitBarrierOrFail(t, "Round 1 PCP delete", pcpDelEntered, probeDone)
			start := time.Now()
			pm.Close()
			elapsed := time.Since(start)
			<-probeDone
			return pm, elapsed
		}
		if m2, err := pm.ProbeAndMap(t.Context()); err != nil || m2.Protocol != "upnp" {
			t.Fatalf("expected UPnP switch, got %+v err=%v", m2, err)
		}
		start := time.Now()
		pm.Close()
		return pm, time.Since(start)
	}

	t.Run("single_overall_budget_across_inflight_round_and_close", func(t *testing.T) {
		pm, elapsed := runScenario(t, true)
		if elapsed > 450*time.Millisecond {
			t.Fatalf("Close() allocated a second fresh cleanup budget across rounds: took %v (budget 160ms)", elapsed)
		}
		sum := pm.LastCleanupSummary()
		var sawExhausted bool
		for _, r := range sum.Results {
			if !r.Attempted && r.Uncertain && strings.Contains(r.Err, "cleanup budget exhausted") {
				sawExhausted = true
			}
		}
		if !sawExhausted || sum.AllSucceeded {
			t.Fatalf("expected Round 2 in Close() to observe shared exhausted budget, got %+v", sum)
		}
	})

	t.Run("cumulative_failure_preserved_when_later_close_round_succeeds", func(t *testing.T) {
		pm, _ := runScenario(t, false)
		sum := pm.LastCleanupSummary()
		if !sum.Attempted || sum.AllSucceeded || sum.FailedCount != 1 || sum.LastFailure == nil || sum.LastFailure.Protocol != "pcp" {
			t.Fatalf("later clean UPnP Close() round masked earlier PCP failure: %+v", sum)
		}
		if del := pm.LastDeleteResult(); del.Succeeded || !del.Uncertain || del.Protocol != "pcp" {
			t.Fatalf("LastDeleteResult() must preserve earlier failed/uncertain PCP cleanup, got %+v", del)
		}
	})
}

type countingWriteConn struct {
	net.Conn
	writes *atomic.Int32
}

func (c *countingWriteConn) Write(b []byte) (int, error) {
	c.writes.Add(1)
	return c.Conn.Write(b)
}

// TestPortMapperPreSendHTTPSTLSHandshakeAbortsImmediatelyOnClose covers R4/R5/R6 P1-1, P1-2, P2-1/2:
//   - Stalled TLS handshake aborts immediately on seal() and closes the socket (non-timeout peer EOF);
//   - Non-Add HTTPS probe (context.Background, no caller deadline) hits independent handshake timeout;
//   - Sealing after TCP connect completes triggers preSendGateConn.Write with 0 underlying writes & 0 POSTs.
func TestPortMapperPreSendHTTPSTLSHandshakeAbortsImmediatelyOnClose(t *testing.T) {
	t.Run("stalled_tls_handshake_aborts_on_seal_and_closes_socket", func(t *testing.T) {
		rawTLSListener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		enteredTLS := make(chan struct{})
		peerReadErr := make(chan error, 1)
		var (
			tlsOnce    sync.Once
			listenerWG sync.WaitGroup
		)
		listenerWG.Add(1)
		go func() {
			defer listenerWG.Done()
			conn, aerr := rawTLSListener.Accept()
			if aerr != nil {
				return
			}
			defer conn.Close()
			buf := make([]byte, 512)
			_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
			if _, rerr := conn.Read(buf); rerr == nil {
				tlsOnce.Do(func() { close(enteredTLS) })
			}
			for {
				if _, rerr := conn.Read(buf); rerr != nil {
					peerReadErr <- rerr
					return
				}
			}
		}()
		t.Cleanup(func() { _ = rawTLSListener.Close(); listenerWG.Wait() })
		pm := NewPortMapper(51899, true)
		pm.localIPOverride = netip.MustParseAddr("192.168.1.50")
		attachVirtualUPnPRouter(pm, map[string]string{"192.168.1.1:49443": rawTLSListener.Addr().String()}, nil)

		pc := newProbeControl(context.Background(), 2*time.Second, 600*time.Millisecond)
		defer pc.cleanup()
		addCtx := withUPnPDialContext(withUPnPLocalIP(pc.createCtx, pm.localIPOverride), pc.discoveryCtx)

		type addRes struct {
			outcome mapAttemptOutcome
			err     error
		}
		resCh := make(chan addRes, 1)
		go func() {
			out, _, aerr := upnpAddPortMappingWithClient(addCtx, pm.httpClient, "https://192.168.1.1:49443/ctl/IPConn", upnpServiceTypes[1], 51899, 51899, "192.168.1.50", 1800)
			resCh <- addRes{outcome: out, err: aerr}
		}()

		waitDoneOrFail(t, "HTTPS TLS handshake entered", enteredTLS)
		start := time.Now()
		pc.seal()
		var got addRes
		select {
		case got = <-resCh:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for TLS handshake abort")
		}
		var rerr error
		select {
		case rerr = <-peerReadErr:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for server peer EOF")
		}
		elapsed := time.Since(start)
		if !errors.Is(rerr, io.EOF) && !errors.Is(rerr, syscall.ECONNRESET) {
			t.Fatalf("expected immediate peer io.EOF or ECONNRESET, got: %v", rerr)
		}
		if elapsed > 250*time.Millisecond {
			t.Fatalf("TLS handshake abort + peer EOF took too long: %v", elapsed)
		}
		if got.outcome != mapOutcomeRejected {
			t.Fatalf("pre-send TLS handshake cancel must return mapOutcomeRejected, got outcome=%v err=%v", got.outcome, got.err)
		}
	})

	t.Run("non_add_https_probe_stalled_handshake_hits_independent_timeout", func(t *testing.T) {
		rawTLSListener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		peerReadErr := make(chan error, 1)
		var listenerWG sync.WaitGroup
		listenerWG.Add(1)
		go func() {
			defer listenerWG.Done()
			conn, aerr := rawTLSListener.Accept()
			if aerr != nil {
				return
			}
			defer conn.Close()
			buf := make([]byte, 512)
			_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
			for {
				if _, rerr := conn.Read(buf); rerr != nil {
					peerReadErr <- rerr
					return
				}
			}
		}()
		t.Cleanup(func() { _ = rawTLSListener.Close(); listenerWG.Wait() })
		baseDial := func(ctx context.Context, _ string, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "tcp4", rawTLSListener.Addr().String())
		}
		client := &http.Client{
			Transport: &http.Transport{
				Proxy:             nil,
				DisableKeepAlives: true,
				DialTLSContext:    wrapPreSendTLSDialWithTimeout(baseDial, 80*time.Millisecond),
			},
		}
		req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, "https://192.168.1.1:49443/rootDesc.xml", nil)
		if err != nil {
			t.Fatal(err)
		}
		start := time.Now()
		_, doErr := client.Do(req)
		var rerr error
		select {
		case rerr = <-peerReadErr:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for stalled HTTPS probe peer EOF")
		}
		elapsed := time.Since(start)
		if !errors.Is(rerr, io.EOF) && !errors.Is(rerr, syscall.ECONNRESET) {
			t.Fatalf("expected peer io.EOF or ECONNRESET on handshake timeout, got: %v", rerr)
		}
		if doErr == nil || !errors.Is(doErr, context.DeadlineExceeded) {
			t.Fatalf("expected independent TLS handshake DeadlineExceeded, got %v", doErr)
		}
		if elapsed > 400*time.Millisecond {
			t.Fatalf("independent TLS handshake timeout (80ms) + peer EOF took too long: %v", elapsed)
		}
	})

	t.Run("post_connect_pre_write_seal_aborts_before_sending_http_post", func(t *testing.T) {
		var postHits, dialSucceeded, underlyingWrites atomic.Int32
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			postHits.Add(1)
			_, _ = io.WriteString(w, testUPnPAddOKXML)
		}))
		t.Cleanup(httpSrv.Close)

		pc := newProbeControl(context.Background(), 2*time.Second, 600*time.Millisecond)
		defer pc.cleanup()

		baseDial := func(ctx context.Context, _ string, _ string) (net.Conn, error) {
			var d net.Dialer
			conn, derr := d.DialContext(upnpDialContext(ctx), "tcp4", httpSrv.Listener.Addr().String())
			if derr != nil {
				return nil, derr
			}
			dialSucceeded.Add(1)
			pc.seal()
			return &countingWriteConn{Conn: conn, writes: &underlyingWrites}, nil
		}
		client := newPortMapperHTTPClient(baseDial)
		addCtx := withUPnPDialContext(withUPnPLocalIP(pc.createCtx, netip.MustParseAddr("192.168.1.50")), pc.discoveryCtx)

		out, _, err := upnpAddPortMappingWithClient(addCtx, client, "http://192.168.1.1:49152/ctl/IPConn", upnpServiceTypes[1], 51899, 51899, "192.168.1.50", 1800)
		var preErr preSendDialError
		if out != mapOutcomeRejected || !errors.Is(err, context.Canceled) || !errors.As(err, &preErr) {
			t.Fatalf("expected preSendGateConn.Write preSendDialError(context.Canceled) -> mapOutcomeRejected, got out=%v err=%v", out, err)
		}
		if dialSucceeded.Load() != 1 || underlyingWrites.Load() != 0 || postHits.Load() != 0 {
			t.Fatalf("expected dialSucceeded=1, underlyingWrites=0, postHits=0; got %d/%d/%d",
				dialSucceeded.Load(), underlyingWrites.Load(), postHits.Load())
		}
		// Directly invoke preSendGateConn.Write on sealed dialCtx to prove Write itself gates pre-send bytes.
		p1, p2 := net.Pipe()
		defer p1.Close()
		defer p2.Close()
		_ = p1.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
		var directWrites atomic.Int32
		gate := &preSendGateConn{Conn: &countingWriteConn{Conn: p1, writes: &directWrites}, dialCtx: pc.discoveryCtx}
		if _, werr := gate.Write([]byte("POST /")); !errors.Is(werr, context.Canceled) || !errors.As(werr, &preErr) || directWrites.Load() != 0 {
			t.Fatalf("expected direct preSendGateConn.Write preSendDialError(context.Canceled) with 0 writes, got err=%v writes=%d", werr, directWrites.Load())
		}
	})
}

// TestPortMapperAbortedRenewalPreservesNewestLocalIPForSubsequentClose covers R4 P0-2:
// Old mapping bound to vanished localIP A; DHCP switches to B; parent ctx cancels during
// renewal Add which commits in convergence window; later Close() MUST clean up via B!
func TestPortMapperAbortedRenewalPreservesNewestLocalIPForSubsequentClose(t *testing.T) {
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
			_, _ = io.WriteString(w, testUPnPRootDescXMLWith("uuid:p0-2-dhcp-router", "/ctl/IPConn"))
			return
		}
		bodyBytes, _ := io.ReadAll(r.Body)
		action := r.Header.Get("SOAPACTION")
		switch {
		case strings.Contains(action, "GetExternalIPAddress"):
			_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.241"))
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
	pm := NewPortMapper(51900, true)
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
	blockRenew.Store(true)
	pm.mu.Lock()
	pm.localIPOverride = newIP
	pm.mu.Unlock()

	renCtx, cancelRen := context.WithCancel(context.Background())
	renDone := make(chan error, 1)
	go func() {
		_, rerr := pm.ProbeAndMap(renCtx)
		renDone <- rerr
	}()
	waitBarrierOrFail(t, "aborted renewal AddPortMapping", enteredAdd, renDone)
	cancelRen()
	waitActiveProbeSealed(t, pm)
	close(releaseAdd)
	waitProbeErr(t, renDone, context.Canceled)

	// Later Close() MUST use refreshed reachable localIP B (192.168.1.99), NOT vanished A!
	pm.Close()
	mu.Lock()
	leftover := len(active)
	mu.Unlock()
	if leftover != 0 || !pm.LastDeleteResult().Succeeded {
		t.Fatalf("aborted same-slot renewal lost newest reachable localIP metadata: leftover=%d del=%+v", leftover, pm.LastDeleteResult())
	}
}
