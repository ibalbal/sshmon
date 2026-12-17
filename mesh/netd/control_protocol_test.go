package netd

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

type controlTestTransport struct{ *http.Transport }

func (tr controlTestTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	req := r.Clone(r.Context())
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	return tr.Transport.RoundTrip(req)
}

func controlTestRequest(method, target string, body io.Reader) *http.Request {
	req := httptest.NewRequest(method, target, body)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	return req
}

func TestControlProtocolAfterAuthentication(t *testing.T) {
	d := &Daemon{cfg: Config{StateDir: t.TempDir()}, controlToken: "fixture"}
	if err := d.startConnectionService(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Service.Close)
	server := httptest.NewServer(d.controlTokenMiddleware(d.ControlHandler()))
	t.Cleanup(server.Close)
	instance := d.Service.ControlHello().InstanceID
	request := func(path string, authenticated, versioned bool) *http.Response {
		t.Helper()
		req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, server.URL+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		if authenticated {
			req.Header.Set(controlTokenHeader, d.controlToken)
		}
		if versioned {
			req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
			req.Header.Set(proto.ControlClientHeader, "app")
		}
		resp, err := server.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { resp.Body.Close() })
		if instance == "" || resp.Header.Get("AirTTY-Instance") != instance {
			t.Fatalf("%s missing instance header", path)
		}
		return resp
	}
	if resp := request("/v1/status", false, false); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("authentication must run first: %v", resp.Status)
	}
	for _, path := range []string{
		"/v1/status", "/v1/agent/status", "/v1/conn", "/v1/conn/hello", "/v1/conn/events", "/v1/conn/stream/pty",
		"/v1/conn/pty-sessions", "/v1/worktrees", "/v1/runs", "/v1/unknown",
	} {
		resp := request(path, true, false)
		var api conn.APIError
		if err := json.NewDecoder(resp.Body).Decode(&api); err != nil ||
			resp.StatusCode != http.StatusPreconditionFailed || api.Code != conn.ErrCodeUpgradeRequired ||
			api.Upgrade == nil || api.Upgrade.Target != "app" || api.Retryable {
			t.Fatalf("%s without version = %s %+v (%v)", path, resp.Status, api, err)
		}
		t.Logf("GET %s AirTTY-Protocol absent -> %d %s(%s)", path, resp.StatusCode, api.Code, api.Upgrade.Target)
	}
	resp := request("/v1/conn/hello", true, true)
	var hello proto.ControlHello
	if err := json.NewDecoder(resp.Body).Decode(&hello); err != nil ||
		resp.StatusCode != http.StatusOK || hello.InstanceID != instance || hello.Protocol.ClientVersion != DaemonVersion ||
		!slices.Equal(hello.Protocol.Capabilities, proto.ControlCapabilities()) {
		t.Fatalf("daemon hello = %s %+v (%v)", resp.Status, hello, err)
	}
	if resp := request("/v1/unknown", true, true); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("unknown authenticated route: %s", resp.Status)
	}
	// The exact helper paths reach their own authentication without either
	// a control token or a protocol header.
	for _, path := range []string{openssh.InternalAskpassPath, openssh.InternalDialPath} {
		method := http.MethodGet
		if path == openssh.InternalAskpassPath {
			method = http.MethodPost
		}
		req, err := http.NewRequestWithContext(t.Context(), method, server.URL+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		resp, err := server.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var api conn.APIError
		if err := json.NewDecoder(resp.Body).Decode(&api); err != nil || resp.StatusCode != http.StatusUnauthorized || api.Message != "missing or invalid SSH helper token" {
			t.Fatalf("helper boundary %s: %s %+v (%v)", path, resp.Status, api, err)
		}
	}
}
