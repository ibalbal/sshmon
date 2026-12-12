package netd

import (
	"context"
	"errors"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
)

func TestConnServiceHooksUnavailableDaemon(t *testing.T) {
	for name, resolve := range map[string]func() (*Daemon, error){
		"absent": func() (*Daemon, error) { return nil, nil },
		"failed": func() (*Daemon, error) { return &Daemon{}, errors.New("cannot start Mesh") },
	} {
		t.Run(name, func(t *testing.T) {
			hooks := ConnServiceHooks(resolve, connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
			if id := hooks.SelfNodeID(); id != "" {
				t.Fatalf("unexpected local Mesh node: %q", id)
			}
			if state, ok := hooks.PeerLookup("peer"); ok || state != (conn.PeerRouteState{}) {
				t.Fatalf("unexpected peer route: %+v, found=%v", state, ok)
			}

			ctx := context.Background()
			if c, err := hooks.DialPeerSubnet(ctx, "peer", "192.0.2.1:22"); c != nil || !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("subnet dial: conn=%v, error=%v", c, err)
			}
			if c, err := hooks.DialPeerHostSSH(ctx, "peer"); c != nil || !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("host SSH dial: conn=%v, error=%v", c, err)
			}
			if route, err := hooks.ProbePeer(ctx, "peer"); route.Kind != "" || !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("peer probe: route=%+v, error=%v", route, err)
			}
			if status, err := hooks.StartLocalForward(ctx, "peer", 8080, 0); status.ID != "" || !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("peer forward start: status=%+v, error=%v", status, err)
			}
			if err := hooks.StopLocalForward("missing", 0); !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("peer forward stop: %v", err)
			}
			if statuses := hooks.ListLocalForwards("peer"); len(statuses) != 0 {
				t.Fatalf("peer forward list: %+v", statuses)
			}
			req := proto.StreamOpenRequest{Kind: proto.StreamPeerPTY}
			if stream, _, err := hooks.OpenPeerStream(ctx, "peer", req); stream != nil || !errors.Is(err, errMeshNotConnected) {
				t.Fatalf("peer stream: stream=%v, error=%v", stream, err)
			}
			route := hooks.PeerStreamRoute("peer", nil, proto.StreamOpenResponse{RouteKind: proto.RouteMeshRelay})
			if err := route.Validate(); err != nil || route.Kind != proto.RouteMeshRelay || route.RTTms != -1 {
				t.Fatalf("peer stream route fallback: %+v, error=%v", route, err)
			}
			if ch, stop := hooks.WatchPeerStreamUpgrade("peer", nil); ch != nil || stop != nil {
				t.Fatal("unavailable Mesh offered a peer upgrade subscription")
			}
		})
	}
}

func TestConnServiceHooksResolveReplacementDaemon(t *testing.T) {
	var current *Daemon
	hooks := ConnServiceHooks(func() (*Daemon, error) { return current, nil }, connsvc.Hooks{})
	for _, id := range []string{"first", "second"} {
		current = &Daemon{identity: &persistedIdentity{NodeID: id}}
		if got := hooks.SelfNodeID(); got != id {
			t.Fatalf("local Mesh node = %q, want %q", got, id)
		}
	}
}
