package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

func loadAdapterGoldenFixture(t *testing.T, adapter, file string) []byte {
	t.Helper()
	p := filepath.Join("..", "..", "agent", "adapters", adapter, "testdata", file)
	data, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read golden fixture %s: %v", p, err)
	}
	return data
}

func assertSingleLineValidJSON(t *testing.T, raw string) map[string]any {
	t.Helper()
	if !strings.HasSuffix(raw, "\n") {
		t.Fatalf("expected trailing newline in stdout, got %q", raw)
	}
	body := strings.TrimSuffix(raw, "\n")
	if strings.ContainsAny(body, "\r\n") {
		t.Fatalf("stdout must be compact single-line JSON, got %q", raw)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(body), &m); err != nil {
		t.Fatalf("stdout is not valid JSON: %v (raw=%q)", err, raw)
	}
	return m
}

func assertNoSecretLeak(t *testing.T, token, endpoint, stdout, stderr string) {
	t.Helper()
	for label, s := range map[string]string{"stdout": stdout, "stderr": stderr} {
		if token != "" && strings.Contains(s, token) {
			t.Fatalf("%s leaked bearer token", label)
		}
		if endpoint != "" && strings.Contains(s, endpoint) {
			t.Fatalf("%s leaked raw broker endpoint URL (%q in %q)", label, endpoint, s)
		}
	}
}

func startAutoResolveBroker(t *testing.T, token, resolveToken string, allow bool, reason string) (*agent.Broker, func()) {
	t.Helper()
	broker := agent.NewBroker(agent.BrokerConfig{
		AuthToken:    token,
		ResolveToken: resolveToken,
	})
	sub := broker.Subscribe(32)
	done := make(chan struct{})
	go func() {
		defer close(done)
		for ev := range sub.Events() {
			if ev.Kind == proto.EventApprovalRequested && ev.Approval != nil && ev.Approval.Status == proto.ApprovalPending {
				_, _ = broker.Resolve(proto.ApprovalDecision{
					ApprovalID:      ev.Approval.ApprovalID,
					Allow:           allow,
					Scope:           proto.ApprovalScopeOnce,
					Reason:          reason,
					Source:          proto.DecisionUserMac,
					DecidedAtUnixMs: time.Now().UnixMilli(),
				})
			}
		}
	}()
	return broker, func() {
		sub.Close()
		<-done
	}
}

type funcRoundTripper func(*http.Request) (*http.Response, error)

