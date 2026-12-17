package connsvc

import (
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestHelloRequiresExplicitClientKind(t *testing.T) {
	svc := newHTTPContractService(t, Hooks{})
	for _, instance := range []string{"", "caller"} {
		for _, kind := range []string{"", " ", "/1", "unknown", "app,cli"} {
			req := httptest.NewRequest(http.MethodGet, "/v1/conn/hello", nil)
			req.Header.Set(proto.ControlProtocolHeader, proto.ControlProtocolVersion)
			if instance != "" {
				req.Header.Set(proto.ControlInstanceHeader, instance)
			}
			if kind != "" {
				req.Header.Set(proto.ControlClientHeader, kind)
			}
			res := httptest.NewRecorder()
			svc.Handler().ServeHTTP(res, req)
			if res.Code != http.StatusBadRequest || decodeHTTPContract[conn.APIError](t, res.Body.Bytes()).Code != conn.ErrCodeInvalidRequest {
				t.Errorf("instance %q client %q: got %d, want invalidRequest", instance, kind, res.Code)
			}
		}
	}
}

func TestControlProtocolHello(t *testing.T) {
	svc := newHTTPContractService(t, Hooks{ClientVersion: "fixture", AgentCapabilities: func() []string { return []string{"pty.hosted", "test.agent"} }})
	for _, tc := range []struct {
		name             string
		headers          []string
		status           int
		target, required string
	}{
		{"absent", nil, 412, "app", "2.0"},
		{"empty", []string{""}, 400, "", ""},
		{"bad", []string{"1.X"}, 400, "", ""},
		{"multiple", []string{"2.0", "2.0"}, 400, "", ""},
		{"old-client", []string{"1.0"}, 412, "app", "2.0"},
		{"old-daemon", []string{"3.0"}, 412, "localNetd", "3.0"},
		{"current", []string{"2.0"}, 200, "", ""},
		{"patch", []string{"2.0.1"}, 200, "", ""},
		{"degraded", []string{"2.2"}, 200, "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "/v1/conn/hello", nil)
			for _, header := range tc.headers {
				req.Header.Add("AirTTY-Protocol", header)
			}
			req.Header.Set("AirTTY-Client", "cli/0.0")
			res := httptest.NewRecorder()
			svc.Handler().ServeHTTP(res, req)
			if res.Code != tc.status || res.Header().Get("AirTTY-Instance") != svc.events.epoch {
				t.Fatalf("hello response = %d %v %s", res.Code, res.Header(), res.Body)
			}
			if res.Code == http.StatusOK {
				hello := decodeHTTPContract[proto.ControlHello](t, res.Body.Bytes())
				if hello.InstanceID != svc.events.epoch || hello.Protocol.ClientKind != "netd" ||
					hello.Protocol.ClientVersion != "fixture" || hello.Protocol.ProtocolVersion != proto.ControlProtocolVersion ||
					hello.Protocol.MinProtocolVersion != proto.ControlMinProtocolVersion ||
					!slices.Equal(hello.Protocol.Capabilities, append(proto.ControlCapabilities(), "test.agent")) {
					t.Fatalf("invalid hello: %+v", hello)
				}
			} else {
				api := decodeHTTPContract[conn.APIError](t, res.Body.Bytes())
				if api.Stage != conn.StageChannel || api.Retryable {
					t.Fatalf("unexpected error: %+v", api)
				}
				if tc.target != "" {
					if api.Code != conn.ErrCodeUpgradeRequired || api.Upgrade == nil || api.Upgrade.Target != tc.target || api.Upgrade.RequiredVersion != tc.required {
						t.Fatalf("wrong upgrade: %s", res.Body)
					}
				} else if api.Code != conn.ErrCodeInvalidRequest || api.Reason != "malformedProtocolHeader" || api.Upgrade != nil {
					t.Fatalf("wrong malformed response: %s", res.Body)
				}
			}
			t.Logf("GET %s AirTTY-Protocol=%q -> %d %s", req.URL.Path, req.Header.Values("AirTTY-Protocol"), res.Code, res.Body)
		})
	}
}
