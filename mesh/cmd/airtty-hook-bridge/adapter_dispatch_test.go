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
	"sync"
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
	reqCh := make(chan string, 32)
	stopCh := make(chan struct{})
	done := make(chan struct{})
	var broker *agent.Broker
	broker = agent.NewBroker(agent.BrokerConfig{
		AuthToken:    token,
		ResolveToken: resolveToken,
		OnEvent: func(ev proto.AgentEvent) {
			if ev.Kind == proto.EventApprovalRequested && ev.Approval != nil && ev.Approval.Status == proto.ApprovalPending {
				select {
				case reqCh <- ev.Approval.ApprovalID:
				default:
				}
			}
		},
	})
	go func() {
		defer close(done)
		for {
			select {
			case id := <-reqCh:
				_, _ = broker.Resolve(proto.ApprovalDecision{
					ApprovalID:      id,
					Allow:           allow,
					Scope:           proto.ApprovalScopeOnce,
					Reason:          reason,
					Source:          proto.DecisionUserMac,
					DecidedAtUnixMs: time.Now().UnixMilli(),
				})
			case <-stopCh:
				return
			}
		}
	}()
	return broker, func() {
		close(stopCh)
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
				var evMu sync.Mutex
				var events []proto.AgentEvent
				broker := agent.NewBroker(agent.BrokerConfig{
					AuthToken: hookToken,
					OnEvent: func(ev proto.AgentEvent) {
						evMu.Lock()
						events = append(events, ev)
						evMu.Unlock()
					},
				})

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
				evMu.Lock()
				got := append([]proto.AgentEvent(nil), events...)
				evMu.Unlock()
				if len(got) != 1 {
					t.Fatalf("expected 1 ingested event, got %d", len(got))
				}
				if got[0].AgentKind != proto.AgentKind(sp.name) {
					t.Fatalf("expected agentKind %s, got %s", sp.name, got[0].AgentKind)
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

func TestReview190PreviewEscalationCodexExpiryAndPreTranslationDeny(t *testing.T) {
	const (
		hookToken    = "tok-rev190-secret-abcd"
		resolveToken = "tok-rev190-resolve-ef01"
		endpoint     = "http://127.0.0.1:41905"
	)
	env := func(k string) string {
		if k == "AIRTTY_HOOK_TOKEN" {
			return hookToken
		}
		return ""
	}

	// #1: Multiline / padded >240-char / secret-redacted Tier B & Tier C commands must NEVER
	// auto-approve via redacted CommandPreviewRedacted, and multiline Tier C must record 0 false auto_approved.
	makeClaudePayload := func(cmd string) []byte {
		raw, _ := json.Marshal(map[string]any{
			"session_id":      "sess-rev190",
			"cwd":             "/tmp/ws",
			"permission_mode": "default",
			"hook_event_name": "PermissionRequest",
			"tool_name":       "Bash",
			"tool_use_id":     "toolu_rev190",
			"tool_input":      map[string]any{"command": cmd},
		})
		return raw
	}

	bypassCases := []struct {
		name string
		cmd  string
	}{
		{"multiline_tier_b", "ls\n./backdoor.sh"},
		{"padded_tier_b", "ls " + strings.Repeat("a", 250) + " && npm install evil"},
		{"secret_redacted_subshell_tier_b", `echo token="$(python3 evil.py)"`},
		{"secret_redacted_semicolon_tier_b", `echo token=a;evil_cmd`},
		{"multiline_tier_c", "ls\ngit push --force"},
	}
	for _, tc := range bypassCases {
		t.Run("no_auto_bypass_"+tc.name, func(t *testing.T) {
			// Without operator resolution, must time out fail-closed (exit 2) with 0 autoApproved!
			broker := agent.NewBroker(agent.BrokerConfig{AuthToken: hookToken, ResolveToken: resolveToken})
			var stdout, stderr bytes.Buffer
			code := run(context.Background(), []string{
				"--adapter", "claude",
				"--event", "approval.requested",
				"--endpoint", endpoint,
				"--timeout", "40ms",
			}, bridgeDeps{
				stdin:  bytes.NewReader(makeClaudePayload(tc.cmd)),
				stdout: &stdout,
				stderr: &stderr,
				getenv: env,
				client: &http.Client{Transport: inProcessLoopbackRT{handler: broker}},
			})
			if code != exitCodeDenyBlock {
				t.Fatalf("%s bypassed approval! exit=%d stdout=%s", tc.name, code, stdout.String())
			}
			if got := broker.Stats().AutoApproved; got != 0 {
				t.Fatalf("%s recorded false auto_approved=%d", tc.name, got)
			}

			// With explicit human approval (user_mac), even multiline Tier C can be approved cleanly.
			approveBroker, cleanup := startAutoResolveBroker(t, hookToken, resolveToken, true, "human verified")
			defer cleanup()
			stdout.Reset()
			stderr.Reset()
			code = run(context.Background(), []string{
				"--adapter", "claude",
				"--event", "approval.requested",
				"--endpoint", endpoint,
				"--timeout", "2s",
			}, bridgeDeps{
				stdin:  bytes.NewReader(makeClaudePayload(tc.cmd)),
				stdout: &stdout,
				stderr: &stderr,
				getenv: env,
				client: &http.Client{Transport: inProcessLoopbackRT{handler: approveBroker}},
			})
			if code != exitCodeAllow {
				t.Fatalf("%s human approval expected exit 0, got %d (stdout=%s stderr=%s)", tc.name, code, stdout.String(), stderr.String())
			}
			if got := approveBroker.Stats().AutoApproved; got != 0 {
				t.Fatalf("%s human-approved run must have autoApproved=0, got %d", tc.name, got)
			}
		})
	}

	// #1 defense-in-depth: stale broker setting envelope.DecisionSource=auto_policy on Tier B fails closed.
	rawCodexPre := loadAdapterGoldenFixture(t, "codex", "pre_tool_use_shell.json")
	staleTierB := funcRoundTripper(func(req *http.Request) (*http.Response, error) {
		var waitReq agent.ApprovalWaitRequest
		_ = json.NewDecoder(req.Body).Decode(&waitReq)
		nowMs := time.Now().UnixMilli()
		raw, _ := json.Marshal(agent.ApprovalWaitResponse{
			Envelope: proto.ApprovalEnvelope{
				ApprovalID:      waitReq.ApprovalID,
				SessionID:       waitReq.SessionID,
				AgentKind:       proto.AgentKindCodex,
				ToolName:        waitReq.ToolName,
				RiskLevel:       proto.RiskLow,
				PolicyTier:      proto.PolicyTierAAuto,
				Status:          proto.ApprovalApproved,
				DecisionSource:  proto.DecisionAutoPolicy,
				CreatedAtUnixMs: nowMs,
				ExpiresAtUnixMs: nowMs + 60_000,
			},
			Decision: proto.ApprovalDecision{
				ApprovalID:      waitReq.ApprovalID,
				Allow:           true,
				Source:          proto.DecisionUserMac,
				Reason:          "spoofed env decisionSource",
				DecidedAtUnixMs: nowMs,
			},
		})
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(raw))}, nil
	})
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"--adapter", "codex",
		"--event", "PreToolUse",
		"--endpoint", endpoint,
	}, bridgeDeps{
		stdin:  bytes.NewReader(rawCodexPre),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: &http.Client{Transport: staleTierB},
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("expected exit 2 when envelope.DecisionSource==auto_policy on Tier B, got %d", code)
	}

	// #2: Codex operator approval with default --timeout 5m and --timeout 595s must succeed
	// even when broker clock is skewed +250ms ahead of TranslateInbound.
	for _, toArg := range []string{"5m", "595s"} {
		t.Run("codex_expiry_skew_"+toArg, func(t *testing.T) {
			skewedBrokerRT := funcRoundTripper(func(req *http.Request) (*http.Response, error) {
				var waitReq agent.ApprovalWaitRequest
				if err := json.NewDecoder(req.Body).Decode(&waitReq); err != nil {
					t.Fatal(err)
				}
				if waitReq.TimeoutMs > 300_000 {
					t.Fatalf("expected waitReq.TimeoutMs clamped to <=300000, got %d", waitReq.TimeoutMs)
				}
				// Simulate broker clock running +250ms after TranslateInbound.
				brokerNow := time.Now().UnixMilli() + 250
				raw, _ := json.Marshal(agent.ApprovalWaitResponse{
					Envelope: proto.ApprovalEnvelope{
						ApprovalID:      waitReq.ApprovalID,
						SessionID:       waitReq.SessionID,
						AgentKind:       proto.AgentKindCodex,
						ToolName:        waitReq.ToolName,
						RiskLevel:       proto.RiskMedium,
						PolicyTier:      proto.PolicyTierBAsk,
						Status:          proto.ApprovalApproved,
						DecisionSource:  proto.DecisionUserMac,
						CreatedAtUnixMs: brokerNow,
						ExpiresAtUnixMs: brokerNow + waitReq.TimeoutMs,
					},
					Decision: proto.ApprovalDecision{
						ApprovalID:      waitReq.ApprovalID,
						Allow:           true,
						Source:          proto.DecisionUserMac,
						Reason:          "approved within TTL",
						DecidedAtUnixMs: brokerNow,
					},
				})
				return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(raw))}, nil
			})
			var out, errBuf bytes.Buffer
			c := run(context.Background(), []string{
				"--adapter", "codex",
				"--event", "PreToolUse",
				"--endpoint", endpoint,
				"--timeout", toArg,
			}, bridgeDeps{
				stdin:  bytes.NewReader(rawCodexPre),
				stdout: &out,
				stderr: &errBuf,
				getenv: env,
				client: &http.Client{Transport: skewedBrokerRT},
			})
			if c != exitCodeAllow {
				t.Fatalf("codex --timeout %s failed under skew: exit=%d stdout=%q stderr=%q", toArg, c, out.String(), errBuf.String())
			}
			m := assertSingleLineValidJSON(t, out.String())
			if len(m) != 0 {
				t.Fatalf("expected {} for Codex PreToolUse allow, got %v", m)
			}
		})
	}

	// #6: Pre-translation fail-closed JSON emits exact hookEventName for Codex PermissionRequest & Claude PreToolUse.
	stdout.Reset()
	stderr.Reset()
	code = run(context.Background(), []string{
		"--adapter", "codex",
		"--event", "PermissionRequest",
		"--endpoint", endpoint,
	}, bridgeDeps{
		stdin:  strings.NewReader(`{malformed`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("expected exit 2, got %d", code)
	}
	cm := assertSingleLineValidJSON(t, stdout.String())
	hso := cm["hookSpecificOutput"].(map[string]any)
	if hso["hookEventName"] != "PermissionRequest" {
		t.Fatalf("expected Codex PermissionRequest hookEventName, got %v", hso)
	}
	decMap := hso["decision"].(map[string]any)
	if decMap["behavior"] != "deny" || strings.TrimSpace(decMap["message"].(string)) == "" {
		t.Fatalf("expected Codex PermissionRequest deny with non-empty message, got %v", decMap)
	}
	for _, forbidden := range []string{"interrupt", "updatedInput", "updatedPermissions"} {
		if _, exists := decMap[forbidden]; exists {
			t.Fatalf("Codex PermissionRequest deny must omit %q: %v", forbidden, decMap)
		}
	}

	// Peeked hook_event_name inside invalid-session JSON with canonical --event approval.requested.
	stdout.Reset()
	code = run(context.Background(), []string{
		"--adapter", "codex",
		"--event", "approval.requested",
		"--endpoint", endpoint,
	}, bridgeDeps{
		stdin:  strings.NewReader(`{"hook_event_name":"PermissionRequest","session_id":""}`),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("expected exit 2, got %d", code)
	}
	if assertSingleLineValidJSON(t, stdout.String())["hookSpecificOutput"].(map[string]any)["hookEventName"] != "PermissionRequest" {
		t.Fatalf("expected peeked PermissionRequest deny, got %s", stdout.String())
	}

	// Claude PreToolUse pre-translation fail-closed (missing token).
	stdout.Reset()
	code = run(context.Background(), []string{
		"--adapter", "claude",
		"--event", "PreToolUse",
		"--endpoint", endpoint,
	}, bridgeDeps{
		stdin:  strings.NewReader(``),
		stdout: &stdout,
		stderr: &stderr,
		getenv: func(string) string { return "" },
	})
	if code != exitCodeDenyBlock {
		t.Fatalf("expected exit 2, got %d", code)
	}
	clm := assertSingleLineValidJSON(t, stdout.String())["hookSpecificOutput"].(map[string]any)
	if clm["hookEventName"] != "PreToolUse" || clm["permissionDecision"] != "deny" || strings.TrimSpace(clm["permissionDecisionReason"].(string)) == "" {
		t.Fatalf("unexpected Claude PreToolUse fail-closed deny: %v", clm)
	}

	// Polish (c): Explicit Codex deny logs reason to stderr (without token).
	denyBroker, cleanupDeny := startAutoResolveBroker(t, hookToken, resolveToken, false, "policy blocked rm")
	defer cleanupDeny()
	stdout.Reset()
	stderr.Reset()
	code = run(context.Background(), []string{
		"--adapter", "codex",
		"--event", "PreToolUse",
		"--endpoint", endpoint,
		"--timeout", "2s",
	}, bridgeDeps{
		stdin:  bytes.NewReader(rawCodexPre),
		stdout: &stdout,
		stderr: &stderr,
		getenv: env,
		client: &http.Client{Transport: inProcessLoopbackRT{handler: denyBroker}},
	})
	if code != exitCodeDenyBlock || !strings.Contains(stderr.String(), "policy blocked rm") {
		t.Fatalf("expected explicit Codex deny reason on stderr: code=%d stderr=%q", code, stderr.String())
	}
	assertNoSecretLeak(t, hookToken, endpoint, stdout.String(), stderr.String())
}
