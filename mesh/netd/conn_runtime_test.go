package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"runtime"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPeerRouteStateClassificationAndCapabilities(t *testing.T) {
	ms := &MagicSock{
		homeRelayID:    "sin-1",
		peerRelayHints: map[string]string{"peer-relay-hint": "tok-2"},
		peers:          make(map[string]*peerDirectState),
	}
	ms.relayConfigured.Store(true)

	wanAddr := &net.UDPAddr{IP: net.ParseIP("198.51.100.20"), Port: 41829}
	lanAddr := &net.UDPAddr{IP: net.ParseIP("192.168.1.50"), Port: 41829}
	ms.peers["peer-verified-lan"] = &peerDirectState{
		bestAddr: lanAddr,
		lastPong: time.Now(),
		rttNano:  int64(2 * time.Millisecond),
	}
	ms.peers["peer-verified-wan"] = &peerDirectState{
		bestAddr: wanAddr,
		lastPong: time.Now(),
		rttNano:  int64(18 * time.Millisecond),
	}

	d := &Daemon{
		magicsock:   ms,
		netPrefs:    defaultNetPreferences(),
		activeConns: make(map[string]*peerConnEntry),
		peerMeta:    make(map[string]*peerRuntimeMeta),
		peers: map[string]proto.NodeInfo{
			"peer-lan-cand": {
				ID:               "peer-lan-cand",
				Online:           true,
				AllowHostMetrics: true,
				AllowHostPTY:     true,
				AllowHostSSH:     true,
				Endpoints:        []proto.CandidateEndpoint{{Addr: "192.168.1.10:41829", Kind: "lan"}},
			},
			"peer-wan-cand": {
				ID:        "peer-wan-cand",
				Online:    true,
				Endpoints: []proto.CandidateEndpoint{{Addr: "198.51.100.10:41829", Kind: "stun4"}},
			},
			"peer-active-wan": {
				ID:        "peer-active-wan",
				Online:    true,
				Endpoints: []proto.CandidateEndpoint{{Addr: "192.168.1.99:41829", Kind: "lan"}},
			},
			"peer-active-lan-tier0": {
				ID:     "peer-active-lan-tier0",
				Online: true,
			},
			"peer-verified-lan": {
				ID:        "peer-verified-lan",
				Online:    true,
				Endpoints: []proto.CandidateEndpoint{{Addr: lanAddr.String(), Kind: "lan"}},
			},
			"peer-verified-wan": {
				ID:     "peer-verified-wan",
				Online: true,
			},
			"peer-relay-hint": {
				ID:     "peer-relay-hint",
				Online: true,
			},
		},
	}
	d.activeConns["peer-active-wan"] = &peerConnEntry{
		linkType:   proto.LinkDirect,
		pathTier:   2,
		remoteUDP:  wanAddr,
		remoteAddr: wanAddr.String(),
	}
	d.activeConns["peer-active-lan-tier0"] = &peerConnEntry{
		linkType:   proto.LinkDirect,
		pathTier:   0,
		remoteUDP:  lanAddr,
		remoteAddr: lanAddr.String(),
	}

	if _, ok := d.PeerRouteState("missing"); ok {
		t.Fatal("expected unknown peer to return ok=false")
	}

	st, ok := d.PeerRouteState("peer-lan-cand")
	if !ok || !st.Online || !st.LAN || st.Direct || !st.Relay || st.RelayVia != "sin-1" {
		t.Fatalf("unexpected peer-lan-cand state: ok=%v %+v", ok, st)
	}
	if !st.SupportsPeerMetrics || !st.SupportsPeerPTY || !st.SupportsHostSSH {
		t.Fatalf("expected capability flags propagated, got %+v", st)
	}

	// Planner monitor offload integration via Daemon.PeerRouteState.
	mgr := d.NativeSSH()
	defer mgr.Close()
	plan, err := mgr.Planner().PlanFor(context.Background(), conn.Target{
		PeerNodeID:  "peer-lan-cand",
		PeerService: proto.PeerServiceHostSSH,
		Username:    "alice",
	}, conn.StreamKindMonitor)
	if err != nil {
		t.Fatalf("PlanFor monitor offload: %v", err)
	}
	if len(plan.Candidates) == 0 || plan.Candidates[0].Kind != proto.RouteLAN ||
		plan.Candidates[0].Engine != proto.EngineNetd || plan.Candidates[0].PeerService != proto.PeerServicePeer {
		t.Fatalf("expected monitor offload over LAN netd/peer, got %+v", plan.Candidates)
	}

	st, ok = d.PeerRouteState("peer-wan-cand")
	if !ok || st.LAN || !st.Direct || !st.Relay {
		t.Fatalf("unexpected peer-wan-cand state: ok=%v %+v", ok, st)
	}

	// Active non-LAN direct connection suppresses candidate-only LAN flag.
	st, ok = d.PeerRouteState("peer-active-wan")
	if !ok || st.LAN || !st.Direct {
		t.Fatalf("unexpected peer-active-wan state: ok=%v %+v", ok, st)
	}

	st, ok = d.PeerRouteState("peer-active-lan-tier0")
	if !ok || !st.LAN || st.Direct {
		t.Fatalf("unexpected peer-active-lan-tier0 state: ok=%v %+v", ok, st)
	}

	st, ok = d.PeerRouteState("peer-verified-lan")
	if !ok || !st.LAN || st.Direct {
		t.Fatalf("unexpected peer-verified-lan state: ok=%v %+v", ok, st)
	}

	st, ok = d.PeerRouteState("peer-verified-wan")
	if !ok || st.LAN || !st.Direct {
		t.Fatalf("unexpected peer-verified-wan state: ok=%v %+v", ok, st)
	}

	st, ok = d.PeerRouteState("peer-relay-hint")
	if !ok || !st.Relay || st.RelayVia != "tok-2" {
		t.Fatalf("expected peer relay hint tok-2, got ok=%v %+v", ok, st)
	}

	// DirectOnly suppresses Relay but NOT Direct.
	d.netPrefs.DirectOnly = true
	st, ok = d.PeerRouteState("peer-wan-cand")
	if !ok || !st.Direct || st.Relay {
		t.Fatalf("expected DirectOnly to keep Direct=true and set Relay=false, got %+v", st)
	}
}

