package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"sshmon/mesh/agent/transport"
	"sshmon/mesh/sandbox"
)

type roundTripHandler struct {
	handler http.Handler
}

func (rt roundTripHandler) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.handler.ServeHTTP(rec, req)
	return rec.Result(), nil
}

type mockCLISandboxRunner struct{}

func (mockCLISandboxRunner) LookPath(file string) (string, error) {
	if file == "docker" {
		return "/usr/local/bin/docker", nil
	}
	return "", fmt.Errorf("missing %s", file)
}

func (mockCLISandboxRunner) Run(_ context.Context, name string, args ...string) ([]byte, []byte, error) {
	if name == "/usr/local/bin/docker" && len(args) > 0 && args[0] == "version" {
		return []byte("27.5.0\n"), nil, nil
	}
	if name == "/usr/local/bin/docker" && len(args) > 0 && args[0] == "ps" {
		return []byte(`{"ID":"sb-1","Names":"airtty-demo","Image":"alpine:3.20","Status":"Up 5m","Labels":"airtty.sandbox=true","CreatedAt":"2026-12-07T10:00:00Z"}` + "\n"), nil, nil
	}
	return nil, nil, nil
}

func TestCLIEcosystemTranscriptAndSandbox(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/agent/sessions/", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(controlTokenHeader) != "ctrl-tok" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if r.URL.Path != "/v1/agent/sessions/sess:1/transcript" {
			http.Error(w, "bad path: "+r.URL.Path, http.StatusNotFound)
			return
		}
		if r.URL.Query().Get("sinceSeq") != "5" || r.URL.Query().Get("limit") != "20" {
			http.Error(w, "unexpected query: "+r.URL.RawQuery, http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(transport.TranscriptSlice{
			SessionID: "sess:1",
			Transport: transport.TransportACP,
			NextSeq:   6,
			Truncated: false,
			Entries: []transport.StructuredEntry{{
				Seq: 6, SessionID: "sess:1", AdapterID: "agy",
				Kind: transport.EntryAssistantText, Title: "Assistant",
				BodyRedacted: "All tests pass", Status: transport.StatusOK,
				OccurredAtUnixMs: 1700000000000,
			}},
		})
	})
	mux.HandleFunc("/v1/sandbox/backends", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"backends": []sandbox.BackendStatus{{Kind: sandbox.BackendDocker, DisplayName: "Docker", Available: true, Version: "27.5.0"}},
		})
	})
	mux.HandleFunc("/v1/sandbox/plan", func(w http.ResponseWriter, r *http.Request) {
		var req sandbox.PlanRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		rep, _ := sandbox.Plan(req)
		_ = json.NewEncoder(w).Encode(rep)
	})
	mux.HandleFunc("/v1/sandbox/instances", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"instances": []sandbox.InstanceInfo{{ID: "sb-remote", Backend: sandbox.BackendDocker, Name: "demo", Image: "alpine:3.20", Status: "Up"}},
		})
	})

	client := &http.Client{Transport: roundTripHandler{handler: mux}}
	runWithDaemon := func(args ...string) (int, cliEnvelope, string) {
		t.Helper()
		var out, errBuf bytes.Buffer
		code := run(context.Background(), args, cliDeps{
			stdout:     &out,
			stderr:     &errBuf,
			httpClient: mockNegotiatedClient(client),
			getenv: func(k string) string {
				switch k {
				case envControlURL:
					return "http://127.0.0.1:41999"
				case envControlToken:
					return "ctrl-tok"
				}
				return ""
			},
		})
		return code, decodeEnvelope(t, out.String()), out.String()
	}

	// 1. transcript happy path.
	code, env, raw := runWithDaemon("transcript", "sess:1", "--since", "5", "--limit", "20", "--json")
	if code != exitOK || !env.OK || !strings.Contains(raw, "All tests pass") {
		t.Fatalf("transcript failed: code=%d env=%+v raw=%s", code, env, raw)
	}
	// Invalid sessionId -> exitUsage.
	if code, env, _ := runWithDaemon("transcript", "../etc", "--json"); code != exitUsage || env.OK {
		t.Fatalf("expected exitUsage on traversal sessionId, got %d %+v", code, env)
	}
	// Missing daemon -> exitUnavailable.
	{
		var out bytes.Buffer
		c := run(context.Background(), []string{"transcript", "sess-1", "--json"}, cliDeps{stdout: &out})
		if c != exitUnavailable {
			t.Fatalf("expected exitUnavailable without daemon, got %d", c)
		}
	}

	// 2. sandbox probe|plan|list via daemon control API.
	ws := t.TempDir()
	if code, env, raw := runWithDaemon("sandbox", "probe", "--json"); code != exitOK || !env.OK || !strings.Contains(raw, "27.5.0") {
		t.Fatalf("sandbox probe via daemon failed: %d %s", code, raw)
	}
	if code, env, raw := runWithDaemon("sandbox", "plan", "--backend", "docker", "--workspace", ws, "--image", "alpine:3.20", "--json"); code != exitOK || !env.OK || !strings.Contains(raw, `"allowed":true`) {
		t.Fatalf("sandbox plan via daemon failed: %d %s", code, raw)
	}
	if code, env, raw := runWithDaemon("sandbox", "plan", "--backend", "docker", "--workspace", ws, "--image", "--privileged", "--fail-on-block", "--json"); code != exitDenied || !env.OK {
		t.Fatalf("expected exitDenied for blocked plan with --fail-on-block, got code=%d env=%+v raw=%s", code, env, raw)
	}
	if code, env, raw := runWithDaemon("sandbox", "list", "--json"); code != exitOK || !env.OK || !strings.Contains(raw, "sb-remote") {
		t.Fatalf("sandbox list via daemon failed: %d %s", code, raw)
	}

	// 3. sandbox probe|list offline fallback with mock runner.
	prevRunner := sandboxCommandRunner
	sandboxCommandRunner = mockCLISandboxRunner{}
	t.Cleanup(func() { sandboxCommandRunner = prevRunner })
	{
		var out bytes.Buffer
		c := run(context.Background(), []string{"sandbox", "probe", "--json"}, cliDeps{stdout: &out})
		if c != exitOK || !strings.Contains(out.String(), "27.5.0") {
			t.Fatalf("offline sandbox probe failed: %d %s", c, out.String())
		}
		out.Reset()
		c = run(context.Background(), []string{"sandbox", "list", "--json"}, cliDeps{stdout: &out})
		if c != exitOK || !strings.Contains(out.String(), "sb-1") {
			t.Fatalf("offline sandbox list failed: %d %s", c, out.String())
		}
	}

	// Invalid backend rejected.
	if code, _, _ := runWithDaemon("sandbox", "plan", "--backend", "invalid", "--json"); code != exitUsage {
		t.Fatalf("expected exitUsage on invalid backend, got %d", code)
	}
}

