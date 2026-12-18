package connsvc

import (
	"context"
	"errors"
	"net"
	"net/http"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

func TestHTTPMaintenanceUsesCurrentBypassPreferences(t *testing.T) {
	var dialBypass []bool
	s := newHTTPContractService(t, Hooks{
		Caps: conn.PlatformCaps{BypassTUN: true},
		DialTCP: func(_ context.Context, _, _ string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			dialBypass = append(dialBypass, opts.Bypass)
			return nil, bypass.Bound{}, errors.New("test stops before handshake")
		},
	})
	probe := httpGolden[conn.TestRequest](t, "test.request")
	deploy := httpGolden[conn.DeployKeyRequest](t, "deploy-key.request")
	deploy.Target = probe.Target
	for _, tc := range []struct {
		name  string
		prefs conn.Preferences
		want  bool
	}{
		{"per-host on", conn.Preferences{PerHost: map[string]proto.BypassOverride{probe.Target.ServerID: proto.BypassOn}}, true},
		{"per-host off", conn.Preferences{BypassTUN: true, PerHost: map[string]proto.BypassOverride{probe.Target.ServerID: proto.BypassOff}}, false},
		{"global on", conn.Preferences{BypassTUN: true}, true},
		{"global off", conn.Preferences{}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			res := requestHTTP(t, s, http.MethodPut, "preferences", marshalHTTPFixture(t, tc.prefs))
			if res.Code != http.StatusOK {
				t.Fatalf("update preferences: %d %s", res.Code, res.Body)
			}
			for _, op := range []struct {
				path    string
				request any
			}{{"test", probe}, {"deploy-key", deploy}} {
				dialBypass = nil
				res := requestHTTP(t, s, http.MethodPost, op.path, marshalHTTPFixture(t, op.request))
				if res.Code != http.StatusOK || len(dialBypass) != 1 || dialBypass[0] != tc.want {
					t.Errorf("%s: HTTP %d, dial bypass %v, want [%t]: %s", op.path, res.Code, dialBypass, tc.want, res.Body)
				}
			}
		})
	}
}

func TestHTTPProbeReportsUnavailableMeshRoute(t *testing.T) {
	s := newHTTPContractService(t, Hooks{PeerLookup: func(string) (conn.PeerRouteState, bool) {
		return conn.PeerRouteState{}, false
	}})
	request := conn.TestRequest{Target: conn.ConnectionTarget{
		PeerNodeID: "offline", PeerService: proto.PeerServiceHostSSH, Username: "example",
	}}
	res := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, request))
	report := decodeHTTPContract[conn.TestResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || report.OK || report.FailedStage != "route" || len(report.Stages) != 1 ||
		report.Stages[0].Name != "route" || report.Stages[0].Status != "failed" ||
		report.Engine != "" || report.EngineReasons == nil || len(report.EngineReasons) != 0 {
		t.Fatalf("expected failed route diagnostic: %d %s", res.Code, res.Body)
	}
}
