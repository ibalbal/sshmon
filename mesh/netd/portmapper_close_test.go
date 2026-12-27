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

// TestPortMapperCloseOutOfOrderUPnPRouterConvergesBeforeDelete proves Close() waits for
// an in-flight AddPortMapping to converge before sending DeletePortMapping on an unlocked router.
func TestPortMapperCloseOutOfOrderUPnPRouterConvergesBeforeDelete(t *testing.T) {
	var (
		mu             sync.Mutex
		activeMappings = make(map[uint16]bool)
		deleteCount    atomic.Int32
		postCloseReqs  atomic.Int32
		closedPhase    atomic.Bool
		enterOnce      sync.Once
		handlerWG      sync.WaitGroup
	)
	enteredAdd := make(chan struct{})
	releaseAdd := make(chan struct{})

	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlerWG.Add(1)
		defer handlerWG.Done()
		if closedPhase.Load() {
			postCloseReqs.Add(1)
		}
		switch r.URL.Path {
		case "/rootDesc.xml":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("203.0.113.55"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				enterOnce.Do(func() { close(enteredAdd) })
				<-releaseAdd
				mu.Lock()
				activeMappings[uint16(extPort)] = true
				mu.Unlock()
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(401, "InvalidAction"))
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				mu.Lock()
				delete(activeMappings, uint16(extPort))
				mu.Unlock()
				deleteCount.Add(1)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51840, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.70")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

	probeDone := make(chan error, 1)
	go func() {
		_, err := pm.ProbeAndMap(context.Background())
		probeDone <- err
	}()

	waitBarrierOrFail(t, "UPnP AddPortMapping", enteredAdd, probeDone)

	closeDone := make(chan struct{})
	go func() {
		pm.Close()
		close(closeDone)
	}()

	waitDoneOrFail(t, "Close committed closedCh", pm.closedCh)
	waitActiveProbeSealed(t, pm)
	assertNotDone(t, "Close() convergence wait", closeDone)
	if deleteCount.Load() != 0 {
		t.Fatalf("DeletePortMapping must not outrun in-flight AddPortMapping during convergence window, got %d", deleteCount.Load())
	}

	close(releaseAdd)
	waitDoneOrFail(t, "Close()", closeDone)
	waitProbeErr(t, probeDone, ErrPortMapperClosed)
	handlerWG.Wait()

	mu.Lock()
	leftover := len(activeMappings)
	mu.Unlock()
	if leftover != 0 || deleteCount.Load() != 1 {
		t.Fatalf("expected 0 leftover UPnP mappings and 1 delete after convergence, got leftover=%d deletes=%d", leftover, deleteCount.Load())
	}
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("CurrentMapping() returned true after Close()")
	}
	st := pm.Status()
	if !st.Closed || st.Enabled || st.State != "disabled" || st.Mapping != nil {
		t.Fatalf("unexpected status after Close(): %+v", st)
	}
	if !st.LastDelete.Attempted || !st.LastDelete.Succeeded || st.LastDelete.Uncertain || st.LastDelete.Protocol != "upnp" {
		t.Fatalf("expected converged successful UPnP LastDelete, got %+v", st.LastDelete)
	}

	closedPhase.Store(true)
	pm.SetEnabled(true)
	if pm.IsEnabled() {
		t.Fatal("SetEnabled(true) must remain sealed after Close()")
	}
	pm.storeMapping(&PortMapping{Protocol: "upnp", ExternalAddr: netip.MustParseAddrPort("203.0.113.55:51840"), IsGlobalIP: true}, "")
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("storeMapping must not populate a closed PortMapper")
	}
	if _, err := pm.ProbeAndMap(context.Background()); !errors.Is(err, ErrPortMapperClosed) {
		t.Fatalf("expected ErrPortMapperClosed after Close(), got %v", err)
	}
	if postCloseReqs.Load() != 0 {
		t.Fatalf("expected 0 router requests after Close(), got %d", postCloseReqs.Load())
	}
}

