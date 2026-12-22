package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

// inProcessLoopbackRT invokes an http.Handler directly without binding any TCP
// socket, keeping all tests fully sandbox-safe.
type inProcessLoopbackRT struct {
	handler    http.Handler
	remoteAddr string
}

func (rt inProcessLoopbackRT) RoundTrip(req *http.Request) (*http.Response, error) {
	clone := req.Clone(req.Context())
	if rt.remoteAddr != "" {
		clone.RemoteAddr = rt.remoteAddr
	} else {
		clone.RemoteAddr = "127.0.0.1:42424"
	}
	rec := httptest.NewRecorder()
	rt.handler.ServeHTTP(rec, clone)
	return rec.Result(), nil
}

type errRoundTripper struct {
	err error
}

func (e errRoundTripper) RoundTrip(*http.Request) (*http.Response, error) {
	return nil, e.err
}

type rawRoundTripper struct {
	status int
	body   string
}

func (r rawRoundTripper) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{
		StatusCode: r.status,
		Header:     make(http.Header),
		Body:       io.NopCloser(strings.NewReader(r.body)),
	}, nil
}

func TestLoopbackTransportProxyIsNilN10(t *testing.T) {
	t.Setenv("HTTP_PROXY", "http://198.51.100.1:8080")
	t.Setenv("HTTPS_PROXY", "http://198.51.100.1:8443")

	tr := newLoopbackTransport()
	if tr.Proxy != nil {
		t.Fatal("N10 violated: loopback http.Transport.Proxy MUST be explicitly nil")
	}

	client := newLoopbackHTTPClient(5 * time.Second)
	ct, ok := client.Transport.(*http.Transport)
	if !ok || ct.Proxy != nil {
		t.Fatal("N10 violated: loopback http.Client transport Proxy MUST be nil")
	}

	// Ensure host proxy env vars remain completely untouched.
	if got := os.Getenv("HTTP_PROXY"); got != "http://198.51.100.1:8080" {
		t.Fatalf("HTTP_PROXY mutated to %q", got)
	}
	if got := os.Getenv("HTTPS_PROXY"); got != "http://198.51.100.1:8443" {
		t.Fatalf("HTTPS_PROXY mutated to %q", got)
	}
}

func TestHookBridgeRejectsNonLoopbackEndpoint(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--endpoint", "http://192.0.2.10:8080",
		"--session-id", "sess-1",
		"--cli", "claude",
		"--event", "approval.requested",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"toolName":"Bash","command":"ls"}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: func(k string) string {
			if k == "AIRTTY_HOOK_TOKEN" {
				return "tok"
			}
			return ""
		},
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("expected fail-closed exit 2, got %d (stderr=%s)", code, stderr.String())
	}
	var out bridgeDecisionOutput
	if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &out); err != nil {
		t.Fatalf("stdout not valid JSON: %q (%v)", stdout.String(), err)
	}
	if out.Allow || out.Decision != "deny" {
		t.Fatalf("expected deny output, got %+v", out)
	}
}

func TestHookBridgeApprovalAutoAllowAndExplicitDeny(t *testing.T) {
	broker := agent.NewBroker(agent.BrokerConfig{AuthToken: "hook-secret"})
	client := &http.Client{Transport: inProcessLoopbackRT{handler: broker}}
	env := func(k string) string {
		if k == "AIRTTY_HOOK_TOKEN" {
			return "hook-secret"
		}
		return ""
	}

	// Tier A auto-approve -> exit 0 + allow JSON.
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "sess-1",
		"--cli", "gemini",
		"--event", "approval.requested",
		"--timeout", "2s",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"toolName":"Bash","command":"go test ./..."}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: client,
	})
	if code != exitCodeAllow {
		t.Fatalf("Tier A got exit %d (stdout=%s stderr=%s)", code, stdout.String(), stderr.String())
	}
	lines := strings.Split(strings.TrimSuffix(stdout.String(), "\n"), "\n")
	if len(lines) != 1 {
		t.Fatalf("stdout must be compact single-line JSON, got %q", stdout.String())
	}
	var allowOut bridgeDecisionOutput
	if err := json.Unmarshal([]byte(lines[0]), &allowOut); err != nil {
		t.Fatalf("decode stdout: %v", err)
	}
	if !allowOut.Allow || allowOut.Decision != "allow" || allowOut.Status != proto.ApprovalAutoApproved {
		t.Fatalf("unexpected allow output: %+v", allowOut)
	}

	// Tier C timeout -> fail-closed exit 2 + deny JSON.
	stdout.Reset()
	stderr.Reset()
	code = run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "sess-1",
		"--cli", "agy",
		"--event", "approval.requested",
		"--timeout", "40ms",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"toolName":"Bash","command":"git push --force origin main"}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: client,
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("Tier C timeout got exit %d, want 2 (stdout=%s)", code, stdout.String())
	}
	var denyOut bridgeDecisionOutput
	if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &denyOut); err != nil {
		t.Fatalf("decode deny stdout: %v", err)
	}
	if denyOut.Allow || denyOut.Decision != "deny" || denyOut.Source != proto.DecisionTimeoutDeny {
		t.Fatalf("unexpected deny output: %+v", denyOut)
	}
}

