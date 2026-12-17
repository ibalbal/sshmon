package netd

import (
	"encoding/json"
	"net"
	"net/http"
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
		linkType:   linkDirect,
		pathTier:   2,
		remoteUDP:  wanAddr,
		remoteAddr: wanAddr.String(),
	}
	d.activeConns["peer-active-lan-tier0"] = &peerConnEntry{
		linkType:   linkDirect,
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
	req := conn.TicketRequest{Kind: conn.StreamKindMonitor, Target: conn.ConnectionTarget{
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
	const peerID = "peer"
	openedAt := time.Date(2026, 12, 12, 2, 0, 0, 0, time.UTC)
	measuredAt := openedAt.Add(time.Second)
	addr := &net.UDPAddr{IP: net.ParseIP("192.168.10.8"), Port: 41829}
	ms := &MagicSock{peers: map[string]*peerDirectState{
		peerID: {
			lastRTTAddr: addr, lastRTTAt: measuredAt,
			rttNano: int64(400 * time.Microsecond), // a positive sub-ms RTT rounds to 1ms
		},
	}}
	ms.boundIfIdx4.Store(-1)
	ms.boundIfIdx6.Store(-1)
	d := &Daemon{
		magicsock: ms,
		peers:     map[string]proto.NodeInfo{peerID: {ID: peerID}},
		activeConns: map[string]*peerConnEntry{
			peerID: {linkType: linkDirect, remoteAddr: addr.String(), remoteUDP: addr, observedAt: openedAt},
		},
		peerMeta: map[string]*peerRuntimeMeta{peerID: {
			linkType: linkRelay, remoteAddr: "198.51.100.20:41829", lastError: "previous error",
		}},
	}
	status := d.GetPeerStatus(peerID)
	route := status.Route
	if route == nil || route.Validate() != nil || route.Kind != proto.RouteLAN ||
		route.Engine != proto.EngineNetd || route.PeerService != proto.PeerServicePeer ||
		len(route.Via) != 0 || route.RTTms != 1 || !route.ObservedAt.Equal(measuredAt) ||
		route.BypassTUN || route.Interface != "" || status.RemoteAddr != addr.String() || status.LastError != "previous error" {
		t.Fatalf("unexpected LAN status: %+v, route: %+v", status, route)
	}
	forward := (&managedLocalForward{peerNodeID: peerID}).status(d)
	if forward.Route == nil || forward.Route.Kind != route.Kind || !forward.Route.ObservedAt.Equal(route.ObservedAt) {
		t.Fatalf("local forward reported a different peer route: %+v", forward)
	}

	const relayAddr = "198.51.100.20:41829"
	d.activeConns[peerID] = &peerConnEntry{linkType: linkRelay, remoteAddr: relayAddr, observedAt: openedAt}
	d.peerMeta[peerID].rttLink, d.peerMeta[peerID].rttAddr = linkRelay, relayAddr
	d.peerMeta[peerID].rttMillis, d.peerMeta[peerID].rttUpdatedAt = 42, measuredAt
	relay := d.GetPeerStatus(peerID).Route
	if relay == nil || relay.Validate() != nil || relay.Kind != proto.RouteMeshRelay ||
		len(relay.Via) != 0 || relay.RTTms != 42 || !relay.ObservedAt.Equal(measuredAt) {
		t.Fatalf("unexpected relay route: %+v", relay)
	}

	delete(d.activeConns, peerID)
	disconnected := d.GetPeerStatus(peerID)
	if disconnected.Route != nil || disconnected.RemoteAddr != relayAddr || disconnected.LastError != "previous error" {
		t.Fatalf("expected route nil and diagnostic fields retained, got %+v", disconnected)
	}
	for _, value := range []any{disconnected, (&managedLocalForward{peerNodeID: peerID}).status(d)} {
		raw, err := json.Marshal(value)
		if err != nil {
			t.Fatal(err)
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(raw, &fields); err != nil {
			t.Fatal(err)
		}
		if string(fields["route"]) != "null" || fields["linkType"] != nil || fields["rttMillis"] != nil || fields["rttUpdatedAt"] != nil {
			t.Fatalf("expected only a null route, got %s", raw)
		}
	}
}