func TestPeerRouteInfoValidationAndDisconnectedNil(t *testing.T) {
	ms := &MagicSock{
		homeRelayID:    "fra-1",
		peerRelayHints: map[string]string{"peer-relay": "us-west"},
		peers:          make(map[string]*peerDirectState),
	}
	ms.boundIfIdx4.Store(-1)
	ms.boundIfIdx6.Store(-1)

	wanAddr := &net.UDPAddr{IP: net.ParseIP("203.0.113.5"), Port: 41829}
	lanAddr := &net.UDPAddr{IP: net.ParseIP("192.168.10.8"), Port: 41829}
	ms.peers["peer-direct"] = &peerDirectState{
		bestAddr: wanAddr,
		lastPong: time.Now(),
		rttNano:  int64(400 * time.Microsecond), // sub-ms positive RTT rounds to 1ms
	}
	ms.peers["peer-relay"] = &peerDirectState{
		bestAddr: wanAddr,
		lastPong: time.Now(),
		rttNano:  int64(5 * time.Millisecond), // must not leak onto LinkRelay RouteInfo
	}

	d := &Daemon{
		magicsock:   ms,
		activeConns: make(map[string]*peerConnEntry),
		peerMeta: map[string]*peerRuntimeMeta{
			"peer-relay": {linkType: proto.LinkRelay, rttMillis: 42},
			"peer-down":  {linkType: proto.LinkDisconnected, rttMillis: -5},
		},
		peers: map[string]proto.NodeInfo{
			"peer-lan": {
				ID:        "peer-lan",
				Endpoints: []proto.CandidateEndpoint{{Addr: lanAddr.String(), Kind: "lan"}},
			},
			"peer-direct": {ID: "peer-direct"},
			"peer-relay":  {ID: "peer-relay"},
			"peer-down":   {ID: "peer-down"},
		},
	}
	d.activeConns["peer-lan"] = &peerConnEntry{
		linkType:   proto.LinkDirect,
		pathTier:   0,
		remoteUDP:  lanAddr,
		remoteAddr: lanAddr.String(),
	}
	d.activeConns["peer-direct"] = &peerConnEntry{
		linkType:   proto.LinkDirect,
		pathTier:   2,
		remoteUDP:  wanAddr,
		remoteAddr: wanAddr.String(),
	}

	if got := d.PeerRouteInfo("peer-down", ""); got != nil {
		t.Fatalf("expected nil RouteInfo when disconnected, got %+v", got)
	}
	if got := d.PeerRouteInfo("peer-down", proto.LinkDisconnected); got != nil {
		t.Fatalf("expected nil RouteInfo for LinkDisconnected fallback, got %+v", got)
	}

	lanInfo := d.PeerRouteInfo("peer-lan", "")
	if lanInfo == nil || lanInfo.Validate() != nil || lanInfo.Kind != proto.RouteLAN ||
		lanInfo.Engine != proto.EngineNetd || lanInfo.PeerService != proto.PeerServicePeer ||
		!reflect.DeepEqual(lanInfo.Via, []string{"peer-lan"}) || lanInfo.RTTms != -1 ||
		lanInfo.BypassTUN || lanInfo.Interface != "" {
		t.Fatalf("unexpected LAN RouteInfo: %+v", lanInfo)
	}

	directInfo := d.PeerRouteInfo("peer-direct", "")
	if directInfo == nil || directInfo.Validate() != nil || directInfo.Kind != proto.RouteMeshDirect || directInfo.RTTms != 1 {
		t.Fatalf("unexpected direct RouteInfo: %+v", directInfo)
	}

	relayInfo := d.PeerRouteInfo("peer-relay", "")
	if relayInfo == nil || relayInfo.Validate() != nil || relayInfo.Kind != proto.RouteMeshRelay ||
		!reflect.DeepEqual(relayInfo.Via, []string{"us-west", "peer-relay"}) || relayInfo.RTTms != 42 {
		t.Fatalf("unexpected relay RouteInfo: %+v", relayInfo)
	}

	// nil Daemon fallback produces minimal valid RouteInfo (and nil when disconnected).
	var nilDaemon *Daemon
	if got := nilDaemon.PeerRouteInfo("peer-x", proto.LinkDisconnected); got != nil {
		t.Fatalf("expected nil from nil daemon disconnected, got %+v", got)
	}
	minInfo := nilDaemon.PeerRouteInfo("peer-x", proto.LinkRelay)
	if minInfo == nil || minInfo.Validate() != nil || minInfo.Kind != proto.RouteMeshRelay ||
		minInfo.Engine != proto.EngineNetd || minInfo.PeerService != proto.PeerServicePeer || minInfo.RTTms != -1 {
		t.Fatalf("unexpected minimal RouteInfo: %+v", minInfo)
	}

	// Truthful BypassTUN / Interface binding check using an actual local interface index.
	if ifaces, err := net.Interfaces(); err == nil && len(ifaces) > 0 {
		ifi := ifaces[0]
		ms.boundIfIdx4.Store(int64(ifi.Index))
		boundInfo := d.PeerRouteInfo("peer-direct", "")
		if boundInfo == nil || !boundInfo.BypassTUN || boundInfo.Interface != ifi.Name {
			t.Fatalf("expected BypassTUN=true Interface=%q, got %+v", ifi.Name, boundInfo)
		}
	}
}