func TestCLIEcosystemAuditAndTeam(t *testing.T) {
	const bearerTok = "super_secret_cli_jwt_token_value"

	// Unconfigured server returns clear exitUnavailable.
	{
		var out bytes.Buffer
		if c := run(context.Background(), []string{"audit", "list", "--json"}, cliDeps{stdout: &out}); c != exitUnavailable || !strings.Contains(out.String(), "server_unconfigured") {
			t.Fatalf("expected server_unconfigured for audit list, got %d %s", c, out.String())
		}
		out.Reset()
		if c := run(context.Background(), []string{"team", "status", "--json"}, cliDeps{stdout: &out}); c != exitUnavailable || !strings.Contains(out.String(), "server_unconfigured") {
			t.Fatalf("expected server_unconfigured for team status, got %d %s", c, out.String())
		}
	}

	// Non-loopback plain http:// rejected.
	{
		var out bytes.Buffer
		c := run(context.Background(), []string{"team", "status", "--server-url", "http://example.com:8080", "--json"}, cliDeps{stdout: &out})
		if c != exitUnavailable || !strings.Contains(out.String(), "refusing insecure http") {
			t.Fatalf("expected insecure http rejected, got %d %s", c, out.String())
		}
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/teams", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+bearerTok {
			http.Error(w, "rejected "+r.Header.Get("Authorization"), http.StatusUnauthorized)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"teams": []cliTeamSummary{{ID: "team-1", Name: "Core", Slug: "core", MyRole: "owner", MemberCount: 3}},
		})
	})
	mux.HandleFunc("/api/v1/teams/team-1/audit", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("action") != "member.add" || r.URL.Query().Get("limit") != "15" {
			http.Error(w, "bad query: "+r.URL.RawQuery, http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"entries": []map[string]any{{
				"seq": 1234567, "action": "member.add", "actorUsername": "alice", "summaryRedacted": "added bob",
			}},
			"nextBeforeSeq": 1234566,
		})
	})
	mux.HandleFunc("/api/v1/teams/team-1/connectors", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"connectors": []map[string]any{{"provider": "slack", "configured": true}},
		})
	})
	mux.HandleFunc("/api/v1/teams/team-1/audit/verify", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"teamId": "team-1", "valid": true, "checkedCount": 2, "headSeq": 2,
		})
	})
	mux.HandleFunc("/api/v1/relays/recommended", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"relays": []map[string]any{{"regionCode": "us-west", "healthy": true, "weight": 100}},
		})
	})

	client := &http.Client{Transport: roundTripHandler{handler: mux}}
	deps := func(out *bytes.Buffer, tok string) cliDeps {
		return cliDeps{
			stdout:     out,
			httpClient: mockNegotiatedClient(client),
			getenv: func(k string) string {
				switch k {
				case envServerURL:
					return "http://127.0.0.1:48080"
				case envAccessToken:
					return tok
				}
				return ""
			},
		}
	}

	// audit list with auto-selected single team.
	var out bytes.Buffer
	code := run(context.Background(), []string{"audit", "list", "--action", "member.add", "--limit", "15", "--json"}, deps(&out, bearerTok))
	if code != exitOK || !strings.Contains(out.String(), "added bob") {
		t.Fatalf("audit list failed: code=%d out=%s", code, out.String())
	}

	// audit list explicit --team + limit validation.
	out.Reset()
	if c := run(context.Background(), []string{"audit", "list", "--team", "team-1", "--limit", "500", "--json"}, deps(&out, bearerTok)); c != exitUsage {
		t.Fatalf("expected exitUsage on limit > 200, got %d", c)
	}

	// team status with --team includes relays, connectors, auditVerify.
	out.Reset()
	code = run(context.Background(), []string{"team", "status", "--team", "team-1", "--json"}, deps(&out, bearerTok))
	if code != exitOK || !strings.Contains(out.String(), "us-west") || !strings.Contains(out.String(), `"auditVerify"`) || !strings.Contains(out.String(), `"connectors"`) {
		t.Fatalf("team status failed: code=%d out=%s", code, out.String())
	}

	// 401 maps to exitDenied AND scrubs bearer token from output.
	out.Reset()
	code = run(context.Background(), []string{"team", "status", "--json"}, deps(&out, "wrong-token"))
	if code != exitDenied {
		t.Fatalf("expected exitDenied on 401, got %d out=%s", code, out.String())
	}
	if strings.Contains(out.String(), "wrong-token") {
		t.Fatalf("token leaked in CLI error output: %s", out.String())
	}

	// audit list plain text preserves large integer seq without scientific notation (UseNumber).
	out.Reset()
	code = run(context.Background(), []string{"audit", "list", "--team", "team-1", "--action", "member.add", "--limit", "15"}, deps(&out, bearerTok))
	if code != exitOK || !strings.Contains(out.String(), "#1234567") || strings.Contains(out.String(), "e+06") {
		t.Fatalf("expected non-scientific seq #1234567 in human output, got code=%d out=%s", code, out.String())
	}

	// https://localhost:... classified as loopback (Proxy: nil per N10).
	if _, isLB, err := validateServerBaseURL("https://localhost:8443"); err != nil || !isLB {
		t.Fatalf("expected https://localhost:8443 classified as loopback, isLB=%t err=%v", isLB, err)
	}
	if tr, ok := newLocalhostLoopbackHTTPClient(0).Transport.(*http.Transport); !ok || tr.Proxy != nil {
		t.Fatalf("expected Proxy: nil on localhost loopback client")
	}

	// Also verify loopback transport enforces Proxy: nil (N10 invariant).
	tr := newLoopbackHTTPTransport()
	if tr.Proxy != nil {
		t.Fatalf("N10 violation: loopback transport must set Proxy: nil")
	}
}