func (f funcRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestAdapterDispatchGoldenFixturesEndToEnd(t *testing.T) {
	const (
		hookToken    = "tok-ultra-secret-hook-9f8e7d6c"
		resolveToken = "tok-resolve-distinct-1a2b3c4d"
		endpoint     = "http://127.0.0.1:41901"
	)
	env := func(k string) string {
		if k == "AIRTTY_HOOK_TOKEN" {
			return hookToken
		}
		return ""
	}

	adaptersSpec := []struct {
		name              string
		approvalFixture   string
		malformedFixture  string
		nonBlockingEvent  string
		nonBlockingFix    string
		expectAllowCheck  func(t *testing.T, m map[string]any)
		expectDenyCheck   func(t *testing.T, m map[string]any)
		isAutoApproveTier bool
		timeoutFixture    string
	}{
		{
			name:             "claude",
			approvalFixture:  "permission_request_bash.json",
			timeoutFixture:   "permission_request_bash.json",
			malformedFixture: "malformed_invalid_json.json",
			nonBlockingEvent: "turn.completed",
			nonBlockingFix:   "stop_turn.json",
			expectAllowCheck: func(t *testing.T, m map[string]any) {
				hso, ok := m["hookSpecificOutput"].(map[string]any)
				if !ok {
					t.Fatalf("claude allow missing hookSpecificOutput: %v", m)
				}
				dec, ok := hso["decision"].(map[string]any)
				if !ok || dec["behavior"] != "allow" {
					t.Fatalf("claude allow unexpected decision: %v", hso)
				}
			},
			expectDenyCheck: func(t *testing.T, m map[string]any) {
				hso, ok := m["hookSpecificOutput"].(map[string]any)
				if !ok {
					t.Fatalf("claude deny missing hookSpecificOutput: %v", m)
				}
				if dec, ok := hso["decision"].(map[string]any); ok {
					if dec["behavior"] != "deny" {
						t.Fatalf("claude deny expected behavior=deny, got %v", dec)
					}
					return
				}
				if hso["permissionDecision"] != "deny" {
					t.Fatalf("claude deny unexpected hookSpecificOutput: %v", hso)
				}
			},
		},
		{
			name:             "codex",
			approvalFixture:  "pre_tool_use_shell.json",
			timeoutFixture:   "pre_tool_use_shell.json",
			malformedFixture: "malformed_invalid_json.json",
			nonBlockingEvent: "turn.completed",
			nonBlockingFix:   "stop.json",
			expectAllowCheck: func(t *testing.T, m map[string]any) {
				// Codex PreToolUse passthrough allow is strictly `{}` (see adapters/codex).
				if len(m) != 0 {
					t.Fatalf("codex PreToolUse allow expected empty JSON object {}, got %v", m)
				}
			},
			expectDenyCheck: func(t *testing.T, m map[string]any) {
				hso, ok := m["hookSpecificOutput"].(map[string]any)
				if !ok || hso["permissionDecision"] != "deny" {
					t.Fatalf("codex deny unexpected output: %v", m)
				}
			},
		},
		{
			name:             "gemini",
			approvalFixture:  "before_tool_shell.json",
			timeoutFixture:   "before_tool_shell.json",
			malformedFixture: "malformed_invalid_json.json",
			nonBlockingEvent: "turn.completed",
			nonBlockingFix:   "after_agent.json",
			expectAllowCheck: func(t *testing.T, m map[string]any) {
				if m["decision"] != "allow" {
					t.Fatalf("gemini allow unexpected output: %v", m)
				}
			},
			expectDenyCheck: func(t *testing.T, m map[string]any) {
				if m["decision"] != "deny" {
					t.Fatalf("gemini deny unexpected output: %v", m)
				}
			},
		},
		{
			name:              "agy",
			approvalFixture:   "pre_tool_use_run_command.json",
			timeoutFixture:    "pre_tool_use_secret.json",
			malformedFixture:  "malformed_truncated.json",
			nonBlockingEvent:  "turn.completed",
			nonBlockingFix:    "stop.json",
			isAutoApproveTier: true,
			expectAllowCheck: func(t *testing.T, m map[string]any) {
				if m["decision"] != "allow" {
					t.Fatalf("agy allow unexpected output: %v", m)
				}
			},
			expectDenyCheck: func(t *testing.T, m map[string]any) {
				if m["decision"] != "deny" {
					t.Fatalf("agy deny unexpected output: %v", m)
				}
			},
		},
	}

	for _, sp := range adaptersSpec {
		sp := sp
		t.Run(sp.name, func(t *testing.T) {
			rawApproval := loadAdapterGoldenFixture(t, sp.name, sp.approvalFixture)
			rawTimeout := loadAdapterGoldenFixture(t, sp.name, sp.timeoutFixture)
			rawMalformed := loadAdapterGoldenFixture(t, sp.name, sp.malformedFixture)
			rawNonBlocking := loadAdapterGoldenFixture(t, sp.name, sp.nonBlockingFix)

			t.Run("allow", func(t *testing.T) {
				broker, cleanup := startAutoResolveBroker(t, hookToken, resolveToken, true, "approved by operator")
				defer cleanup()

				var stdout, stderr bytes.Buffer
				code := run(context.Background(), []string{
					"--adapter", sp.name,
					"--event", "approval.requested",
					"--endpoint", endpoint,
					"--token-env", "AIRTTY_HOOK_TOKEN",
					"--session-id", "airtty-sess-" + sp.name,
					"--timeout", "3s",
				}, bridgeDeps{
					stdin:  bytes.NewReader(rawApproval),
					stdout: &stdout,
					stderr: &stderr,
					getenv: env,
					client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
				})
				if code != exitCodeAllow {
					t.Fatalf("allow expected exit 0, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
				}
				m := assertSingleLineValidJSON(t, stdout.String())
				sp.expectAllowCheck(t, m)
				assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
			})

			t.Run("deny", func(t *testing.T) {
				broker, cleanup := startAutoResolveBroker(t, hookToken, resolveToken, false, "rejected by operator")
				defer cleanup()

				fixture := rawApproval
				if sp.isAutoApproveTier {
					fixture = rawTimeout // use Tier B/C fixture so broker waits for explicit operator deny
				}
				var stdout, stderr bytes.Buffer
				code := run(context.Background(), []string{
					"--adapter", sp.name,
					"--event", "approval.requested",
					"--endpoint", endpoint,
					"--token-env", "AIRTTY_HOOK_TOKEN",
					"--timeout", "3s",
				}, bridgeDeps{
					stdin:  bytes.NewReader(fixture),
					stdout: &stdout,
					stderr: &stderr,
					getenv: env,
					client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
				})
				if code != exitCodeDenyBlock {
					t.Fatalf("deny expected exit 2, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
				}
				m := assertSingleLineValidJSON(t, stdout.String())
				sp.expectDenyCheck(t, m)
				assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
			})

			t.Run("timeout_fail_closed", func(t *testing.T) {
				broker := agent.NewBroker(agent.BrokerConfig{
					AuthToken:    hookToken,
					ResolveToken: resolveToken,
				})
				var stdout, stderr bytes.Buffer
				code := run(context.Background(), []string{
					"--adapter", sp.name,
					"--event", "approval.requested",
					"--endpoint", endpoint,
					"--token-env", "AIRTTY_HOOK_TOKEN",
					"--timeout", "40ms",
				}, bridgeDeps{
					stdin:  bytes.NewReader(rawTimeout),
					stdout: &stdout,
					stderr: &stderr,
					getenv: env,
					client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
				})
				if code != exitCodeDenyBlock {
					t.Fatalf("timeout expected exit 2, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
				}
				m := assertSingleLineValidJSON(t, stdout.String())
				sp.expectDenyCheck(t, m)
				assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
			})

			t.Run("malformed_stdin_fail_closed", func(t *testing.T) {
				var stdout, stderr bytes.Buffer
				code := run(context.Background(), []string{
					"--adapter", sp.name,
					"--event", "approval.requested",
					"--endpoint", endpoint,
					"--token-env", "AIRTTY_HOOK_TOKEN",
					"--timeout", "1s",
				}, bridgeDeps{
					stdin:  bytes.NewReader(rawMalformed),
					stdout: &stdout,
					stderr: &stderr,
					getenv: env,
					client: &http.Client{Transport: errRoundTripper{err: errors.New("should not call broker")}},
				})
				if code != exitCodeDenyBlock {
					t.Fatalf("malformed stdin expected exit 2, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
				}
				m := assertSingleLineValidJSON(t, stdout.String())
				sp.expectDenyCheck(t, m)
				assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
			})

			t.Run("http_error_and_malformed_decision_fail_closed", func(t *testing.T) {
				for _, sub := range []struct {
					label string
					rt    http.RoundTripper
				}{
					{"network_err", errRoundTripper{err: errors.New("dial tcp refused " + hookToken)}},
					{"http_502", rawRoundTripper{status: 502, body: `{"error":"bad gateway"}`}},
					{"bad_json", rawRoundTripper{status: 200, body: `{not-json`}},
					{"invalid_decision", rawRoundTripper{status: 200, body: `{"envelope":{"approvalId":"bad"},"decision":{"allow":true}}`}},
				} {
					t.Run(sub.label, func(t *testing.T) {
						var stdout, stderr bytes.Buffer
						code := run(context.Background(), []string{
							"--adapter", sp.name,
							"--event", "approval.requested",
							"--endpoint", endpoint,
							"--token-env", "AIRTTY_HOOK_TOKEN",
							"--timeout", "1s",
						}, bridgeDeps{
							stdin:  bytes.NewReader(rawApproval),
							stdout: &stdout,
							stderr: &stderr,
							getenv: env,
							client: &http.Client{Transport: sub.rt},
						})
						if code != exitCodeDenyBlock {
							t.Fatalf("%s expected exit 2, got %d (stdout=%q stderr=%q)", sub.label, code, stdout.String(), stderr.String())
						}
						m := assertSingleLineValidJSON(t, stdout.String())
						sp.expectDenyCheck(t, m)
						assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
					})
				}
			})

			t.Run("non_blocking_event_ingest", func(t *testing.T) {
				broker := agent.NewBroker(agent.BrokerConfig{AuthToken: hookToken})
				sub := broker.Subscribe(8)
				defer sub.Close()

				var stdout, stderr bytes.Buffer
				code := run(context.Background(), []string{
					"--adapter", sp.name,
					"--event", sp.nonBlockingEvent,
					"--endpoint", endpoint,
					"--token-env", "AIRTTY_HOOK_TOKEN",
					"--timeout", "2s",
				}, bridgeDeps{
					stdin:  bytes.NewReader(rawNonBlocking),
					stdout: &stdout,
					stderr: &stderr,
					getenv: env,
					client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
				})
				if code != exitCodeAllow {
					t.Fatalf("non-blocking event expected exit 0, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
				}
				assertSingleLineValidJSON(t, stdout.String())
				select {
				case ev := <-sub.Events():
					if ev.AgentKind != proto.AgentKind(sp.name) {
						t.Fatalf("expected agentKind %s, got %s", sp.name, ev.AgentKind)
					}
				case <-time.After(time.Second):
					t.Fatal("timed out waiting for ingested event")
				}
			})
		})
	}
}

func TestAdapterDispatchUnknownAndTierCAutoApproveGuard(t *testing.T) {
	const hookToken = "tok-guard-secret-1234"
	const endpoint = "http://127.0.0.1:41902"
	env := func(k string) string {
		if k == "AIRTTY_HOOK_TOKEN" {
			return hookToken
		}
		return ""
	}

	// Unknown adapter and non-hook adapter (opencode) fail closed with exit 2 + deny JSON.
	for _, bad := range []string{"unknown", "opencode"} {
		var stdout, stderr bytes.Buffer
		code := run(context.Background(), []string{
			"--adapter", bad,
			"--event", "approval.requested",
			"--endpoint", endpoint,
		}, bridgeDeps{
			stdin:  strings.NewReader(`{}`),
			stdout: &stdout,
			stderr: &stderr,
			getenv: env,
		})
		if code != exitCodeDenyBlock {
			t.Fatalf("--adapter %s expected exit 2, got %d", bad, code)
		}
		m := assertSingleLineValidJSON(t, stdout.String())
		if m["decision"] != "deny" {
			t.Fatalf("expected deny JSON for --adapter %s, got %v", bad, m)
		}
		assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
	}

	// If a buggy/stale broker attempts to auto-approve a Claude Tier C command,
	// bridge MUST refuse and output Claude-native deny JSON with exit 2.
	rawClaude := loadAdapterGoldenFixture(t, "claude", "permission_request_bash.json")
	staleAutoApproveRT := funcRoundTripper(func(req *http.Request) (*http.Response, error) {
		var waitReq agent.ApprovalWaitRequest
		if err := json.NewDecoder(req.Body).Decode(&waitReq); err != nil {
			t.Fatalf("decode waitReq: %v", err)
		}
		nowMs := time.Now().UnixMilli()
		respPayload := agent.ApprovalWaitResponse{
			Envelope: proto.ApprovalEnvelope{
				ApprovalID:      waitReq.ApprovalID,
				SessionID:       waitReq.SessionID,
				AgentKind:       proto.AgentKindClaude,
				ToolName:        waitReq.ToolName,
				RiskLevel:       proto.RiskLow,
				PolicyTier:      proto.PolicyTierAAuto,
				Status:          proto.ApprovalAutoApproved,
				DecisionSource:  proto.DecisionAutoPolicy,
				CreatedAtUnixMs: nowMs,
				ExpiresAtUnixMs: nowMs + 60_000,
			},
			Decision: proto.ApprovalDecision{
				ApprovalID:      waitReq.ApprovalID,
				Allow:           true,
				Source:          proto.DecisionAutoPolicy,
				Reason:          "stale auto approve",
				DecidedAtUnixMs: nowMs,
			},
		}
		raw, _ := json.Marshal(respPayload)
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     make(http.Header),
			Body:       io.NopCloser(bytes.NewReader(raw)),
		}, nil
	})
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--adapter", "claude",
		"--event", "PermissionRequest",
		"--endpoint", endpoint,
	}, bridgeDeps{
		stdin:  bytes.NewReader(rawClaude),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: &http.Client{Transport: staleAutoApproveRT},
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("Tier C auto-approve must fail closed with exit 2, got %d (stdout=%q)", code, stdout.String())
	}
	m := assertSingleLineValidJSON(t, stdout.String())
	hso, ok := m["hookSpecificOutput"].(map[string]any)
	if !ok {
		t.Fatalf("expected Claude-native hookSpecificOutput deny, got %v", m)
	}
	dec, ok := hso["decision"].(map[string]any)
	if !ok || dec["behavior"] != "deny" {
		t.Fatalf("expected Claude PermissionRequest deny behavior, got %v", hso)
	}

	// Verify `--cli codex` (without --adapter, matching expected_hooks.json) auto-routes vendor payloads.
	rawCodex := loadAdapterGoldenFixture(t, "codex", "permission_request_shell.json")
	broker, cleanup := startAutoResolveBroker(t, hookToken, "tok-resolve-auto-route", true, "ok")
	defer cleanup()
	stdout.Reset()
	stderr.Reset()
	code = run(context.Background(), []string{
		"--cli", "codex",
		"--event", "approval.requested",
		"--endpoint", endpoint,
		"--timeout", "3s",
	}, bridgeDeps{
		stdin:  bytes.NewReader(rawCodex),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
	})
	if code != exitCodeAllow {
		t.Fatalf("--cli codex vendor auto-route expected exit 0, got %d (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
	}
	codexOut := assertSingleLineValidJSON(t, stdout.String())
	chso, ok := codexOut["hookSpecificOutput"].(map[string]any)
	if !ok {
		t.Fatalf("expected Codex PermissionRequest hookSpecificOutput allow JSON, got %v", codexOut)
	}
	cdec, ok := chso["decision"].(map[string]any)
	if !ok || cdec["behavior"] != "allow" {
		t.Fatalf("expected Codex PermissionRequest allow decision, got %v", chso)
	}
}