func TestConnPreferencesPersistenceAndSingleSourceOfTruth(t *testing.T) {
	tmp := shortSocketTempDir(t)
	stateDir := filepath.Join(tmp, "state")

	d1, err := NewDaemon(Config{StateDir: stateDir, ControlSocket: filepath.Join(tmp, "c1.sock"), LANMulticastPort: -1})
	if err != nil {
		t.Fatalf("NewDaemon d1: %v", err)
	}

	initPrefs := d1.ConnPreferences()
	if !initPrefs.BypassTUN || initPrefs.PerHost == nil || len(initPrefs.PerHost) != 0 ||
		initPrefs.BypassTUNSupported != (runtime.GOOS != "ios") {
		t.Fatalf("unexpected initial ConnPreferences: %+v", initPrefs)
	}

	// Invalid override and empty serverId must be rejected without mutating state.
	if _, err := d1.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: false,
		PerHost:   map[string]proto.BypassOverride{"srv-1": proto.BypassOverride("bogus")},
	}); err == nil {
		t.Fatal("expected error for invalid bypassOverride")
	}
	if _, err := d1.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: false,
		PerHost:   map[string]proto.BypassOverride{"  ": proto.BypassOn},
	}); err == nil {
		t.Fatal("expected error for empty perHost serverId")
	}
	if !d1.ConnPreferences().BypassTUN {
		t.Fatal("rejected UpdateConnPreferences must not mutate BypassTUN")
	}

	updated, err := d1.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: false,
		PerHost: map[string]proto.BypassOverride{
			"srv-on":      proto.BypassOn,
			"srv-off":     proto.BypassOff,
			"srv-inherit": proto.BypassInherit,
			"srv-empty":   "",
		},
		BypassTUNSupported: false, // response-only; ignored on input
	})
	if err != nil {
		t.Fatalf("UpdateConnPreferences: %v", err)
	}
	wantPerHost := map[string]proto.BypassOverride{
		"srv-on":  proto.BypassOn,
		"srv-off": proto.BypassOff,
	}
	if updated.BypassTUN || !reflect.DeepEqual(updated.PerHost, wantPerHost) ||
		updated.BypassTUNSupported != (runtime.GOOS != "ios") {
		t.Fatalf("unexpected updated ConnPreferences: %+v", updated)
	}
	if d1.GetNetPreferences().BypassTUN {
		t.Fatal("expected netPrefs.BypassTUN to stay synchronized as single source of truth")
	}
	d1.Close()

	// Reload from disk in a fresh Daemon instance.
	d2, err := NewDaemon(Config{StateDir: stateDir, ControlSocket: filepath.Join(tmp, "c2.sock"), LANMulticastPort: -1})
	if err != nil {
		t.Fatalf("NewDaemon d2: %v", err)
	}
	defer d2.Close()

	reloaded := d2.ConnPreferences()
	if reloaded.BypassTUN || !reflect.DeepEqual(reloaded.PerHost, wantPerHost) {
		t.Fatalf("unexpected reloaded ConnPreferences: %+v", reloaded)
	}
}

func countPendingViaSubscribe(broker *conn.Broker) int {
	ch, unsub := broker.Subscribe()
	defer unsub()
	n := 0
	for {
		select {
		case _, ok := <-ch:
			if !ok {
				return n
			}
			n++
		default:
			return n
		}
	}
}

func waitPendingCount(t *testing.T, broker *conn.Broker, want int) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if countPendingViaSubscribe(broker) == want {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %d pending prompts (got %d)", want, countPendingViaSubscribe(broker))
}

