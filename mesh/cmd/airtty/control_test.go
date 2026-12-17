package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

func cliHello() proto.ControlHello {
	return proto.ControlHello{InstanceID: "cli-test", Protocol: proto.ControlProtocolHandshake("netd", "test", proto.ControlCapabilities()...)}
}

func mockNegotiatedClient(next *http.Client) *http.Client {
	return &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path == helloPath {
			rec := httptest.NewRecorder()
			rec.Header().Set("AirTTY-Instance", "cli-test")
			if err := json.NewEncoder(rec).Encode(cliHello()); err != nil {
				return nil, err
			}
			return rec.Result(), nil
		}
		res, err := next.Transport.RoundTrip(r)
		if err == nil {
			if res.Header == nil {
				res.Header = make(http.Header)
			}
			res.Header.Set("AirTTY-Instance", "cli-test")
		}
		return res, err
	})}
}

func TestAirTTYCLIControlNegotiation(t *testing.T) {
	for _, tc := range []struct {
		mode        string
		want, count int
		message     string
	}{
		{"success", 0, 2, ""}, {"old", 5, 1, "this device"}, {"missing", 5, 1, "this device"}, {"404", 5, 1, "this device"},
		{"app", 5, 1, "CLI"}, {"peerNetd", 5, 2, "remote device"}, {"restarted", 4, 2, "changed"},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			var requests []string
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				requests = append(requests, r.URL.Path)
				version, client := r.Header.Get("AirTTY-Protocol"), r.Header.Get("AirTTY-Client")
				t.Logf("CLI %s %s AirTTY-Protocol: %s AirTTY-Client: %s", r.Method, r.URL.RequestURI(), version, client)
				if version != proto.ControlProtocolVersion || client != "cli/"+cliVersion || r.Header.Get(controlTokenHeader) != "secret" {
					t.Error("invalid control headers")
				}
				w.Header().Set("AirTTY-Instance", "cli-test")
				if tc.mode == "app" || (tc.mode == "peerNetd" && r.URL.Path != helloPath) {
					w.WriteHeader(412)
					stage := "channel"
					if tc.mode == "peerNetd" {
						stage = "peer"
					}
					if err := json.NewEncoder(w).Encode(map[string]any{"code": "upgradeRequired", "message": "upgrade", "retryable": false, "stage": stage, "upgrade": proto.Upgrade{Target: tc.mode, RequiredVersion: "1.0"}}); err != nil {
						t.Error(err)
					}
					return
				}
				if r.URL.Path == helloPath {
					if r.URL.RawQuery != "" || r.Method != "GET" {
						t.Error("invalid hello")
					}
					hello := cliHello()
					switch tc.mode {
					case "404":
						http.NotFound(w, r)
						return
					case "old":
						hello.Protocol.ProtocolVersion = "0.9"
						hello.Protocol.MinProtocolVersion = "0.9"
					case "missing":
						hello.Protocol.Capabilities = hello.Protocol.Capabilities[1:]
					}
					if err := json.NewEncoder(w).Encode(hello); err != nil {
						t.Error(err)
					}
					return
				}
				if tc.mode == "restarted" {
					w.Header().Set("AirTTY-Instance", "replacement")
				}
				if err := json.NewEncoder(w).Encode(map[string]any{"sessions": []string{}}); err != nil {
					t.Error(err)
				}
			}))
			var out bytes.Buffer
			code := run(context.Background(), []string{"term", "list", "--on", "node", "--control-url", server.URL, "--control-token", "secret", "--json"}, cliDeps{stdout: &out})
			server.Close()
			if code != tc.want || len(requests) != tc.count || requests[0] != helloPath || !strings.Contains(out.String(), tc.message) || (tc.want == 5 && !strings.Contains(out.String(), "upgradeRequired")) {
				t.Fatalf("exit=%d requests=%v output=%s", code, requests, out.String())
			}
		})
	}
}