// TestPortMapperCloseUnconvergedCreateReportsUncertain proves that if an out-of-order
// router stalls past the bounded convergence timeout, Close() finishes boundedly and
// explicitly marks the teardown outcome Uncertain (Succeeded=false).
func TestPortMapperCloseUnconvergedCreateReportsUncertain(t *testing.T) {
	var (
		mu          sync.Mutex
		active      = make(map[uint16]bool)
		deleteCount atomic.Int32
		enterOnce   sync.Once
		handlerWG   sync.WaitGroup
	)
	enteredAdd := make(chan struct{})
	releaseAdd := make(chan struct{})

	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlerWG.Add(1)
		defer handlerWG.Done()
		switch r.URL.Path {
		case "/rootDesc.xml":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, testUPnPRootDescXML)
		case "/ctl/IPConn":
			bodyBytes, _ := io.ReadAll(r.Body)
			action := r.Header.Get("SOAPACTION")
			switch {
			case strings.Contains(action, "GetExternalIPAddress"):
				_, _ = io.WriteString(w, testUPnPExternalIPXML("203.0.113.56"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				enterOnce.Do(func() { close(enteredAdd) })
				<-releaseAdd
				mu.Lock()
				active[uint16(extPort)] = true
				mu.Unlock()
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(401, "InvalidAction"))
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				mu.Lock()
				delete(active, uint16(extPort))
				mu.Unlock()
				deleteCount.Add(1)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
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

	pm := NewPortMapper(51841, true)
	pm.convergenceTimeout = 80 * time.Millisecond
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.71")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)

	probeDone := make(chan error, 1)
	go func() {
		_, err := pm.ProbeAndMap(context.Background())
		probeDone <- err
	}()

	waitBarrierOrFail(t, "unconverged UPnP AddPortMapping", enteredAdd, probeDone)

	start := time.Now()
	pm.Close()
	elapsed := time.Since(start)
	close(releaseAdd)
	waitProbeErr(t, probeDone, ErrPortMapperClosed)

	if elapsed > 1500*time.Millisecond {
		t.Fatalf("Close() did not finish boundedly for stalled router: %v", elapsed)
	}
	// Unconfirmed stalled UPnP create MUST NOT issue blind DeletePortMapping when ownership check fails (401).
	if deleteCount.Load() != 0 {
		t.Fatalf("unconfirmed stalled UPnP create must not send blind DeletePortMapping, got %d", deleteCount.Load())
	}
	delRes := pm.LastDeleteResult()
	summary := pm.LastCleanupSummary()
	if !delRes.Attempted || delRes.Succeeded || !delRes.Uncertain || !strings.Contains(delRes.Err, "did not converge") {
		t.Fatalf("expected explicit Uncertain teardown report, got %+v", delRes)
	}
	if summary.AllSucceeded || summary.UncertainCount != 1 || summary.FailedCount != 1 {
		t.Fatalf("expected cleanup summary to flag unconverged teardown, got %+v", summary)
	}
}

// TestPortMapperCloseOutOfOrderUDPRouterConvergesBeforeDelete handles UDP packets
// concurrently in separate goroutines so DELETE is never artificially blocked by MAP.
func TestPortMapperCloseOutOfOrderUDPRouterConvergesBeforeDelete(t *testing.T) {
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
	releaseMap := make(chan struct{})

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
					<-releaseMap
					mu.Lock()
					active[nonce] = true
					mu.Unlock()
					writePCPResponse(gwConn, dst, p, 0, lease, [4]byte{203, 0, 113, 88}, 54325)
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

	pm := NewPortMapper(51842, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.72")
	attachVirtualUDPGateway(pm, gwConn, nil)
	disableUPnPForTest(pm)

	probeDone := make(chan error, 1)
	go func() {
		_, perr := pm.ProbeAndMap(context.Background())
		probeDone <- perr
	}()

	waitBarrierOrFail(t, "concurrent PCP MAP", enteredMap, probeDone)
	closeDone := make(chan struct{})
	go func() {
		pm.Close()
		close(closeDone)
	}()

	waitDoneOrFail(t, "Close committed closedCh", pm.closedCh)
	waitActiveProbeSealed(t, pm)
	assertNotDone(t, "Close() PCP convergence", closeDone)
	if deleteCount.Load() != 0 {
		t.Fatalf("PCP DELETE sent before in-flight MAP converged: deletes=%d", deleteCount.Load())
	}

	close(releaseMap)
	waitDoneOrFail(t, "Close() PCP", closeDone)
	waitProbeErr(t, probeDone, ErrPortMapperClosed)
	handlerWG.Wait()

	mu.Lock()
	leftover := len(active)
	mu.Unlock()
	if leftover != 0 || deleteCount.Load() != 1 {
		t.Fatalf("expected 0 leftover PCP mappings and 1 delete, got leftover=%d deletes=%d", leftover, deleteCount.Load())
	}
	delRes := pm.LastDeleteResult()
	if !delRes.Attempted || !delRes.Succeeded || delRes.Uncertain || delRes.Protocol != "pcp" {
		t.Fatalf("expected converged PCP delete result, got %+v", delRes)
	}
}

// TestPortMapperRapidDisableReenableAndQueuedProbeEpochBoundary proves:
//  1. SetEnabled(false) -> rapid SetEnabled(true) cannot skip prior-epoch teardown;
//  2. After a full disable -> re-enable cycle (pm.IsEnabled() == true), a stale-epoch
//     probe bound to the pre-disable epoch is deterministically rejected by entryEpoch != pm.epoch.
func TestPortMapperRapidDisableReenableAndQueuedProbeEpochBoundary(t *testing.T) {
	var (
		mu          sync.Mutex
		active      = make(map[uint16]bool)
		addCount    atomic.Int32
		deleteCount atomic.Int32
		delEntered  = make(chan struct{})
		delRelease  = make(chan struct{})
		delOnce     sync.Once
		blockDel    atomic.Bool
	)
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
				_, _ = io.WriteString(w, testUPnPExternalIPXML("198.51.100.70"))
			case strings.Contains(action, "AddPortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				addCount.Add(1)
				mu.Lock()
				active[uint16(extPort)] = true
				mu.Unlock()
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPAddOKXML)
			case strings.Contains(action, "GetSpecificPortMappingEntry"):
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, testUPnPFaultXML(401, "InvalidAction"))
			case strings.Contains(action, "DeletePortMapping"):
				extPort, _ := extractXMLTagUint32(bodyBytes, "NewExternalPort")
				if blockDel.Load() {
					delOnce.Do(func() { close(delEntered) })
					<-delRelease
				}
				mu.Lock()
				delete(active, uint16(extPort))
				mu.Unlock()
				deleteCount.Add(1)
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, testUPnPDeleteOKXML)
			}
		}
	}))
	t.Cleanup(httpSrv.Close)

	pm := NewPortMapper(51845, true)
	pm.gatewayOverride = netip.MustParseAddr("192.168.1.1")
	pm.localIPOverride = netip.MustParseAddr("192.168.1.75")
	disableUDPForTest(pm)
	attachSingleVirtualUPnP(t, pm, "192.168.1.1", httpSrv)
	t.Cleanup(pm.Close)

	if _, err := pm.ProbeAndMap(t.Context()); err != nil {
		t.Fatalf("initial ProbeAndMap failed: %v", err)
	}
	pm.mu.RLock()
	staleEpoch := pm.epoch
	pm.mu.RUnlock()

	// Block disable's delete at barrier, then deterministically wait until SetEnabled(true) reaches owner wait.
	enableEnteredOwnerWait := make(chan struct{})
	var enableWaitOnce sync.Once
	pm.mu.Lock()
	pm.beforeAcquireOwnerFn = func(op string) {
		if op == "enable" {
			enableWaitOnce.Do(func() { close(enableEnteredOwnerWait) })
		}
	}
	pm.mu.Unlock()

	blockDel.Store(true)
	disableDone := make(chan struct{})
	go func() {
		pm.SetEnabled(false)
		close(disableDone)
	}()
	waitDoneOrFail(t, "disable delete entry", delEntered)

	enableDone := make(chan struct{})
	go func() {
		pm.SetEnabled(true)
		close(enableDone)
	}()
	waitDoneOrFail(t, "SetEnabled(true) entered owner wait", enableEnteredOwnerWait)
	assertNotDone(t, "SetEnabled(true) behind prior-epoch delete", enableDone)
	close(delRelease)
	waitDoneOrFail(t, "SetEnabled(false)", disableDone)
	waitDoneOrFail(t, "SetEnabled(true)", enableDone)

	mu.Lock()
	leftover := len(active)
	mu.Unlock()
	if leftover != 0 || deleteCount.Load() != 1 {
		t.Fatalf("rapid disable->enable skipped old cleanup: leftover=%d deletes=%d", leftover, deleteCount.Load())
	}
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("old mapping resurrected across disable->enable")
	}
	if !pm.IsEnabled() {
		t.Fatal("expected mapper re-enabled after teardown completed")
	}

	// Now test queued stale-epoch rejection via PUBLIC ProbeAndMap:
	// pause public ProbeAndMap right after it captures entryEpoch (before ownerSem wait),
	// run a full SetEnabled(false) -> SetEnabled(true) cycle so pm.IsEnabled() == true again,
	// then release ProbeAndMap and prove entryEpoch != pm.epoch blocks it.
	probeCapturedEpoch := make(chan struct{})
	releaseQueuedProbe := make(chan struct{})
	var probeWaitOnce sync.Once
	pm.mu.Lock()
	pm.beforeAcquireOwnerFn = func(op string) {
		if op == "probe" {
			probeWaitOnce.Do(func() { close(probeCapturedEpoch) })
			<-releaseQueuedProbe
		}
	}
	pm.mu.Unlock()

	queuedErrCh := make(chan error, 1)
	go func() {
		_, perr := pm.ProbeAndMap(context.Background())
		queuedErrCh <- perr
	}()
	waitDoneOrFail(t, "public ProbeAndMap captured entryEpoch", probeCapturedEpoch)

	// Full disable -> re-enable cycle completes while public ProbeAndMap is queued on stale epoch.
	blockDel.Store(false)
	pm.SetEnabled(false)
	pm.SetEnabled(true)
	if !pm.IsEnabled() {
		t.Fatal("expected mapper enabled after full disable->re-enable cycle")
	}
	pm.mu.RLock()
	currentEpoch := pm.epoch
	pm.mu.RUnlock()
	if currentEpoch <= staleEpoch {
		t.Fatalf("expected epoch to advance across disable->re-enable: stale=%d current=%d", staleEpoch, currentEpoch)
	}

	close(releaseQueuedProbe)
	waitProbeErr(t, queuedErrCh, ErrPortMappingDisabled)
	if addCount.Load() != 1 {
		t.Fatalf("stale-epoch public ProbeAndMap must not touch router after disable->re-enable: addCount=%d", addCount.Load())
	}
	if _, ok := pm.CurrentMapping(); ok {
		t.Fatal("stale-epoch public ProbeAndMap must not publish mapping")
	}
}
