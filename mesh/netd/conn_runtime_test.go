package netd

import (
	"net"
	"net/http"
	"reflect"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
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
	if err := d.startConnectionService(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Service.Close)
	req := conn.TicketRequest{Kind: conn.StreamKindMonitor, Target: conn.Target{
		PeerNodeID: "peer-lan-cand", PeerService: proto.PeerServiceHostSSH, Username: "alice",
	}}
	var ticket conn.TicketResponse
	connControlJSON(t, d.Service.Handler(), http.MethodPost, "ticket", req, http.StatusOK, &ticket)
	steps := ticket.Plan.Candidates
	if len(steps) == 0 || steps[0].Kind != proto.RouteLAN ||
		steps[0].Engine != proto.EngineNetd || steps[0].PeerService != proto.PeerServicePeer {
		t.Fatalf("expected monitor offload over LAN netd/peer, got %+v", steps)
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