func TestHookBridgeFailClosedOnNetworkAndMalformedErrors(t *testing.T) {
	env := func(k string) string {
		if k == "CUSTOM_TOKEN" {
			return "secret"
		}
		return ""
	}
	baseArgs := []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--token-env", "CUSTOM_TOKEN",
		"--session-id", "sess-1",
		"--cli", "codex",
		"--event", "approval.requested",
		"--timeout", "1s",
	}

	cases := []struct {
		name   string
		stdin  string
		client *http.Client
	}{
		{
			name:   "network failure",
			stdin:  `{"toolName":"Bash","command":"ls"}`,
			client: &http.Client{Transport: errRoundTripper{err: errors.New("connection refused")}},
		},
		{
			name:   "http 500 error",
			stdin:  `{"toolName":"Bash","command":"ls"}`,
			client: &http.Client{Transport: rawRoundTripper{status: 500, body: `{"error":"boom"}`}},
		},
		{
			name:   "malformed broker json",
			stdin:  `{"toolName":"Bash","command":"ls"}`,
			client: &http.Client{Transport: rawRoundTripper{status: 200, body: `not-json`}},
		},
		{
			name:   "invalid broker decision",
			stdin:  `{"toolName":"Bash","command":"ls"}`,
			client: &http.Client{Transport: rawRoundTripper{status: 200, body: `{"decision":{"approvalId":"a","allow":true,"source":"timeout_deny","decidedAtUnixMs":1}}`}},
		},
		{
			name:   "malformed stdin json",
			stdin:  `{bad`,
			client: &http.Client{Transport: rawRoundTripper{status: 200, body: `{}`}},
		},
		{
			name:   "empty stdin",
			stdin:  ``,
			client: &http.Client{Transport: rawRoundTripper{status: 200, body: `{}`}},
		},
		{
			name:   "missing toolName",
			stdin:  `{"command":"ls"}`,
			client: &http.Client{Transport: rawRoundTripper{status: 200, body: `{}`}},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run(context.Background(), baseArgs, bridgeDeps{
				stdin:  strings.NewReader(tc.stdin),
				stdout: &stdout,
				stderr: &stderr,
				getenv: env,
				client: tc.client,
			})
			if code != exitCodeDenyBlock {
				t.Fatalf("expected fail-closed exit 2, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
			}
			var out bridgeDecisionOutput
			if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &out); err != nil {
				t.Fatalf("stdout must remain valid JSON on error, got %q (%v)", stdout.String(), err)
			}
			if out.Allow || out.Decision != "deny" {
				t.Fatalf("expected deny output, got %+v", out)
			}
		})
	}
}

func TestHookBridgeNonBlockingEventIngestAndRedaction(t *testing.T) {
	var evMu sync.Mutex
	var events []proto.AgentEvent
	broker := agent.NewBroker(agent.BrokerConfig{
		AuthToken: "tok",
		OnEvent: func(ev proto.AgentEvent) {
			evMu.Lock()
			events = append(events, ev)
			evMu.Unlock()
		},
	})
	client := &http.Client{Transport: inProcessLoopbackRT{handler: broker}}

	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "sess-ev",
		"--cli", "claude",
		"--event", "turn.completed",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"eventId":"ev-10","seq":10,"summary":"done with token=supersecret123"}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: func(k string) string {
			if k == "AIRTTY_HOOK_TOKEN" {
				return "tok"
			}
			return ""
		},
		client: client,
	})
	if code != exitCodeAllow {
		t.Fatalf("event ingest got exit %d (stderr=%s)", code, stderr.String())
	}
	evMu.Lock()
	got := append([]proto.AgentEvent(nil), events...)
	evMu.Unlock()
	if len(got) != 1 {
		t.Fatalf("expected 1 emitted event, got %d", len(got))
	}
	ev := got[0]
	if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateTurnDone || strings.Contains(ev.SummaryRedacted, "supersecret123") {
		t.Fatalf("unexpected emitted event: %+v", ev)
	}
}

