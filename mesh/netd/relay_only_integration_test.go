package netd

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestRelayOnlyTwoPeersWithReachableLAN(t *testing.T) {
	var packets atomic.Int64
	relay := startMockRelayServer(t, &packets)
	owner := proto.UserInfo{ID: "relay-only-owner", Username: "alice", Role: proto.RoleUser}
	start := func(value string, directOnly bool) *Daemon {
		t.Helper()
		t.Setenv("AIRTTY_DEBUG_RELAY_ONLY", value)
		dir := t.TempDir()
		if err := saveNetPreferences(dir, proto.NetPreferences{DirectOnly: directOnly}); err != nil {
			t.Fatal(err)
		}
		d, err := NewDaemon(t.Context(), Config{StateDir: dir, LANMulticastPort: -1})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if err := d.Close(); err != nil {
				t.Errorf("close daemon: %v", err)
			}
		})
		if err := d.Start(); err != nil {
			t.Fatal(err)
		}
		d.SetOwnerUserForTest(owner)
		d.magicsock.ConfigureRelay(relay.URL, "test-token", d.SelfNodeID())
		if _, err := d.magicsock.ensureRelayConnected(); err != nil {
			t.Fatalf("connect to relay: %v", err)
		}
		return d
	}

	// Only A overrides DirectOnly. Clearing the environment for B must not change A.
	a := start("1", true)
	b := start("", false)
	address := func(d *Daemon) *net.UDPAddr {
		return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: d.UDPPort()}
	}
	node := func(d *Daemon) proto.NodeInfo {
		return proto.NodeInfo{
			ID: d.SelfNodeID(), OwnerUserID: owner.ID, PublicKey: d.SelfPublicKeyBase64(),
			Online: true, NATType: proto.NATEasyCone,
			Endpoints: []proto.CandidateEndpoint{{Addr: address(d).String(), Kind: "lan"}},
		}
	}
	a.UpsertPeer(node(b))
	b.UpsertPeer(node(a))
	state, ok := a.PeerRouteState(b.SelfNodeID())
	if !ok || !state.Relay || !state.LAN || !a.GetNetPreferences().DirectOnly {
		t.Fatalf("expected relay and LAN candidates with DirectOnly preserved, got %+v", state)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	assertRelay := func(label string, from, to *Daemon) {
		t.Helper()
		before := packets.Load()
		status, err := from.PingPeer(ctx, to.SelfNodeID())
		if err != nil {
			t.Fatalf("ping over relay: %v", err)
		}
		if status.Route == nil || status.Route.Kind != proto.RouteMeshRelay {
			t.Fatalf("route = %+v, want meshRelay", status.Route)
		}
		forwarded := packets.Load() - before
		if forwarded == 0 {
			t.Fatal("ping did not traverse the WebSocket relay")
		}
		t.Logf("%s route.kind=%s forwarded=%d", label, status.Route.Kind, forwarded)
	}
	assertRelay("A to B", a, b)
	assertRelay("B to A", b, a)
	if _, err := a.UpgradePeerToDirect(ctx, b.SelfNodeID()); !errors.Is(err, errDirectDisabled) {
		t.Fatalf("explicit upgrade = %v", err)
	}
	assertRelay("A to B after upgrade attempt", a, b)
	for _, pair := range [][2]*Daemon{{a, b}, {b, a}} {
		if addr, _, ok := pair[0].magicsock.VerifiedUDPAddr(pair[1].SelfNodeID(), 0); ok || addr != nil {
			t.Fatalf("unexpected direct path from %s to %v", pair[0].SelfNodeID(), addr)
		}
	}
}
