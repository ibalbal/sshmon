package connsvc

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestHTTPNativeMeshMaintenanceGoldens(t *testing.T) {
	shape := httpGolden[conn.TestResponse](t, "test.mesh.response")
	forwardShape := httpGolden[conn.ForwardsSyncResponse](t, "forwards.sync.mesh.response")
	online, listener := true, false
	starts, stops := 0, 0
	s := newHTTPContractService(t, Hooks{
		PeerLookup: func(string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Direct: online}, true
		},
		ProbePeer: func(context.Context, string) (proto.RouteInfo, error) {
			return *shape.Route, nil
		},
		StartLocalForward: func(_ context.Context, peerID string, remotePort, localPort int) (proto.LocalForwardStatus, error) {
			if peerID != "native-test-peer" || remotePort != 80 || localPort != 8080 || listener {
				t.Fatalf("unexpected native listener start: %s %d %d", peerID, remotePort, localPort)
			}
			starts++
			listener = true
			return proto.LocalForwardStatus{ID: "netd-listener"}, nil
		},
		ListLocalForwards: func(string) []proto.LocalForwardStatus {
			if !listener {
				return nil
			}
			return []proto.LocalForwardStatus{{
				ID: "netd-listener", BindAddr: forwardShape.Statuses[0].BoundAddress,
				ActiveConnections: forwardShape.Statuses[0].ActiveConnections,
			}}
		},
		StopLocalForward: func(id string, port int) error {
			if id != "netd-listener" || port != 0 || !listener {
				t.Fatalf("unexpected native listener stop: %s %d", id, port)
			}
			stops++
			listener = false
			return nil
		},
	})
	target := conn.ConnectionTarget{ServerID: "native-test-peer", PeerNodeID: "native-test-peer", PeerService: proto.PeerServicePeer}
	test := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{Target: target}))
	got := assertHTTPGolden[conn.TestResponse](t, test, http.StatusOK, "test.mesh")
	if !got.OK || got.Authenticated || got.Route == nil || got.Route.Engine != proto.EngineNetd ||
		!slices.Equal(got.EngineReasons, []conn.EngineReason{conn.EngineReasonMeshPeer}) {
		t.Fatalf("Mesh probe: %+v", got)
	}
	rule := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request").Rules[0]
	sync := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: []sshcore.PortForwardRule{rule}}
	for i := 0; i < 2; i++ {
		resp := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, sync))
		report := assertHTTPGolden[conn.ForwardsSyncResponse](t, resp, http.StatusOK, "forwards.sync.mesh")
		if !report.OK || !slices.Equal(report.Statuses, forwardShape.Statuses) || starts != 1 {
			t.Fatalf("Mesh sync: %+v, %d start(s)", report, starts)
		}
	}
	// A listener remains observable and removable while its peer is offline.
	online = false
	status := requestHTTP(t, s, http.MethodGet, "forwards/status?serverId="+url.QueryEscape(target.ServerID), nil)
	current := assertHTTPGolden[conn.ForwardsStatusResponse](t, status, http.StatusOK, "forwards.status")
	if !slices.Equal(current.Statuses, forwardShape.Statuses) {
		t.Fatalf("offline Mesh forward status: %+v", current)
	}
	clear := conn.ForwardsSyncRequest{ServerID: target.ServerID, Rules: []sshcore.PortForwardRule{}}
	resp := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, clear))
	cleared := decodeHTTPContract[conn.ForwardsSyncResponse](t, resp.Body.Bytes())
	if resp.Code != http.StatusOK || !cleared.OK || len(cleared.Statuses) != 0 || stops != 1 || listener {
		t.Fatalf("Mesh clear: %d %+v, %d stop(s)", resp.Code, cleared, stops)
	}
	for _, online = range []bool{true, false} {
		resp := requestHTTP(t, s, http.MethodPost, "deploy-key", marshalHTTPFixture(t, conn.DeployKeyRequest{Target: target}))
		failure := assertHTTPGolden[conn.APIError](t, resp, http.StatusBadRequest, "deploy-key.mesh")
		if failure.Code != conn.ErrCodeInvalidRequest ||
			!slices.Equal(failure.EngineReasons(), []conn.EngineReason{conn.EngineReasonMeshPeer}) {
			t.Fatalf("Mesh deploy-key: %+v", failure)
		}
	}
}