func TestLegacyPromptPollerDeduplicationAndCleanup(t *testing.T) {
	// Nil poller and nil broker return non-nil empty slices for JSON compatibility.
	var nilPoller *LegacyPromptPoller
	if got := nilPoller.Poll(context.Background(), "s1", 0); got == nil || len(got) != 0 {
		t.Fatalf("expected non-nil empty slice from nil poller, got %#v", got)
	}
	var nilCtx context.Context
	emptyPoller := NewLegacyPromptPoller(nil)
	if got := emptyPoller.Poll(nilCtx, "", 0); got == nil || len(got) != 0 {
		t.Fatalf("expected non-nil empty slice from nil-broker poller, got %#v", got)
	}
	emptyPoller.Close()

	broker := conn.NewPromptBroker()
	defer broker.Close()
	poller := NewLegacyPromptPoller(broker)
	defer poller.Close()
	if got := poller.Poll(nilCtx, "", 0); got == nil || len(got) != 0 {
		t.Fatalf("expected non-nil empty slice for nil context on live broker, got %#v", got)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	ansCh := make(chan error, 4)
	ask := func(sid, title string) {
		go func() {
			_, err := broker.Ask(ctx, sshcore.PromptItem{SessionID: sid, Kind: sshcore.PromptPassword, Title: title})
			ansCh <- err
		}()
	}

	// Register two prompts for s1 and one for s2 before polling.
	ask("s1", "p1")
	ask("s1", "p2")
	ask("s2", "other")
	waitPendingCount(t, broker, 3)

	gotS1 := poller.Poll(ctx, "s1", 50*time.Millisecond)
	if len(gotS1) != 2 {
		t.Fatalf("expected 2 s1 prompts on initial poll, got %d (%+v)", len(gotS1), gotS1)
	}
	// Second poll before answering must not re-deliver s1 prompts.
	if dup := poller.Poll(ctx, "s1", 20*time.Millisecond); dup == nil || len(dup) != 0 {
		t.Fatalf("expected non-nil empty slice for duplicate poll, got %#v", dup)
	}
	// s2 prompt must NOT have been claimed by the s1 poller.
	gotS2 := poller.Poll(ctx, "s2", 50*time.Millisecond)
	if len(gotS2) != 1 || gotS2[0].SessionID != "s2" {
		t.Fatalf("expected 1 s2 prompt, got %+v", gotS2)
	}

	// Answering prompts triggers automatic cleanup via SubscribeClosed.
	for _, p := range append(gotS1, gotS2...) {
		if err := broker.Respond(p.PromptID, sshcore.PromptResponse{PromptID: p.PromptID, Accepted: true}); err != nil {
			t.Fatalf("Respond(%s): %v", p.PromptID, err)
		}
	}
	for i := 0; i < 3; i++ {
		if err := <-ansCh; err != nil {
			t.Fatalf("Ask returned error: %v", err)
		}
	}

	// Mid-poll arrival wakes promptly (and empty sessionID matches all sessions).
	go func() {
		time.Sleep(25 * time.Millisecond)
		ask("s1", "p3")
	}()
	gotLate := poller.Poll(ctx, "", time.Second)
	if len(gotLate) != 1 || gotLate[0].Title != "p3" {
		t.Fatalf("expected late prompt p3, got %+v", gotLate)
	}
	poller.mu.Lock()
	deliveredCount := len(poller.delivered)
	poller.mu.Unlock()
	if deliveredCount != 1 {
		t.Fatalf("expected answered prompts evicted and only p3 tracked, got %d", deliveredCount)
	}
	broker.CancelSession("s1")
	<-ansCh

	// Idempotent Close clears delivered state and returns empty on subsequent polls.
	poller.Close()
	poller.Close()
	if after := poller.Poll(ctx, "", 20*time.Millisecond); after == nil || len(after) != 0 {
		t.Fatalf("expected empty slice after Close, got %#v", after)
	}
}

func TestLegacyPromptPollerClosedOverflowResubscribesWithoutLeak(t *testing.T) {
	broker := conn.NewPromptBroker(conn.WithSubscriberBuffer(2))
	defer broker.Close()
	poller := NewLegacyPromptPoller(broker)
	defer poller.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	ansCh := make(chan error, 8)
	askID := func(id, sid string) {
		go func() {
			_, err := broker.Ask(ctx, sshcore.PromptItem{PromptID: id, SessionID: sid, Kind: sshcore.PromptPassword, Title: id})
			ansCh <- err
		}()
	}
	respondEventually := func(id string) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			err := broker.Respond(id, sshcore.PromptResponse{PromptID: id, Accepted: true})
			if err == nil {
				return
			}
			if !errors.Is(err, conn.ErrPromptNotFound) {
				t.Fatalf("Respond(%s): %v", id, err)
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatalf("timed out responding to %s", id)
	}

	askID("p-live", "s1")
	askID("p-dropped", "s1")
	waitPendingCount(t, broker, 2)

	initial := poller.Poll(ctx, "s1", 50*time.Millisecond)
	if len(initial) != 2 {
		t.Fatalf("expected 2 initial prompts, got %+v", initial)
	}
	poller.mu.Lock()
	oldClosedCh := poller.closedCh
	poller.mu.Unlock()

	// Fill closedCh (buffer=2) without polling, then close p-dropped so its event is dropped
	// and the broker disconnects the slow closed-event subscriber.
	askID("fill-1", "s2")
	respondEventually("fill-1")
	<-ansCh
	askID("fill-2", "s2")
	respondEventually("fill-2")
	<-ansCh
	respondEventually("p-dropped")
	<-ansCh
	waitPendingCount(t, broker, 1)

	// Next Poll must drain overflow, prune p-dropped, preserve p-live (no duplicate delivery),
	// and automatically re-subscribe closedCh.
	if dup := poller.Poll(ctx, "s1", 0); len(dup) != 0 {
		t.Fatalf("expected p-live not to be re-delivered after overflow recovery, got %+v", dup)
	}
	poller.mu.Lock()
	resubCh := poller.closedCh
	hasLive := poller.delivered["p-live"]
	hasDropped := poller.delivered["p-dropped"]
	delivLen := len(poller.delivered)
	poller.mu.Unlock()
	if resubCh == nil || resubCh == oldClosedCh {
		t.Fatal("expected LegacyPromptPoller to re-subscribe to SubscribeClosed after overflow")
	}
	if !hasLive || hasDropped || delivLen != 1 {
		t.Fatalf("expected only p-live retained after overflow prune, got live=%v dropped=%v len=%d", hasLive, hasDropped, delivLen)
	}

	// Subsequent close events arrive on the new subscription and clear p-live cleanly.
	respondEventually("p-live")
	<-ansCh
	_ = poller.Poll(ctx, "s1", 0)
	poller.mu.Lock()
	afterLen := len(poller.delivered)
	poller.mu.Unlock()
	if afterLen != 0 {
		t.Fatalf("expected 0 delivered IDs after p-live answered on re-subscribed channel, got %d", afterLen)
	}

	// Closed broker must clear delivered IDs and return promptly without spinning.
	askID("p-closing", "s1")
	waitPendingCount(t, broker, 1)
	if got := poller.Poll(ctx, "s1", 0); len(got) != 1 {
		t.Fatalf("expected p-closing before broker close, got %+v", got)
	}
	broker.Close()
	<-ansCh
	for i := 0; i < 3; i++ {
		if got := poller.Poll(ctx, "", 50*time.Millisecond); got == nil || len(got) != 0 {
			t.Fatalf("iter %d: expected empty non-nil slice on closed broker, got %#v", i, got)
		}
	}
	poller.mu.Lock()
	closedLen := len(poller.delivered)
	poller.mu.Unlock()
	if closedLen != 0 {
		t.Fatalf("expected delivered map empty after broker close, got %d", closedLen)
	}
}

func TestNetdPlanSSHConnectionSingleBypassSource(t *testing.T) {
	tmp := shortSocketTempDir(t)
	d, err := NewDaemon(Config{
		StateDir:         filepath.Join(tmp, "state"),
		ControlSocket:    filepath.Join(tmp, "c.sock"),
		LANMulticastPort: -1,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	wantOn := runtime.GOOS != "ios"
	baseReq := sshcore.ConnectionRequest{
		ServerID:       "srv-a",
		Host:           "203.0.113.10",
		Port:           22,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pw",
		KnownHostsPath: filepath.Join(tmp, "custom_known_hosts"),
		TimeoutSeconds: 5,
		Jump:           &sshcore.JumpConfig{Host: "198.51.100.2", Port: 2222, Username: "jump"},
	}

	// 1. Client-supplied BypassTUN=true is ignored when netPrefs.BypassTUN == false.
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{BypassTUN: false}); err != nil {
		t.Fatalf("UpdateConnPreferences(false): %v", err)
	}
	reqTrue := baseReq
	reqTrue.BypassTUN = true
	_, plannedOff, err := d.planSSHConnection(context.Background(), reqTrue, conn.StreamKindPTY)
	if err != nil {
		t.Fatalf("planSSHConnection off: %v", err)
	}
	if plannedOff.BypassTUN {
		t.Fatal("expected client req.BypassTUN=true to be ignored when netPrefs.BypassTUN=false")
	}
	if plannedOff.Jump != nil || len(plannedOff.JumpChain) != 1 || plannedOff.JumpChain[0].Host != "198.51.100.2" {
		t.Fatalf("expected legacy Jump promoted to JumpChain and cleared, got jump=%+v chain=%+v", plannedOff.Jump, plannedOff.JumpChain)
	}
	if plannedOff.KnownHostsPath != baseReq.KnownHostsPath {
		t.Fatalf("expected KnownHostsPath preserved, got %q", plannedOff.KnownHostsPath)
	}

	// 2. Client-supplied BypassTUN=false is ignored when netPrefs.BypassTUN == true;
	//    both UpdateConnPreferences and UpdateNetPreferences take effect immediately.
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{BypassTUN: true}); err != nil {
		t.Fatalf("UpdateConnPreferences(true): %v", err)
	}
	reqFalse := baseReq
	reqFalse.BypassTUN = false
	_, plannedOn, err := d.planSSHConnection(context.Background(), reqFalse, conn.StreamKindPTY)
	if err != nil {
		t.Fatalf("planSSHConnection on: %v", err)
	}
	if plannedOn.BypassTUN != wantOn {
		t.Fatalf("expected BypassTUN=%v when netPrefs.BypassTUN=true (ignoring client false), got %v", wantOn, plannedOn.BypassTUN)
	}

	netPrefs := d.GetNetPreferences()
	netPrefs.BypassTUN = false
	if _, err := d.UpdateNetPreferences(context.Background(), netPrefs); err != nil {
		t.Fatalf("UpdateNetPreferences(false): %v", err)
	}
	_, plannedNetOff, err := d.planSSHConnection(context.Background(), reqTrue, conn.StreamKindPTY)
	if err != nil || plannedNetOff.BypassTUN {
		t.Fatalf("expected UpdateNetPreferences(false) to flip BypassTUN immediately, got %v err=%v", plannedNetOff.BypassTUN, err)
	}

	// 3. Per-host BypassOverride (on / off / inherit) affects only that serverId.
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: false,
		PerHost:   map[string]proto.BypassOverride{"srv-a": proto.BypassOn},
	}); err != nil {
		t.Fatalf("UpdateConnPreferences(perHost on): %v", err)
	}
	_, pAOn, err := d.planSSHConnection(context.Background(), reqFalse, conn.StreamKindPTY)
	if err != nil || pAOn.BypassTUN != wantOn {
		t.Fatalf("expected per-host BypassOn -> %v for srv-a, got %v err=%v", wantOn, pAOn.BypassTUN, err)
	}
	reqB := reqTrue
	reqB.ServerID = "srv-b"
	_, pBDefault, err := d.planSSHConnection(context.Background(), reqB, conn.StreamKindPTY)
	if err != nil || pBDefault.BypassTUN {
		t.Fatalf("expected srv-b to inherit global false, got %v err=%v", pBDefault.BypassTUN, err)
	}

	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: true,
		PerHost:   map[string]proto.BypassOverride{"srv-a": proto.BypassOff},
	}); err != nil {
		t.Fatalf("UpdateConnPreferences(perHost off): %v", err)
	}
	_, pAOff, err := d.planSSHConnection(context.Background(), reqTrue, conn.StreamKindPTY)
	if err != nil || pAOff.BypassTUN {
		t.Fatalf("expected per-host BypassOff -> false for srv-a, got %v err=%v", pAOff.BypassTUN, err)
	}
	reqBFalse := reqFalse
	reqBFalse.ServerID = "srv-b"
	_, pBOn, err := d.planSSHConnection(context.Background(), reqBFalse, conn.StreamKindPTY)
	if err != nil || pBOn.BypassTUN != wantOn {
		t.Fatalf("expected srv-b to inherit global true (%v), got %v err=%v", wantOn, pBOn.BypassTUN, err)
	}

	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: true,
		PerHost:   map[string]proto.BypassOverride{"srv-a": proto.BypassInherit},
	}); err != nil {
		t.Fatalf("UpdateConnPreferences(perHost inherit): %v", err)
	}
	_, pAInherit, err := d.planSSHConnection(context.Background(), reqFalse, conn.StreamKindPTY)
	if err != nil || pAInherit.BypassTUN != wantOn {
		t.Fatalf("expected per-host BypassInherit -> global true (%v), got %v err=%v", wantOn, pAInherit.BypassTUN, err)
	}

	// 4. Same serverId across PTY, Exec, SFTP, and Monitor yields identical BypassTUN and pool key.
	directReq := sshcore.ConnectionRequest{
		ServerID:       "srv-a",
		Host:           "203.0.113.10",
		Port:           22,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pw",
		KnownHostsPath: baseReq.KnownHostsPath,
	}
	kinds := []conn.StreamKind{conn.StreamKindPTY, conn.StreamKindExec, conn.StreamKindSFTP, conn.StreamKindMonitor}
	plannedByKind := make(map[conn.StreamKind]sshcore.ConnectionRequest, len(kinds))
	for i, k := range kinds {
		in := directReq
		in.BypassTUN = (i%2 == 0) // deliberately alternate conflicting client hints
		_, out, perr := d.planSSHConnection(context.Background(), in, k)
		if perr != nil {
			t.Fatalf("planSSHConnection(%s): %v", k, perr)
		}
		if out.BypassTUN != wantOn {
			t.Fatalf("kind %s: expected BypassTUN=%v, got %v", k, wantOn, out.BypassTUN)
		}
		plannedByKind[k] = out
	}
	fpPTY := sshcore.ConnectionFingerprint(plannedByKind[conn.StreamKindPTY])
	for _, k := range kinds[1:] {
		if fp := sshcore.ConnectionFingerprint(plannedByKind[k]); fp != fpPTY {
			t.Fatalf("kind %s fingerprint %s != PTY fingerprint %s", k, fp, fpPTY)
		}
	}
	fpExecBulk := sshcore.ConnectionFingerprint(bulkPoolConnection(plannedByKind[conn.StreamKindExec]))
	fpSFTPBulk := sshcore.ConnectionFingerprint(bulkPoolConnection(plannedByKind[conn.StreamKindSFTP]))
	fpMonBulk := sshcore.ConnectionFingerprint(bulkPoolConnection(plannedByKind[conn.StreamKindMonitor]))
	if fpExecBulk != fpSFTPBulk || fpExecBulk != fpMonBulk {
		t.Fatalf("expected identical bulk fingerprints across exec/sftp/monitor, got exec=%s sftp=%s mon=%s", fpExecBulk, fpSFTPBulk, fpMonBulk)
	}

	// 4b. HostSSH peer with AllowHostMetrics=true offloads monitor in plan, while legacy
	//     planned ConnectionRequest preserves HOST_SSH route, BypassTUN, and bulk fingerprint.
	d.UpsertPeer(proto.NodeInfo{
		ID:               "peer-mon",
		Online:           true,
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		Endpoints:        []proto.CandidateEndpoint{{Addr: "192.168.1.20:41829", Kind: "lan"}},
	})
	hostSSHReq := sshcore.ConnectionRequest{
		ServerID:   "srv-hostssh",
		Username:   "alice",
		AuthMethod: "password",
		Password:   "pw",
		PeerNodeID: "peer-mon",
		PeerRoute:  sshcore.PeerRouteHostSSH,
		BypassTUN:  false,
	}
	_, pHostExec, err := d.planSSHConnection(context.Background(), hostSSHReq, conn.StreamKindExec)
	if err != nil {
		t.Fatalf("planSSHConnection hostSSH exec: %v", err)
	}
	monPlan, pHostMon, err := d.planSSHConnection(context.Background(), hostSSHReq, conn.StreamKindMonitor)
	if err != nil {
		t.Fatalf("planSSHConnection hostSSH monitor: %v", err)
	}
	if monPlan.Candidates[0].Engine != proto.EngineNetd {
		t.Fatalf("expected monitor plan offload to netd, got %+v", monPlan.Candidates)
	}
	if pHostMon.PeerRoute != sshcore.PeerRouteHostSSH || pHostMon.BypassTUN != pHostExec.BypassTUN {
		t.Fatalf("expected legacy monitor request HOST_SSH bypass=%v, got route=%q bypass=%v", pHostExec.BypassTUN, pHostMon.PeerRoute, pHostMon.BypassTUN)
	}
	if sshcore.ConnectionFingerprint(bulkPoolConnection(pHostMon)) != sshcore.ConnectionFingerprint(bulkPoolConnection(pHostExec)) {
		t.Fatal("expected offloaded hostSSH legacy monitor to share bulk fingerprint with exec")
	}

	// 5. Actual dial via POST /v1/ssh/test and bridge re-plan observes bypass.DialOptions.Bypass.
	var dialMu sync.Mutex
	var observed []bypass.DialOptions
	d.NativeSSH().tcpDialOverride = func(_ context.Context, _, _ string, o bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		dialMu.Lock()
		observed = append(observed, o)
		dialMu.Unlock()
		return nil, bypass.Bound{}, errors.New("stop dial in unit test")
	}
	popObserved := func(label string) bypass.DialOptions {
		t.Helper()
		dialMu.Lock()
		defer dialMu.Unlock()
		if len(observed) == 0 {
			t.Fatalf("%s: expected tcpDialOverride to be invoked", label)
		}
		got := observed[len(observed)-1]
		observed = observed[:0]
		return got
	}

	handler := d.ControlHandler()
	postJSON := func(path string, body any) *httptest.ResponseRecorder {
		raw, _ := json.Marshal(body)
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, path, bytes.NewReader(raw)))
		return rec
	}

	// Global true -> client BypassTUN=false must dial with Bypass=wantOn.
	dialReq := directReq
	dialReq.BypassTUN = false
	rec := postJSON("/v1/ssh/test", map[string]any{"connection": dialReq})
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/test status=%d body=%s", rec.Code, rec.Body.String())
	}
	if got := popObserved("global-true"); got.Bypass != wantOn {
		t.Fatalf("expected dialed Bypass=%v (ignoring client false), got %+v", wantOn, got)
	}

	// Global false -> client BypassTUN=true must dial with Bypass=false.
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{BypassTUN: false}); err != nil {
		t.Fatalf("UpdateConnPreferences(false): %v", err)
	}
	dialReq.BypassTUN = true
	postJSON("/v1/ssh/test", map[string]any{"connection": dialReq})
	if got := popObserved("global-false"); got.Bypass {
		t.Fatalf("expected dialed Bypass=false (ignoring client true), got %+v", got)
	}

	// Per-host BypassOn -> client BypassTUN=false must dial with Bypass=wantOn.
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: false,
		PerHost:   map[string]proto.BypassOverride{"srv-a": proto.BypassOn},
	}); err != nil {
		t.Fatalf("UpdateConnPreferences(perHost on): %v", err)
	}
	dialReq.BypassTUN = false
	postJSON("/v1/ssh/test", map[string]any{"connection": dialReq})
	if got := popObserved("per-host-on"); got.Bypass != wantOn {
		t.Fatalf("expected dialed Bypass=%v for per-host BypassOn, got %+v", wantOn, got)
	}

	// Issue tickets while bypass is OFF, toggle global bypass ON before bridge dials ->
	// every bridge (pty/sftp/monitor/exec) re-plans immediately and ignores client BypassTUN.
	bridgeCases := []struct {
		kind        string
		path        string
		script      string
		interactive bool
	}{
		{kind: "pty", path: "/v1/ssh/bridge/pty", interactive: true},
		{kind: "sftp", path: "/v1/ssh/bridge/sftp", interactive: false},
		{kind: "monitor", path: "/v1/ssh/bridge/monitor", script: "echo ok", interactive: false},
		{kind: "exec", path: "/v1/ssh/bridge/exec", script: "echo hi", interactive: false},
	}
	for _, bc := range bridgeCases {
		if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{BypassTUN: false}); err != nil {
			t.Fatalf("%s: UpdateConnPreferences(false): %v", bc.kind, err)
		}
		tRec := postJSON("/v1/ssh/ticket", map[string]any{
			"kind":       bc.kind,
			"connection": sshcore.ConnectionRequest{ServerID: "srv-a", Host: "203.0.113.10", Port: 22, Username: "alice", AuthMethod: "password", Password: "pw", BypassTUN: true},
			"script":     bc.script,
		})
		if tRec.Code != http.StatusOK {
			t.Fatalf("%s: /v1/ssh/ticket status=%d body=%s", bc.kind, tRec.Code, tRec.Body.String())
		}
		var tok struct {
			Ticket string `json:"ticket"`
		}
		_ = json.Unmarshal(tRec.Body.Bytes(), &tok)
		netPrefs = d.GetNetPreferences()
		netPrefs.BypassTUN = true
		if _, err := d.UpdateNetPreferences(context.Background(), netPrefs); err != nil {
			t.Fatalf("%s: UpdateNetPreferences(true): %v", bc.kind, err)
		}
		bRec := httptest.NewRecorder()
		handler.ServeHTTP(bRec, httptest.NewRequest(http.MethodPost, bc.path+"?ticket="+tok.Ticket, nil))
		if bRec.Code != http.StatusBadGateway {
			t.Fatalf("%s: expected 502 from stopped test dial, got %d body=%s", bc.kind, bRec.Code, bRec.Body.String())
		}
		if got := popObserved("bridge-replan-" + bc.kind); got.Bypass != wantOn || got.Interactive != bc.interactive {
			t.Fatalf("%s: expected Bypass=%v Interactive=%v, got %+v", bc.kind, wantOn, bc.interactive, got)
		}
	}

	// /v1/ssh/deploy-key also ignores client BypassTUN and obeys per-host override.
	kp, err := sshcore.GenerateEd25519KeyPair("bypass-test", "", false)
	if err != nil {
		t.Fatalf("GenerateEd25519KeyPair: %v", err)
	}
	if _, err := d.UpdateConnPreferences(context.Background(), conn.Preferences{
		BypassTUN: true,
		PerHost:   map[string]proto.BypassOverride{"srv-a": proto.BypassOff},
	}); err != nil {
		t.Fatalf("UpdateConnPreferences(perHost off): %v", err)
	}
	depReq := directReq
	depReq.BypassTUN = true
	depRec := postJSON("/v1/ssh/deploy-key", map[string]any{
		"connection": depReq,
		"publicKey":  kp.PublicKey,
	})
	if depRec.Code != http.StatusOK {
		t.Fatalf("/v1/ssh/deploy-key status=%d body=%s", depRec.Code, depRec.Body.String())
	}
	if got := popObserved("deploy-key-per-host-off"); got.Bypass {
		t.Fatalf("expected deploy-key Bypass=false under per-host BypassOff, got %+v", got)
	}

	// Unknown/offline Mesh peer on /v1/ssh/test returns HTTP 200 ProbeReport with failedStage="route".
	offRec := postJSON("/v1/ssh/test", map[string]any{
		"connection": sshcore.ConnectionRequest{
			ServerID:   "srv-offline",
			Username:   "alice",
			PeerNodeID: "missing-peer",
			PeerRoute:  sshcore.PeerRouteHostSSH,
		},
	})
	if offRec.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200 ProbeReport for unknown peer, got %d body=%s", offRec.Code, offRec.Body.String())
	}
	var report sshcore.ProbeReport
	if err := json.Unmarshal(offRec.Body.Bytes(), &report); err != nil || report.OK || report.FailedStage != "route" || report.Error == "" {
		t.Fatalf("unexpected ProbeReport for unknown peer: err=%v report=%+v", err, report)
	}
}