type redirectRoundTripper struct {
	calls int
}

func (r *redirectRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	r.calls++
	hdr := make(http.Header)
	hdr.Set("Location", "http://169.254.169.254/latest/meta-data/")
	return &http.Response{
		StatusCode: http.StatusFound,
		Header:     hdr,
		Request:    req,
		Body:       io.NopCloser(strings.NewReader("")),
	}, nil
}

func TestHookBridgeHardeningFinding13(t *testing.T) {
	env := func(k string) string {
		if k == "AIRTTY_HOOK_TOKEN" {
			return "tok"
		}
		return ""
	}

	// Unknown flag appearing BEFORE --event approval.requested must still exit 2 + deny JSON.
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{"--bad-flag", "--event", "approval.requested"}, bridgeDeps{
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("bad flag before --event approval.requested got exit %d, want 2", code)
	}
	var out bridgeDecisionOutput
	if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &out); err != nil || out.Allow || out.Decision != "deny" {
		t.Fatalf("expected deny JSON, got %q (err=%v)", stdout.String(), err)
	}

	// Unknown/ambiguous --event fails closed (exit 2).
	stdout.Reset()
	code = run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "s1",
		"--cli", "claude",
		"--event", "approval.typo",
	}, bridgeDeps{stdout: &stdout, stderr: &stderr, getenv: env})
	if code != exitCodeDenyBlock {
		t.Fatalf("unknown --event got exit %d, want 2", code)
	}

	// Endpoint with userinfo, query, or fragment is rejected.
	for _, badEP := range []string{
		"http://user:pass@127.0.0.1:41900",
		"http://127.0.0.1:41900?foo=bar",
		"http://127.0.0.1:41900#frag",
	} {
		if _, err := validateLoopbackEndpoint(badEP); err == nil {
			t.Errorf("expected validateLoopbackEndpoint to reject %q", badEP)
		}
	}

	// 3xx redirects are NOT followed (CheckRedirect returns http.ErrUseLastResponse).
	rt := &redirectRoundTripper{}
	client := newLoopbackHTTPClient(2 * time.Second)
	client.Transport = rt
	stdout.Reset()
	code = run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "s1",
		"--cli", "claude",
		"--event", "approval.requested",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"toolName":"Bash","command":"ls"}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: client,
	})
	if code != exitCodeDenyBlock || rt.calls != 1 {
		t.Fatalf("redirect must fail closed without following: code=%d calls=%d", code, rt.calls)
	}

	// DialContext blocks hostname resolving to non-loopback IP (DNS rebinding guard).
	dialFn := loopbackOnlyDialContext(&net.Dialer{}, func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("169.254.169.254")}, nil
	})
	if _, err := dialFn(context.Background(), "tcp", "localhost:41900"); err == nil || !strings.Contains(err.Error(), "non-loopback") {
		t.Fatalf("expected non-loopback dial rejection, got %v", err)
	}

	// Mismatched approvalId or invalid envelope in broker response fails closed.
	mismatched := &http.Client{Transport: rawRoundTripper{
		status: 200,
		body: `{"envelope":{"approvalId":"apr-other","sessionId":"s1","agentKind":"claude","toolName":"Bash","riskLevel":"low","policyTier":"tier_a_auto","status":"auto_approved","decisionSource":"auto_policy","createdAtUnixMs":1,"expiresAtUnixMs":2},` +
			`"decision":{"approvalId":"apr-other","allow":true,"source":"auto_policy","decidedAtUnixMs":1}}`,
	}}
	stdout.Reset()
	code = run(context.Background(), []string{
		"--endpoint", "http://127.0.0.1:41900",
		"--session-id", "s1",
		"--cli", "claude",
		"--event", "approval.requested",
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"approvalId":"apr-expected","toolName":"Bash","command":"ls"}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: mismatched,
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("mismatched approvalId got exit %d, want 2", code)
	}
}
