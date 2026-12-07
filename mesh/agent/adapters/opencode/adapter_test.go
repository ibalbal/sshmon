package opencode

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

type stubRunner struct {
	paths  map[string]string
	stdout map[string]string
	stderr map[string]string
	errs   map[string]error
}

func (s stubRunner) LookPath(file string) (string, error) {
	if p, ok := s.paths[file]; ok {
		return p, nil
	}
	return "", errors.New("not found")
}

func (s stubRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	return []byte(s.stdout[name]), []byte(s.stderr[name]), s.errs[name]
}

type errReader struct{ err error }

func (e errReader) Read([]byte) (int, error) { return 0, e.err }

func readFixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	return data
}

func fixedClock(ms int64) func() time.Time {
	return func() time.Time { return time.UnixMilli(ms) }
}

func newHTTPResponse(status int, contentType string, body io.ReadCloser) *http.Response {
	h := make(http.Header)
	if contentType != "" {
		h.Set("Content-Type", contentType)
	}
	if body == nil {
		body = io.NopCloser(bytes.NewReader(nil))
	}
	return &http.Response{
		StatusCode: status,
		Status:     fmt.Sprintf("%d %s", status, http.StatusText(status)),
		Header:     h,
		Body:       body,
	}
}

func TestManifestEmbeddedAndDefensiveCopy(t *testing.T) {
	adp, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	m := adp.Manifest()
	if err := m.Validate(); err != nil {
		t.Fatalf("manifest Validate() failed: %v", err)
	}
	if m.ID != "opencode" {
		t.Fatalf("id = %q, want opencode", m.ID)
	}
	if m.CanonicalAgentKind() != proto.AgentKindOpenCode {
		t.Fatalf("agentKind = %q, want opencode", m.CanonicalAgentKind())
	}
	if m.BinaryName != "opencode" {
		t.Fatalf("binaryName = %q, want opencode", m.BinaryName)
	}
	if m.TransportMode != agent.TransportHTTPSSE {
		t.Fatalf("transportMode = %q, want http_sse", m.TransportMode)
	}
	if m.TimeoutUnit != agent.TimeoutUnitSeconds {
		t.Fatalf("timeoutUnit = %q, want s", m.TimeoutUnit)
	}
	if m.DefaultTimeoutSec != 600 || m.TimeoutCeilingSec != 600 {
		t.Fatalf("timeouts = (%d, %d), want (600, 600)", m.DefaultTimeoutSec, m.TimeoutCeilingSec)
	}
	if m.IsolationMethod != "embedded_loopback_server" {
		t.Fatalf("isolationMethod = %q, want embedded_loopback_server", m.IsolationMethod)
	}
	if len(m.ProbeArgs) != 1 || m.ProbeArgs[0] != "--version" {
		t.Fatalf("probeArgs = %v, want [--version]", m.ProbeArgs)
	}
	if m.FormatTimeout(0) != 600 || m.FormatTimeout(900) != 600 || m.FormatTimeout(120) != 120 {
		t.Fatalf("unexpected FormatTimeout behavior")
	}
	if !m.Capabilities.BlockingApproval || !m.Capabilities.ReadOnlyEvents || !m.Capabilities.SupportsWorkspaceScope {
		t.Fatalf("unexpected capabilities: %+v", m.Capabilities)
	}
	if len(m.DefaultRiskRules) == 0 {
		t.Fatal("expected defaultRiskRules to be populated")
	}

	// Mutating returned slices must not mutate adapter's internal manifest.
	m.ProbeArgs[0] = "--evil"
	m.DefaultRiskRules[0].RuleID = "mutated"
	m2 := adp.Manifest()
	if m2.ProbeArgs[0] != "--version" || m2.DefaultRiskRules[0].RuleID == "mutated" {
		t.Fatal("Manifest() leaked mutable slice backing array")
	}

	// Register cleanly with agent.Registry.
	reg := agent.NewRegistry()
	if err := reg.Register(adp); err != nil {
		t.Fatalf("Registry.Register failed: %v", err)
	}
	if got, ok := reg.FindByBinary("opencode"); !ok || got.Manifest().ID != "opencode" {
		t.Fatalf("FindByBinary(opencode) failed")
	}
}

func TestProbeVersionsAndFallbackTiers(t *testing.T) {
	adp, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	ctx := context.Background()

	cases := []struct {
		name      string
		runner    agent.CommandRunner
		installed bool
		version   string
		meetsMin  bool
		tier      proto.IntegrationTier
	}{
		{
			name: "bare local version 1.18.15",
			runner: stubRunner{
				paths:  map[string]string{"opencode": "/opt/homebrew/bin/opencode"},
				stdout: map[string]string{"/opt/homebrew/bin/opencode": "1.18.15\n"},
			},
			installed: true,
			version:   "1.18.15",
			meetsMin:  true,
			tier:      proto.IntegrationAdapterL1,
		},
		{
			name: "prefixed version with prerelease",
			runner: stubRunner{
				paths:  map[string]string{"opencode": "/usr/local/bin/opencode"},
				stdout: map[string]string{"/usr/local/bin/opencode": "opencode v1.19.0-rc.1\nBun v1.3.14\n"},
			},
			installed: true,
			version:   "1.19.0-rc.1",
			meetsMin:  true,
			tier:      proto.IntegrationAdapterL1,
		},
		{
			name: "below minVersion downgrades to L2",
			runner: stubRunner{
				paths:  map[string]string{"opencode": "/usr/local/bin/opencode"},
				stdout: map[string]string{"/usr/local/bin/opencode": "0.9.4\n"},
			},
			installed: true,
			version:   "0.9.4",
			meetsMin:  false,
			tier:      proto.IntegrationAdapterL2,
		},
		{
			name: "unparseable output downgrades to L2",
			runner: stubRunner{
				paths:  map[string]string{"opencode": "/usr/local/bin/opencode"},
				stdout: map[string]string{"/usr/local/bin/opencode": "opencode dev build\n"},
			},
			installed: true,
			version:   "",
			meetsMin:  false,
			tier:      proto.IntegrationAdapterL2,
		},
		{
			name:      "missing binary falls back to L3",
			runner:    stubRunner{},
			installed: false,
			tier:      proto.IntegrationProbeL3,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := adp.Probe(ctx, tc.runner)
			if res.Installed != tc.installed {
				t.Fatalf("Installed = %v, want %v", res.Installed, tc.installed)
			}
			if res.Version != tc.version {
				t.Fatalf("Version = %q, want %q", res.Version, tc.version)
			}
			if res.MeetsMinVersion != tc.meetsMin {
				t.Fatalf("MeetsMinVersion = %v, want %v", res.MeetsMinVersion, tc.meetsMin)
			}
			if res.SelectedTier != tc.tier {
				t.Fatalf("SelectedTier = %q, want %q (reason: %s)", res.SelectedTier, tc.tier, res.Reason)
			}
		})
	}
}

func TestPrepareSessionIsolationPasswordAndNoProxyMutation(t *testing.T) {
	workDir := t.TempDir()
	sentinelPath := filepath.Join(workDir, "opencode.json")
	sentinelBody := []byte(`{"model":"anthropic/claude-sonnet-4"}`)
	if err := os.WriteFile(sentinelPath, sentinelBody, 0o600); err != nil {
		t.Fatalf("write sentinel: %v", err)
	}

	adp, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	patch1, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:          "airtty-sess-1",
		WorkspaceID:        "ws-1",
		NodeID:             "node-mac",
		WorkDir:            workDir,
		ApprovalTimeoutSec: 180,
	})
	if err != nil {
		t.Fatalf("PrepareSession 1 failed: %v", err)
	}
	if err := patch1.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation failed: %v", err)
	}
	if len(patch1.TempPaths) != 0 {
		t.Fatalf("expected zero TempPaths, got %v", patch1.TempPaths)
	}
	wantArgs := []string{"--port", "0", "--hostname", "127.0.0.1"}
	if strings.Join(patch1.PreArgs, "\x00") != strings.Join(wantArgs, "\x00") {
		t.Fatalf("PreArgs = %v, want %v", patch1.PreArgs, wantArgs)
	}
	if patch1.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("Tier = %q, want adapter_l1", patch1.Tier)
	}
	pw1 := patch1.Env[ServerPasswordEnv]
	decoded1, err := hex.DecodeString(pw1)
	if err != nil || len(decoded1) != ServerPasswordBytes {
		t.Fatalf("OPENCODE_SERVER_PASSWORD must be %d random bytes hex-encoded, got len=%d err=%v", ServerPasswordBytes, len(pw1), err)
	}
	if patch1.Env[ServerUsernameEnv] != DefaultServerUsername {
		t.Fatalf("username = %q, want %q", patch1.Env[ServerUsernameEnv], DefaultServerUsername)
	}

	// Custom port via ExtraEnv is converted to --port and never leaked to child env.
	patch2, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "airtty-sess-2",
		WorkDir:       workDir,
		RequestedTier: proto.IntegrationAdapterL2,
		ExtraEnv: map[string]string{
			ListenPortExtraEnvKey: "41921",
			ServerUsernameEnv:     "custom-user",
		},
	})
	if err != nil {
		t.Fatalf("PrepareSession 2 failed: %v", err)
	}
	if err := patch2.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation 2 failed: %v", err)
	}
	if patch2.Env[ServerPasswordEnv] == pw1 {
		t.Fatal("expected distinct random OPENCODE_SERVER_PASSWORD per session")
	}
	if _, leaked := patch2.Env[ListenPortExtraEnvKey]; leaked {
		t.Fatal("AIRTTY_OPENCODE_PORT must not leak into child env")
	}
	if patch2.PreArgs[1] != "41921" || patch2.Tier != proto.IntegrationAdapterL2 || patch2.Env[ServerUsernameEnv] != "custom-user" {
		t.Fatalf("unexpected patch2: args=%v tier=%q env=%v", patch2.PreArgs, patch2.Tier, patch2.Env)
	}

	// Verify repo directory was completely untouched.
	entries, err := os.ReadDir(workDir)
	if err != nil {
		t.Fatalf("ReadDir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "opencode.json" {
		t.Fatalf("repo mutated: entries=%v", entries)
	}
	gotBody, err := os.ReadFile(sentinelPath)
	if err != nil || !bytes.Equal(gotBody, sentinelBody) {
		t.Fatalf("opencode.json was modified")
	}

	// Idempotent cleanup clears tracked session state without errors.
	if err := patch1.SafeCleanup(); err != nil {
		t.Fatalf("first cleanup failed: %v", err)
	}
	if err := patch1.SafeCleanup(); err != nil {
		t.Fatalf("second cleanup failed: %v", err)
	}

	// L3 probe tier needs no embedded server args/env.
	patchL3, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "airtty-sess-l3",
		RequestedTier: proto.IntegrationProbeL3,
	})
	if err != nil || patchL3.Tier != proto.IntegrationProbeL3 || len(patchL3.PreArgs) != 0 || len(patchL3.Env) != 0 {
		t.Fatalf("unexpected L3 patch: %+v err=%v", patchL3, err)
	}

	// WithListenPort default option works.
	adpPort, err := New(WithListenPort(4096))
	if err != nil {
		t.Fatalf("New(WithListenPort) failed: %v", err)
	}
	pPort, err := adpPort.PrepareSession(agent.SessionLaunchSpec{SessionID: "s-port"})
	if err != nil || pPort.PreArgs[1] != "4096" {
		t.Fatalf("expected port 4096, got %v err=%v", pPort.PreArgs, err)
	}
	if _, err := New(WithListenPort(70000)); err == nil {
		t.Fatal("expected error for invalid default port > 65535")
	}

	// Reject proxy mutation attempts in ExtraEnv (N10).
	for _, key := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"} {
		if _, err := adp.PrepareSession(agent.SessionLaunchSpec{
			SessionID: "s-proxy",
			ExtraEnv:  map[string]string{key: "http://127.0.0.1:7890"},
		}); err == nil {
			t.Fatalf("expected error rejecting proxy env var %q", key)
		}
	}

	// Reject invalid ports, missing sessionID, invalid username, invalid tier.
	for _, badPort := range []string{"-1", "65536", "abc", "4096;id", "+4096"} {
		if _, err := adp.PrepareSession(agent.SessionLaunchSpec{
			SessionID: "s-badport",
			ExtraEnv:  map[string]string{ListenPortExtraEnvKey: badPort},
		}); err == nil {
			t.Fatalf("expected error for bad port %q", badPort)
		}
	}
	if _, err := adp.PrepareSession(agent.SessionLaunchSpec{}); err == nil {
		t.Fatal("expected error for empty sessionID")
	}
	if _, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "s-tier",
		RequestedTier: "bogus",
	}); err == nil {
		t.Fatal("expected error for invalid requestedTier")
	}
	if _, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID: "s-user",
		ExtraEnv:  map[string]string{ServerUsernameEnv: "bad:user"},
	}); err == nil {
		t.Fatal("expected error for username containing ':'")
	}

	// CSPRNG failure must fail closed without falling back to weak passwords.
	adpBadRand, err := New(WithRandReader(errReader{err: errors.New("entropy unavailable")}))
	if err != nil {
		t.Fatalf("New(errReader) failed: %v", err)
	}
	if _, err := adpBadRand.PrepareSession(agent.SessionLaunchSpec{SessionID: "s-rand"}); err == nil {
		t.Fatal("expected error when CSPRNG fails")
	}
}

func TestTranslateInboundGoldenFixturesAndZeroVendorLeakage(t *testing.T) {
	adp, err := New(WithClock(fixedClock(1765070000000)))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	// 1. Flat permission.asked (bash)
	askedRaw := readFixture(t, "permission_asked_bash.json")
	askedEv, err := adp.TranslateInbound(askedRaw, agent.InboundSSE)
	if err != nil {
		t.Fatalf("TranslateInbound(permission_asked_bash): %v", err)
	}
	if askedEv == nil {
		t.Fatal("expected non-nil event for permission_asked_bash")
	}
	if err := askedEv.Validate(); err != nil {
		t.Fatalf("askedEv.Validate(): %v", err)
	}
	if askedEv.Kind != proto.EventApprovalRequested || askedEv.TurnState != proto.TurnStateWaitingApproval {
		t.Fatalf("unexpected kind/state: %q / %q", askedEv.Kind, askedEv.TurnState)
	}
	if askedEv.AgentKind != proto.AgentKindOpenCode || askedEv.Source != proto.IntegrationAdapterL1 {
		t.Fatalf("unexpected agent/source: %q / %q", askedEv.AgentKind, askedEv.Source)
	}
	if askedEv.Approval.ToolName != "bash" || askedEv.Approval.ActionKind != "shell" {
		t.Fatalf("unexpected tool/action: %q / %q", askedEv.Approval.ToolName, askedEv.Approval.ActionKind)
	}
	if askedEv.Approval.RiskLevel.Rank() < proto.RiskHigh.Rank() || askedEv.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("git push must escalate to Tier C via PolicyEngine, got risk=%q tier=%q rule=%q", askedEv.Approval.RiskLevel, askedEv.Approval.PolicyTier, askedEv.Approval.PolicyRuleID)
	}
	if !strings.HasPrefix(askedEv.Approval.PolicyRuleID, "builtin.tier_c.") {
		t.Fatalf("expected builtin.tier_c.* ruleId for git push, got %q", askedEv.Approval.PolicyRuleID)
	}
	if askedEv.Approval.CommandPreviewRedacted != "git push origin feature/opencode-adapter" {
		t.Fatalf("preview = %q", askedEv.Approval.CommandPreviewRedacted)
	}
	if askedEv.OccurredAtUnixMs != 1765070000123 {
		t.Fatalf("occurredAt = %d, want 1765070000123", askedEv.OccurredAtUnixMs)
	}

	// Verify ZERO vendor field or raw OpenCode ID leakage in marshaled canonical JSON.
	marshaled, err := json.Marshal(askedEv)
	if err != nil {
		t.Fatalf("json.Marshal: %v", err)
	}
	wire := string(marshaled)
	for _, forbidden := range []string{
		"per_01JQ8M7X9A0B1C2D3E4F5G6H7J",
		"ses_01JQ8M1A2B3C4D5E6F7G8H9J0K",
		"msg_01JQ8M5Z",
		"call_01JQ8M6A",
		"permission.asked",
		"requestID",
		"properties",
		"directory",
	} {
		if strings.Contains(wire, forbidden) {
			t.Fatalf("vendor token %q leaked into canonical AgentEvent JSON: %s", forbidden, wire)
		}
	}

	// Verify internal bounded reply mapping holds exact OpenCode IDs.
	info, ok := adp.LookupReplyInfo(askedEv.Approval.ApprovalID)
	if !ok {
		t.Fatal("expected LookupReplyInfo to find pending approval")
	}
	if info.RequestID != "per_01JQ8M7X9A0B1C2D3E4F5G6H7J" || info.SessionID != "ses_01JQ8M1A2B3C4D5E6F7G8H9J0K" {
		t.Fatalf("unexpected replyInfo: %+v", info)
	}

	// 2. Wrapped /global/event permission.asked (edit)
	wrappedEv, err := adp.TranslateInbound(readFixture(t, "permission_asked_wrapped.json"), agent.InboundSSE)
	if err != nil || wrappedEv == nil {
		t.Fatalf("wrapped permission.asked failed: ev=%v err=%v", wrappedEv, err)
	}
	if wrappedEv.Kind != proto.EventApprovalRequested || wrappedEv.Approval.ToolName != "edit" {
		t.Fatalf("unexpected wrapped event: %+v", wrappedEv)
	}
	if wrappedEv.Approval.TargetPath != "/Users/alice/workspace/airtty/mesh/netd/daemon.go" {
		t.Fatalf("targetPath = %q", wrappedEv.Approval.TargetPath)
	}
	if wrappedEv.SessionID != askedEv.SessionID {
		t.Fatalf("same OpenCode session should map to same canonical SessionID (%q vs %q)", wrappedEv.SessionID, askedEv.SessionID)
	}
	if wrappedEv.Seq != askedEv.Seq+1 {
		t.Fatalf("expected monotonic seq %d, got %d", askedEv.Seq+1, wrappedEv.Seq)
	}

	// 3. Secret redaction in permission.asked
	secretEv, err := adp.TranslateInbound(readFixture(t, "permission_asked_secret.json"), agent.InboundSSE)
	if err != nil || secretEv == nil {
		t.Fatalf("secret fixture failed: %v", err)
	}
	secretJSONBytes, _ := json.Marshal(secretEv)
	secretJSON := string(secretJSONBytes)
	for _, secret := range []string{
		"superSecretPass99",
		"sig_secret_value_123",
		"sk-proj-AbCdEf1234567890XyZ",
		"ghp_1234567890abcdef1234567890abcdef",
		"\x1b[31m",
	} {
		if strings.Contains(secretJSON, secret) {
			t.Fatalf("secret %q leaked in canonical event: %s", secret, secretJSON)
		}
	}
	if !strings.Contains(secretEv.Approval.CommandPreviewRedacted, "[REDACTED]") {
		t.Fatalf("expected [REDACTED] token in preview: %q", secretEv.Approval.CommandPreviewRedacted)
	}

	// 4. permission.replied correlates with permission_asked_bash and consumes pending entry.
	repliedEv, err := adp.TranslateInbound(readFixture(t, "permission_replied.json"), agent.InboundSSE)
	if err != nil || repliedEv == nil {
		t.Fatalf("permission.replied failed: %v", err)
	}
	if repliedEv.Kind != proto.EventApprovalResolved {
		t.Fatalf("kind = %q, want approval.resolved", repliedEv.Kind)
	}
	if repliedEv.Approval.ApprovalID != askedEv.Approval.ApprovalID {
		t.Fatalf("approvalId mismatch: %q vs %q", repliedEv.Approval.ApprovalID, askedEv.Approval.ApprovalID)
	}
	if repliedEv.Approval.ToolName != "bash" || repliedEv.Approval.Status != proto.ApprovalApproved {
		t.Fatalf("unexpected resolved envelope: %+v", repliedEv.Approval)
	}
	if _, stillPending := adp.LookupReplyInfo(askedEv.Approval.ApprovalID); stillPending {
		t.Fatal("expected permission.replied to remove approval from pending map")
	}

	// Duplicate/unseen permission.replied (reject) still produces valid canonical event.
	rejectEv, err := adp.TranslateInbound([]byte(`{"type":"permission.replied","properties":{"sessionID":"ses_01JQ8M1A2B3C4D5E6F7G8H9J0K","requestID":"per_unseen","reply":"reject"}}`), agent.InboundSSE)
	if err != nil || rejectEv == nil || rejectEv.Approval.Status != proto.ApprovalDenied {
		t.Fatalf("reject replay failed: ev=%+v err=%v", rejectEv, err)
	}

	// 5. session.status (busy, retry, idle, unknown)
	busyEv, err := adp.TranslateInbound(readFixture(t, "session_status_busy.json"), agent.InboundSSE)
	if err != nil || busyEv == nil || busyEv.Kind != proto.EventTurnWorking || busyEv.TurnState != proto.TurnStateThinking {
		t.Fatalf("session.status busy failed: ev=%+v err=%v", busyEv, err)
	}
	retryEv, err := adp.TranslateInbound([]byte(`{"type":"session.status","properties":{"sessionID":"ses_01JQ8M1A2B3C4D5E6F7G8H9J0K","status":{"type":"retry","message":"rate limit token=ghp_1234567890abcdef123456"}}}`), agent.InboundSSE)
	if err != nil || retryEv == nil || retryEv.Kind != proto.EventTurnWorking || strings.Contains(retryEv.SummaryRedacted, "ghp_") {
		t.Fatalf("session.status retry failed: ev=%+v err=%v", retryEv, err)
	}
	statusIdleEv, err := adp.TranslateInbound([]byte(`{"type":"session.status","properties":{"sessionID":"ses_01JQ8M1A2B3C4D5E6F7G8H9J0K","status":"idle"}}`), agent.InboundSSE)
	if err != nil || statusIdleEv == nil || statusIdleEv.Kind != proto.EventTurnCompleted {
		t.Fatalf("session.status idle failed: ev=%+v err=%v", statusIdleEv, err)
	}
	unknownStatusEv, err := adp.TranslateInbound([]byte(`{"type":"session.status","properties":{"sessionID":"ses_01JQ8M1A2B3C4D5E6F7G8H9J0K","status":{"type":"compacting"}}}`), agent.InboundSSE)
	if err != nil || unknownStatusEv != nil {
		t.Fatalf("unknown session.status should be skipped cleanly, got ev=%v err=%v", unknownStatusEv, err)
	}

	// 6. session.idle
	idleEv, err := adp.TranslateInbound(readFixture(t, "session_idle.json"), agent.InboundSSE)
	if err != nil || idleEv == nil || idleEv.Kind != proto.EventTurnCompleted || idleEv.TurnState != proto.TurnStateTurnDone {
		t.Fatalf("session.idle failed: ev=%+v err=%v", idleEv, err)
	}

	// 7. session.error with secret redaction
	errEv, err := adp.TranslateInbound(readFixture(t, "session_error.json"), agent.InboundSSE)
	if err != nil || errEv == nil || errEv.Kind != proto.EventTurnFailed || errEv.TurnState != proto.TurnStateError {
		t.Fatalf("session.error failed: ev=%+v err=%v", errEv, err)
	}
	if strings.Contains(errEv.SummaryRedacted, "sk-ant-api03-secretTokenValue123456") || !strings.Contains(errEv.SummaryRedacted, "[REDACTED]") {
		t.Fatalf("session.error secret not redacted: %q", errEv.SummaryRedacted)
	}

	// 8. session.created
	createdEv, err := adp.TranslateInbound(readFixture(t, "session_created.json"), agent.InboundSSE)
	if err != nil || createdEv == nil || createdEv.Kind != proto.EventSessionStarted || createdEv.TurnState != proto.TurnStateIdle {
		t.Fatalf("session.created failed: ev=%+v err=%v", createdEv, err)
	}

	// 9. message.updated fallback variants
	msgDoneEv, err := adp.TranslateInbound(readFixture(t, "message_updated_assistant.json"), agent.InboundSSE)
	if err != nil || msgDoneEv == nil || msgDoneEv.Kind != proto.EventTurnCompleted {
		t.Fatalf("message.updated completed failed: ev=%+v err=%v", msgDoneEv, err)
	}
	msgToolEv, err := adp.TranslateInbound([]byte(`{"type":"message.updated","properties":{"info":{"sessionID":"ses_01","role":"assistant","finish":"tool-calls","time":{"created":1000,"completed":2000}}}}`), agent.InboundSSE)
	if err != nil || msgToolEv == nil || msgToolEv.Kind != proto.EventTurnWorking || msgToolEv.TurnState != proto.TurnStateToolRunning {
		t.Fatalf("message.updated tool-calls failed: ev=%+v err=%v", msgToolEv, err)
	}
	msgWorkingEv, err := adp.TranslateInbound([]byte(`{"type":"message.updated","properties":{"info":{"sessionID":"ses_01","role":"assistant","time":{"created":1000}}}}`), agent.InboundSSE)
	if err != nil || msgWorkingEv == nil || msgWorkingEv.Kind != proto.EventTurnWorking {
		t.Fatalf("message.updated working failed: ev=%+v err=%v", msgWorkingEv, err)
	}
	msgErrEv, err := adp.TranslateInbound([]byte(`{"type":"message.updated","properties":{"info":{"sessionID":"ses_01","role":"assistant","error":{"name":"ProviderError","message":"timeout"}}}}`), agent.InboundSSE)
	if err != nil || msgErrEv == nil || msgErrEv.Kind != proto.EventTurnFailed {
		t.Fatalf("message.updated error failed: ev=%+v err=%v", msgErrEv, err)
	}
	msgUserEv, err := adp.TranslateInbound([]byte(`{"type":"message.updated","properties":{"info":{"sessionID":"ses_01","role":"user"}}}`), agent.InboundSSE)
	if err != nil || msgUserEv != nil {
		t.Fatalf("message.updated user should be skipped, got ev=%v err=%v", msgUserEv, err)
	}

	// 10. Benign non-canonical event skipped cleanly.
	noiseEv, err := adp.TranslateInbound([]byte(`{"type":"server.heartbeat","properties":{}}`), agent.InboundSSE)
	if err != nil || noiseEv != nil {
		t.Fatalf("heartbeat should return (nil, nil), got (%v, %v)", noiseEv, err)
	}
}

func TestTranslateInboundRejectsMalformedOversizedAndTraversal(t *testing.T) {
	adp, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	if _, err := adp.TranslateInbound(readFixture(t, "malformed.json"), agent.InboundSSE); err == nil {
		t.Fatal("expected error for malformed.json")
	}
	if _, err := adp.TranslateInbound([]byte(`{"type":"session.idle","properties":{"sessionID":"s1"}}`), agent.InboundKind("bogus")); err == nil {
		t.Fatal("expected error for invalid InboundKind")
	}
	oversized := bytes.Repeat([]byte("a"), MaxInboundEventBytes+1)
	if _, err := adp.TranslateInbound(oversized, agent.InboundSSE); err == nil {
		t.Fatal("expected error for oversized inbound payload")
	}

	badPayloads := []string{
		``,
		`   `,
		`[]`,
		`null`,
		`{}`,
		`{"payload":"not-an-object"}`,
		`{"payload":{}}`,
		`{"type":"session.idle","properties":{"sessionID":"s1"}} trailing`,
		`{"type":"permission.asked","properties":{"sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"..","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":".","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"../admin","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"foo/../bar","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"foo/./bar","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"..\\admin","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"foo\\..\\bar","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"per\n1","sessionID":"s1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"per_1","permission":"bash"}}`,
		`{"type":"permission.asked","properties":{"id":"per_1","sessionID":"s1"}}`,
		`{"type":"permission.replied","properties":{"sessionID":"s1","requestID":"per_1","reply":"maybe"}}`,
		`{"type":"session.status","properties":{"sessionID":"s1"}}`,
		`{"type":"session.status","properties":{"sessionID":"s1","status":123}}`,
		`{"type":"session.idle","properties":{}}`,
		`{"type":"session.error","properties":{}}`,
		`{"type":"message.updated","properties":{}}`,
	}
	for _, p := range badPayloads {
		if _, err := adp.TranslateInbound([]byte(p), agent.InboundSSE); err == nil {
			t.Fatalf("expected error for invalid payload: %s", p)
		}
	}
}

func TestBoundedMapsAndSessionBinding(t *testing.T) {
	adp, err := New(WithMaxTrackedEntries(4), WithClock(fixedClock(1765070000000)))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	patch, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:   "airtty-pty-42",
		WorkspaceID: "ws-core",
		NodeID:      "mac-local",
	})
	if err != nil {
		t.Fatalf("PrepareSession: %v", err)
	}
	if err := adp.BindSession("airtty-pty-42", "ses_vendor_42"); err != nil {
		t.Fatalf("BindSession: %v", err)
	}

	var ids []string
	for i := 0; i < 10; i++ {
		raw := fmt.Sprintf(`{"type":"permission.asked","properties":{"id":"per_%d","sessionID":"ses_vendor_42","permission":"bash","patterns":["echo %d"]}}`, i, i)
		ev, err := adp.TranslateInbound([]byte(raw), agent.InboundSSE)
		if err != nil {
			t.Fatalf("TranslateInbound %d: %v", i, err)
		}
		if ev.SessionID != "airtty-pty-42" || ev.WorkspaceID != "ws-core" || ev.NodeID != "mac-local" {
			t.Fatalf("unexpected bound session metadata: %+v", ev)
		}
		ids = append(ids, ev.Approval.ApprovalID)
	}
	if got := adp.TrackedApprovals(); got != 4 {
		t.Fatalf("TrackedApprovals = %d, want 4", got)
	}
	if _, ok := adp.LookupReplyInfo(ids[0]); ok {
		t.Fatal("oldest approval should have been evicted")
	}
	if _, ok := adp.LookupReplyInfo(ids[9]); !ok {
		t.Fatal("newest approval should remain tracked")
	}

	adp.ForgetApproval(ids[9])
	if got := adp.TrackedApprovals(); got != 3 {
		t.Fatalf("after ForgetApproval TrackedApprovals = %d, want 3", got)
	}

	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("SafeCleanup: %v", err)
	}
	if got := adp.TrackedApprovals(); got != 0 {
		t.Fatalf("cleanup should clear session approvals, got %d", got)
	}
}

func TestPolicyEnginePrecedenceAndDuplicateTierGuard(t *testing.T) {
	nowMs := int64(1765070000000)
	adp, err := New(WithClock(fixedClock(nowMs)))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}
	if _, err := adp.PrepareSession(agent.SessionLaunchSpec{
		SessionID:   "airtty-pol",
		WorkspaceID: "ws-pol",
		WorkDir:     "/Users/alice/workspace/repo",
	}); err != nil {
		t.Fatalf("PrepareSession: %v", err)
	}
	if err := adp.BindSession("airtty-pol", "ses_pol"); err != nil {
		t.Fatalf("BindSession: %v", err)
	}

	cases := []struct {
		name     string
		payload  string
		wantTier proto.PolicyTier
		wantRule string // prefix match when non-empty
	}{
		{
			name:     "bash rm -rf escalates to Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_rm","sessionID":"ses_pol","permission":"bash","metadata":{"command":"rm -rf /"}}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "bash sudo escalates to Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_sudo","sessionID":"ses_pol","permission":"bash","patterns":["sudo id"]}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "bash multi-pattern catches dangerous second pattern",
			payload:  `{"type":"permission.asked","properties":{"id":"p_multi","sessionID":"ses_pol","permission":"bash","patterns":["git status","rm -rf /tmp/prod"]}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "edit .env escalates to Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_env_w","sessionID":"ses_pol","permission":"edit","metadata":{"filePath":"/Users/alice/workspace/repo/.env"}}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "write ~/.ssh/id_rsa escalates to Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_ssh","sessionID":"ses_pol","permission":"write","metadata":{"path":"~/.ssh/id_rsa"}}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "edit outside authoritative WorkDir escalates even if wrapped directory lies",
			payload:  `{"directory":"/etc","payload":{"type":"permission.asked","properties":{"id":"p_esc","sessionID":"ses_pol","permission":"edit","metadata":{"filePath":"/etc/hosts"}}}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "edit outside wrapped directory escalates when unbound",
			payload:  `{"directory":"/Users/alice/workspace/repo","payload":{"type":"permission.asked","properties":{"id":"p_esc2","sessionID":"ses_unbound","permission":"patch","metadata":{"filePath":"/etc/passwd"}}}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "builtin.tier_c.",
		},
		{
			name:     "edit inside workspace stays Tier B",
			payload:  `{"type":"permission.asked","properties":{"id":"p_ok_e","sessionID":"ses_pol","permission":"edit","metadata":{"filePath":"/Users/alice/workspace/repo/main.go"}}}`,
			wantTier: proto.PolicyTierBAsk,
		},
		{
			name:     "read .env elevates to Tier B instead of Tier A",
			payload:  `{"type":"permission.asked","properties":{"id":"p_env_r","sessionID":"ses_pol","permission":"read","metadata":{"filePath":"/Users/alice/workspace/repo/.env"}}}`,
			wantTier: proto.PolicyTierBAsk,
			wantRule: "builtin.tier_b.secret_path_read",
		},
		{
			name:     "read multi-pattern catches .env second entry",
			payload:  `{"type":"permission.asked","properties":{"id":"p_env_r2","sessionID":"ses_pol","permission":"read","patterns":["/Users/alice/workspace/repo/README.md","/Users/alice/workspace/repo/.env"]}}`,
			wantTier: proto.PolicyTierBAsk,
			wantRule: "builtin.tier_b.secret_path_read",
		},
		{
			name:     "read normal file stays Tier A",
			payload:  `{"type":"permission.asked","properties":{"id":"p_read","sessionID":"ses_pol","permission":"read","metadata":{"filePath":"/Users/alice/workspace/repo/README.md"}}}`,
			wantTier: proto.PolicyTierAAuto,
		},
		{
			name:     "manifest external_directory preserves Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_ext","sessionID":"ses_pol","permission":"external_directory","patterns":["/opt/other"]}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "opencode.external_directory",
		},
		{
			name:     "manifest doom_loop preserves Tier C",
			payload:  `{"type":"permission.asked","properties":{"id":"p_loop","sessionID":"ses_pol","permission":"doom_loop"}}`,
			wantTier: proto.PolicyTierCEscalate,
			wantRule: "opencode.doom_loop",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ev, err := adp.TranslateInbound([]byte(tc.payload), agent.InboundSSE)
			if err != nil || ev == nil || ev.Approval == nil {
				t.Fatalf("TranslateInbound failed: ev=%v err=%v", ev, err)
			}
			if ev.Approval.PolicyTier != tc.wantTier {
				t.Fatalf("PolicyTier = %q, want %q (risk=%q rule=%q)", ev.Approval.PolicyTier, tc.wantTier, ev.Approval.RiskLevel, ev.Approval.PolicyRuleID)
			}
			if tc.wantRule != "" && !strings.HasPrefix(ev.Approval.PolicyRuleID, tc.wantRule) {
				t.Fatalf("PolicyRuleID = %q, want prefix %q", ev.Approval.PolicyRuleID, tc.wantRule)
			}
		})
	}

	// Duplicate permission.asked with same (sessionID, requestID) cannot downgrade
	// tracked Tier C or extend its earlier expiration timestamp.
	firstEv, err := adp.TranslateInbound([]byte(`{"type":"permission.asked","properties":{"id":"p_dup","sessionID":"ses_pol","permission":"bash","metadata":{"command":"rm -rf /"},"time":{"created":1765070000000}}}`), agent.InboundSSE)
	if err != nil || firstEv.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("first duplicate test failed: ev=%+v err=%v", firstEv, err)
	}
	dupEv, err := adp.TranslateInbound([]byte(`{"type":"permission.asked","properties":{"id":"p_dup","sessionID":"ses_pol","permission":"read","patterns":["README.md"],"time":{"created":1765070099000}}}`), agent.InboundSSE)
	if err != nil {
		t.Fatalf("second duplicate failed: %v", err)
	}
	if dupEv.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("duplicate downgraded PolicyTier to %q", dupEv.Approval.PolicyTier)
	}
	if dupEv.Approval.ExpiresAtUnixMs != firstEv.Approval.ExpiresAtUnixMs {
		t.Fatalf("duplicate extended expiry from %d to %d", firstEv.Approval.ExpiresAtUnixMs, dupEv.Approval.ExpiresAtUnixMs)
	}
	// Cached Tier C cannot be bypassed by caller passing PolicyTierBAsk!
	body, code, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: firstEv.Approval.ApprovalID, AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk},
		proto.ApprovalDecision{ApprovalID: firstEv.Approval.ApprovalID, Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs + 1000},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"once"}` {
		t.Fatalf("caller downgrade attempt = (%s, %d, %v), want once", body, code, err)
	}
}

func TestTranslateDecision(t *testing.T) {
	nowMs := int64(1765070000000)
	adp, err := New(WithClock(fixedClock(nowMs)))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	// Allow once
	body, code, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-1", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk},
		proto.ApprovalDecision{ApprovalID: "apr-1", Allow: true, Scope: proto.ApprovalScopeOnce, Source: proto.DecisionUserMobile, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"once"}` {
		t.Fatalf("allow once = (%s, %d, %v)", body, code, err)
	}

	// Allow workspace -> always (for Tier B)
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-2", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk},
		proto.ApprovalDecision{ApprovalID: "apr-2", Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"always"}` {
		t.Fatalf("allow always = (%s, %d, %v)", body, code, err)
	}

	// Defense in depth: Tier C workspace scope downgraded to once!
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-3", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierCEscalate},
		proto.ApprovalDecision{ApprovalID: "apr-3", Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"once"}` {
		t.Fatalf("tier C allow = (%s, %d, %v), want once", body, code, err)
	}

	// Fail closed: unknown/evicted PolicyTier with workspace scope MUST downgrade to once (never always)!
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-unknown-tier", AgentKind: proto.AgentKindOpenCode},
		proto.ApprovalDecision{ApprovalID: "apr-unknown-tier", Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"once"}` {
		t.Fatalf("unknown tier workspace allow = (%s, %d, %v), want once", body, code, err)
	}

	// Reject allow on terminal non-approved statuses (denied, expired, superseded).
	for _, st := range []proto.ApprovalStatus{proto.ApprovalDenied, proto.ApprovalExpired, proto.ApprovalSuperseded} {
		if _, _, err := adp.TranslateDecision(
			proto.ApprovalEnvelope{ApprovalID: "apr-term", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk, Status: st},
			proto.ApprovalDecision{ApprovalID: "apr-term", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
		); err == nil {
			t.Fatalf("expected error allowing terminal status %q", st)
		}
	}

	// Reject allow when decidedAt >= expiresAt, or when pending and clock >= expiresAt.
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-exp1", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk, Status: proto.ApprovalApproved, ExpiresAtUnixMs: nowMs},
		proto.ApprovalDecision{ApprovalID: "apr-exp1", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	); !errors.Is(err, agent.ErrApprovalExpired) {
		t.Fatalf("decidedAt == expiresAt: got err=%v, want ErrApprovalExpired", err)
	}
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-exp2", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk, Status: proto.ApprovalPending, ExpiresAtUnixMs: nowMs},
		proto.ApprovalDecision{ApprovalID: "apr-exp2", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs - 1000},
	); !errors.Is(err, agent.ErrApprovalExpired) {
		t.Fatalf("pending now == expiresAt: got err=%v, want ErrApprovalExpired", err)
	}
	// Deny on expired envelope MUST still succeed (for proactive fail-closed timeout rejection).
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-exp2", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierBAsk, Status: proto.ApprovalExpired, ExpiresAtUnixMs: nowMs},
		proto.ApprovalDecision{ApprovalID: "apr-exp2", Allow: false, Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: nowMs + 1000},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"reject"}` {
		t.Fatalf("deny on expired = (%s, %d, %v), want reject", body, code, err)
	}

	// Reject auto_policy allow on Tier C (envelope or cached).
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-tc-auto", AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierCEscalate},
		proto.ApprovalDecision{ApprovalID: "apr-tc-auto", Allow: true, Source: proto.DecisionAutoPolicy, DecidedAtUnixMs: nowMs},
	); err == nil {
		t.Fatal("expected error for auto_policy allowing Tier C envelope")
	}
	tcEv, err := adp.TranslateInbound([]byte(`{"type":"permission.asked","properties":{"id":"p_tc","sessionID":"ses_tc","permission":"doom_loop"}}`), agent.InboundSSE)
	if err != nil {
		t.Fatalf("TranslateInbound doom_loop: %v", err)
	}
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: tcEv.Approval.ApprovalID, AgentKind: proto.AgentKindOpenCode, PolicyTier: proto.PolicyTierAAuto},
		proto.ApprovalDecision{ApprovalID: tcEv.Approval.ApprovalID, Allow: true, Source: proto.DecisionAutoPolicy, DecidedAtUnixMs: nowMs},
	); err == nil {
		t.Fatal("expected error for auto_policy allowing cached Tier C approval")
	}
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: tcEv.Approval.ApprovalID, SessionID: "wrong-session", AgentKind: proto.AgentKindOpenCode},
		proto.ApprovalDecision{ApprovalID: tcEv.Approval.ApprovalID, Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	); err == nil {
		t.Fatal("expected error for mismatched sessionId against tracked record")
	}

	// Reject without reason
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-4", AgentKind: proto.AgentKindOpenCode},
		proto.ApprovalDecision{ApprovalID: "apr-4", Allow: false, Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || string(body) != `{"reply":"reject"}` {
		t.Fatalf("reject plain = (%s, %d, %v)", body, code, err)
	}

	// Reject with secret-bearing reason -> redacted message
	body, code, err = adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-5", AgentKind: proto.AgentKindOpenCode},
		proto.ApprovalDecision{ApprovalID: "apr-5", Allow: false, Reason: "Denied token=sk-proj-AbCdEf1234567890XyZ", Source: proto.DecisionUserMobile, DecidedAtUnixMs: nowMs},
	)
	if err != nil || code != 0 || strings.Contains(string(body), "sk-proj-") || !strings.Contains(string(body), `"reply":"reject"`) || !strings.Contains(string(body), `[REDACTED]`) {
		t.Fatalf("reject redacted = (%s, %d, %v)", body, code, err)
	}

	// Fail-closed validation errors
	if _, _, err := adp.TranslateDecision(proto.ApprovalEnvelope{}, proto.ApprovalDecision{}); err == nil {
		t.Fatal("expected error for empty decision")
	}
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-a"},
		proto.ApprovalDecision{ApprovalID: "apr-b", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	); err == nil {
		t.Fatal("expected error for mismatched approvalId")
	}
	if _, _, err := adp.TranslateDecision(
		proto.ApprovalEnvelope{ApprovalID: "apr-a", AgentKind: proto.AgentKindClaude},
		proto.ApprovalDecision{ApprovalID: "apr-a", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs},
	); err == nil {
		t.Fatal("expected error for mismatched agentKind")
	}
}

func TestLoopbackValidationTransportAndDialContext(t *testing.T) {
	// Valid loopback base URLs.
	for _, valid := range []string{
		"http://127.0.0.1:4096",
		"http://127.0.0.1:4096/",
		"http://127.0.0.2:8080",
		"http://[::1]:4096",
		"http://localhost:4096",
		"https://127.0.0.1:4443",
	} {
		if _, _, err := ValidateLoopbackBaseURL(valid); err != nil {
			t.Fatalf("expected valid loopback URL %q, got err: %v", valid, err)
		}
	}

	// Rejected SSRF / non-loopback / malformed base URLs.
	for _, invalid := range []string{
		"",
		"ftp://127.0.0.1:4096",
		"http://example.com:4096",
		"http://169.254.169.254",
		"http://10.0.0.1:4096",
		"http://192.168.1.5:4096",
		"http://0.0.0.0:4096",
		"http://[::]:4096",
		"http://[::1%25en0]:4096",
		"http://evil.localhost:4096",
		"http://127.0.0.1.nip.io:4096",
		"http://user:pass@127.0.0.1:4096",
		"http://127.0.0.1:4096?foo=bar",
		"http://127.0.0.1:4096?",
		"http://127.0.0.1:4096#",
		"http://127.0.0.1:4096#frag",
		"http://127.0.0.1:4096/../admin",
		"http://127.0.0.1:99999",
		"http://127.0.0.1:0",
		"http://127.0.0.1:4096\r\nX-Injected: 1",
	} {
		if _, err := NewSSEClient(SSEClientConfig{BaseURL: invalid}); !errors.Is(err, ErrNonLoopbackURL) {
			t.Fatalf("URL %q: got err=%v, want ErrNonLoopbackURL", invalid, err)
		}
	}

	// Malformed URL error must never echo embedded credentials.
	if _, _, err := ValidateLoopbackBaseURL("http://admin:superSecretCred@127.0.0.1:bad%zzport"); err == nil || strings.Contains(err.Error(), "superSecretCred") {
		t.Fatalf("expected sanitized malformed URL error without secret, got: %v", err)
	}

	// Default client N10 transport invariants: Proxy == nil & CheckRedirect == ErrUseLastResponse.
	client, err := NewSSEClient(SSEClientConfig{BaseURL: "http://127.0.0.1:4096"})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}
	tr, ok := client.client.Transport.(*http.Transport)
	if !ok {
		t.Fatalf("expected *http.Transport, got %T", client.client.Transport)
	}
	if tr.Proxy != nil {
		t.Fatal("N10 violation: http.Transport.Proxy MUST be explicitly nil")
	}
	if err := client.client.CheckRedirect(nil, nil); !errors.Is(err, http.ErrUseLastResponse) {
		t.Fatalf("CheckRedirect returned %v, want http.ErrUseLastResponse", err)
	}

	// Reject injected *http.Transport with non-nil Proxy (N10).
	if _, err := NewSSEClient(SSEClientConfig{
		BaseURL:   "http://127.0.0.1:4096",
		Transport: &http.Transport{Proxy: http.ProxyFromEnvironment},
	}); err == nil {
		t.Fatal("expected error rejecting *http.Transport with Proxy != nil")
	}

	// Custom *http.Transport with Proxy: nil and nil DialContext gets cloned with loopbackOnlyDialContext.
	customTr := &http.Transport{Proxy: nil}
	customClient, err := NewSSEClient(SSEClientConfig{
		BaseURL:   "http://localhost:4096",
		Transport: customTr,
	})
	if err != nil {
		t.Fatalf("NewSSEClient custom transport: %v", err)
	}
	installedTr, ok := customClient.client.Transport.(*http.Transport)
	if !ok || installedTr == customTr || installedTr.DialContext == nil || installedTr.Proxy != nil {
		t.Fatalf("expected cloned *http.Transport with Proxy: nil and loopback DialContext")
	}

	// loopbackOnlyDialContext blocks DNS rebinding, mixed resolutions, non-localhost DNS lookups, and scoped IPs.
	dialer := &net.Dialer{Timeout: time.Second}
	lookupCalled := false
	rebindDial := loopbackOnlyDialContext(dialer, func(_ context.Context, _, host string) ([]netip.Addr, error) {
		lookupCalled = true
		return []netip.Addr{netip.MustParseAddr("127.0.0.1"), netip.MustParseAddr("169.254.169.254")}, nil
	})
	if _, err := rebindDial(context.Background(), "tcp", "example.com:80"); !errors.Is(err, ErrNonLoopbackURL) || lookupCalled {
		t.Fatalf("non-localhost must be rejected without DNS lookup: err=%v lookupCalled=%v", err, lookupCalled)
	}
	if _, err := rebindDial(context.Background(), "tcp", "localhost:4096"); !errors.Is(err, ErrNonLoopbackURL) || !lookupCalled {
		t.Fatalf("mixed loopback+non-loopback resolution must be rejected: err=%v", err)
	}
	if _, err := rebindDial(context.Background(), "tcp", "8.8.8.8:443"); !errors.Is(err, ErrNonLoopbackURL) {
		t.Fatalf("non-loopback IPv4 must be rejected: err=%v", err)
	}
	if _, err := rebindDial(context.Background(), "tcp", "[::1%en0]:4096"); !errors.Is(err, ErrNonLoopbackURL) {
		t.Fatalf("scoped IPv6 loopback must be rejected: err=%v", err)
	}
	emptyDial := loopbackOnlyDialContext(dialer, func(context.Context, string, string) ([]netip.Addr, error) {
		return nil, nil
	})
	if _, err := emptyDial(context.Background(), "tcp", "localhost:4096"); !errors.Is(err, ErrNonLoopbackURL) {
		t.Fatalf("empty lookup must fail closed: err=%v", err)
	}
}

func TestSSEClientWatchEventsGoldenStreamAndPipe(t *testing.T) {
	adp, err := New(WithClock(fixedClock(1765070100000)))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}
	fixture := readFixture(t, "global_events.sse")

	// Prepend UTF-8 BOM and exercise CRLF/bare-CR compatibility via io.Pipe.
	pr, pw := io.Pipe()
	go func() {
		_, _ = pw.Write([]byte{0xEF, 0xBB, 0xBF})
		_, _ = pw.Write(bytes.ReplaceAll(fixture, []byte("\n"), []byte("\r\n")))
		_ = pw.Close()
	}()

	password := "test-secret-password-256bit"
	wantAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte("opencode:"+password))
	var calls atomic.Int32
	var seenLastID string

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	client, err := NewSSEClient(SSEClientConfig{
		BaseURL:       "http://127.0.0.1:4096",
		Password:      password,
		Adapter:       adp,
		MaxReconnects: 1,
		Sleep:         func(context.Context, time.Duration) error { return nil },
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			n := calls.Add(1)
			if r.Method != http.MethodGet || r.URL.Path != "/global/event" {
				t.Errorf("unexpected request: %s %s", r.Method, r.URL.String())
			}
			if r.Header.Get("Accept") != "text/event-stream" {
				t.Errorf("missing Accept: text/event-stream header")
			}
			if r.Header.Get("Authorization") != wantAuth {
				t.Errorf("Authorization = %q, want %q", r.Header.Get("Authorization"), wantAuth)
			}
			if n == 1 {
				return newHTTPResponse(http.StatusOK, "text/event-stream; charset=utf-8", pr), nil
			}
			seenLastID = r.Header.Get("Last-Event-ID")
			cancel()
			return nil, context.Canceled
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}

	var got []proto.AgentEvent
	err = client.WatchEvents(ctx, func(_ context.Context, ev proto.AgentEvent) error {
		got = append(got, ev)
		return nil
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("WatchEvents err = %v, want context.Canceled", err)
	}

	wantKinds := []proto.AgentEventKind{
		proto.EventSessionStarted,
		proto.EventTurnWorking,
		proto.EventApprovalRequested,
		proto.EventApprovalResolved,
		proto.EventTurnCompleted,
	}
	if len(got) != len(wantKinds) {
		t.Fatalf("got %d events (%+v), want %d", len(got), got, len(wantKinds))
	}
	for i, wk := range wantKinds {
		if got[i].Kind != wk {
			t.Fatalf("event[%d].Kind = %q, want %q", i, got[i].Kind, wk)
		}
		if err := got[i].Validate(); err != nil {
			t.Fatalf("event[%d] invalid: %v", i, err)
		}
	}
	// Multi-line data: permission.asked correlated with permission.replied.
	if got[2].Approval.ApprovalID != got[3].Approval.ApprovalID {
		t.Fatalf("expected matching ApprovalID between requested (%q) and replied (%q)", got[2].Approval.ApprovalID, got[3].Approval.ApprovalID)
	}
	if got[2].Approval.CommandPreviewRedacted != "go test ./..." {
		t.Fatalf("multi-line preview = %q", got[2].Approval.CommandPreviewRedacted)
	}
	if seenLastID != "7" {
		t.Fatalf("reconnect Last-Event-ID = %q, want 7", seenLastID)
	}

	// Verify live bare-CR non-blocking dispatch, malformed-event resilience, and handler-error stop.
	pr2, pw2 := io.Pipe()
	var malformedCount atomic.Int32
	errStop := errors.New("stop-after-event")
	c2, err := NewSSEClient(SSEClientConfig{
		BaseURL: "http://127.0.0.1:4096",
		OnError: func(error) { malformedCount.Add(1) },
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			return newHTTPResponse(http.StatusOK, "text/event-stream", pr2), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient c2: %v", err)
	}
	go func() {
		_, _ = pw2.Write([]byte("data: {broken\r\rdata: {\"type\":\"session.idle\",\"properties\":{\"sessionID\":\"ses_cr\"}}\r\r"))
		// Keep pipe open until handler returns errStop to prove bare \r does not block on Peek(1).
	}()
	err = c2.WatchEvents(context.Background(), func(_ context.Context, ev proto.AgentEvent) error {
		if ev.Kind != proto.EventTurnCompleted {
			t.Errorf("unexpected kind %q", ev.Kind)
		}
		return errStop
	})
	_ = pw2.Close()
	if !errors.Is(err, errStop) {
		t.Fatalf("expected errStop, got %v", err)
	}
	if malformedCount.Load() != 1 {
		t.Fatalf("expected 1 malformed event callback, got %d", malformedCount.Load())
	}
}

func TestSSEClientLargeLineOver64KiBAndMaxSizeRejection(t *testing.T) {
	// 128 KiB single SSE data line must succeed (exceeds bufio.Scanner's 64 KiB limit).
	largeFiller := strings.Repeat("x", 128*1024)
	largePayload := fmt.Sprintf(`{"type":"permission.asked","properties":{"id":"per_big","sessionID":"ses_big","permission":"bash","metadata":{"command":"echo %s"}}}`, largeFiller)
	stream := "data: " + largePayload + "\n\n"

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	client, err := NewSSEClient(SSEClientConfig{
		BaseURL: "http://127.0.0.1:4096",
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			return newHTTPResponse(http.StatusOK, "text/event-stream", io.NopCloser(strings.NewReader(stream))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}

	var gotEvent *proto.AgentEvent
	err = client.WatchEvents(ctx, func(_ context.Context, ev proto.AgentEvent) error {
		cp := ev
		gotEvent = &cp
		cancel()
		return nil
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("WatchEvents err = %v, want context.Canceled", err)
	}
	if gotEvent == nil || gotEvent.Kind != proto.EventApprovalRequested {
		t.Fatalf("expected approval.requested from 128 KiB line, got %+v", gotEvent)
	}

	// Single oversized line WITHOUT newline must fail fast with ErrEventTooLarge.
	var reportedErrs []error
	smallClient, err := NewSSEClient(SSEClientConfig{
		BaseURL:       "http://127.0.0.1:4096",
		MaxEventBytes: 1024,
		MaxReconnects: 1,
		Sleep:         func(context.Context, time.Duration) error { return nil },
		OnError:       func(e error) { reportedErrs = append(reportedErrs, e) },
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			return newHTTPResponse(http.StatusOK, "text/event-stream", io.NopCloser(strings.NewReader("data: "+strings.Repeat("z", 4096)))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient small: %v", err)
	}
	err = smallClient.WatchEvents(context.Background(), func(context.Context, proto.AgentEvent) error { return nil })
	if !errors.Is(err, ErrEventTooLarge) {
		t.Fatalf("single oversized line err = %v, want ErrEventTooLarge", err)
	}
	if len(reportedErrs) == 0 || !errors.Is(reportedErrs[0], ErrEventTooLarge) {
		t.Fatalf("expected OnError to capture ErrEventTooLarge, got %v", reportedErrs)
	}

	// Multi-line data accumulation exceeding MaxEventBytes must also fail with ErrEventTooLarge.
	multiStream := strings.Repeat("data: "+strings.Repeat("m", 300)+"\n", 5) + "\n"
	multiClient, err := NewSSEClient(SSEClientConfig{
		BaseURL:       "http://127.0.0.1:4096",
		MaxEventBytes: 1024,
		MaxReconnects: 1,
		Sleep:         func(context.Context, time.Duration) error { return nil },
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			return newHTTPResponse(http.StatusOK, "text/event-stream", io.NopCloser(strings.NewReader(multiStream))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient multi: %v", err)
	}
	if err := multiClient.WatchEvents(context.Background(), func(context.Context, proto.AgentEvent) error { return nil }); !errors.Is(err, ErrEventTooLarge) {
		t.Fatalf("multi-line oversized err = %v, want ErrEventTooLarge", err)
	}

	// Guard maxEventBytes near math.MaxInt against signed integer overflow.
	ctxOverflow, cancelOverflow := context.WithCancel(context.Background())
	defer cancelOverflow()
	overflowClient, err := NewSSEClient(SSEClientConfig{
		BaseURL:       "http://127.0.0.1:4096",
		MaxEventBytes: math.MaxInt,
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			return newHTTPResponse(http.StatusOK, "text/event-stream", io.NopCloser(strings.NewReader("data: {\"type\":\"session.idle\",\"properties\":{\"sessionID\":\"ses_max\"}}\n\n"))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient MaxInt: %v", err)
	}
	if err := overflowClient.WatchEvents(ctxOverflow, func(context.Context, proto.AgentEvent) error {
		cancelOverflow()
		return nil
	}); !errors.Is(err, context.Canceled) {
		t.Fatalf("MaxInt WatchEvents err = %v, want context.Canceled", err)
	}
}

func TestSSEClientBackoffAuthStopAndRedirectBlock(t *testing.T) {
	// 1. Exponential backoff capped at MaxBackoff, reset after delivering a canonical event.
	var sleeps []time.Duration
	var attempt int
	client, err := NewSSEClient(SSEClientConfig{
		BaseURL:        "http://127.0.0.1:4096",
		InitialBackoff: 100 * time.Millisecond,
		MaxBackoff:     350 * time.Millisecond,
		MaxReconnects:  4,
		Sleep: func(_ context.Context, d time.Duration) error {
			sleeps = append(sleeps, d)
			return nil
		},
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			attempt++
			if attempt == 4 {
				// Deliver one canonical event then EOF -> resets backoff to initial 100ms!
				body := "data: {\"type\":\"session.idle\",\"properties\":{\"sessionID\":\"ses_1\"}}\n\n"
				return newHTTPResponse(http.StatusOK, "text/event-stream", io.NopCloser(strings.NewReader(body))), nil
			}
			return newHTTPResponse(http.StatusServiceUnavailable, "text/plain", io.NopCloser(strings.NewReader("starting"))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}
	_ = client.WatchEvents(context.Background(), func(context.Context, proto.AgentEvent) error { return nil })
	wantSleeps := []time.Duration{
		100 * time.Millisecond,
		200 * time.Millisecond,
		350 * time.Millisecond,
		100 * time.Millisecond,
	}
	if len(sleeps) != len(wantSleeps) {
		t.Fatalf("sleeps = %v, want %v", sleeps, wantSleeps)
	}
	for i := range wantSleeps {
		if sleeps[i] != wantSleeps[i] {
			t.Fatalf("sleeps[%d] = %s, want %s (all=%v)", i, sleeps[i], wantSleeps[i], sleeps)
		}
	}

	// 2. 401 and 403 stop immediately without reconnecting.
	for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden} {
		var calls, sleepCount int
		c, err := NewSSEClient(SSEClientConfig{
			BaseURL: "http://127.0.0.1:4096",
			Sleep: func(context.Context, time.Duration) error {
				sleepCount++
				return nil
			},
			Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
				calls++
				return newHTTPResponse(status, "text/plain", io.NopCloser(strings.NewReader("denied"))), nil
			}),
		})
		if err != nil {
			t.Fatalf("NewSSEClient: %v", err)
		}
		err = c.WatchEvents(context.Background(), func(context.Context, proto.AgentEvent) error { return nil })
		if !errors.Is(err, ErrUnauthorized) || calls != 1 || sleepCount != 0 {
			t.Fatalf("status %d: err=%v calls=%d sleeps=%d, want ErrUnauthorized/1/0", status, err, calls, sleepCount)
		}
	}

	// 3. 3xx redirect stops immediately and never follows Location.
	var redirCalls int
	rc, err := NewSSEClient(SSEClientConfig{
		BaseURL: "http://127.0.0.1:4096",
		Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			redirCalls++
			resp := newHTTPResponse(http.StatusFound, "text/plain", nil)
			resp.Header.Set("Location", "http://evil.example.com/steal")
			return resp, nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}
	if err := rc.WatchEvents(context.Background(), func(context.Context, proto.AgentEvent) error { return nil }); !errors.Is(err, ErrRedirectBlocked) || redirCalls != 1 {
		t.Fatalf("redirect watch: err=%v calls=%d", err, redirCalls)
	}
	if _, err := rc.DetectReplyRoute(context.Background()); !errors.Is(err, ErrRedirectBlocked) {
		t.Fatalf("redirect /doc: err=%v, want ErrRedirectBlocked", err)
	}
	if err := rc.ReplyPermission(context.Background(), ReplyInfo{RequestID: "per_1"}, proto.ApprovalDecision{
		ApprovalID: "apr-1", Allow: false, Source: proto.DecisionUserMac, DecidedAtUnixMs: 1,
	}); !errors.Is(err, ErrRedirectBlocked) {
		t.Fatalf("redirect reply: err=%v, want ErrRedirectBlocked", err)
	}
}

func TestReplyPermissionAndDetectReplyRoute(t *testing.T) {
	v1Doc := readFixture(t, "openapi_doc_v1.json")
	legacyDoc := readFixture(t, "openapi_doc_legacy.json")

	var (
		mu       sync.Mutex
		lastReq  *http.Request
		lastBody string
		docBody  = v1Doc
	)

	nowMs := int64(1765070200000)
	curNow := nowMs
	adp, err := New(WithClock(func() time.Time { return time.UnixMilli(curNow) }))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}
	client, err := NewSSEClient(SSEClientConfig{
		BaseURL:  "http://127.0.0.1:4096",
		Password: "pw-secret",
		Adapter:  adp,
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			mu.Lock()
			defer mu.Unlock()
			if r.Method == http.MethodGet && r.URL.Path == "/doc" {
				return newHTTPResponse(http.StatusOK, "application/json", io.NopCloser(bytes.NewReader(docBody))), nil
			}
			b, _ := io.ReadAll(r.Body)
			lastReq = r.Clone(r.Context())
			lastBody = string(b)
			return newHTTPResponse(http.StatusOK, "application/json", io.NopCloser(strings.NewReader("true"))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}

	// Detect v1 route (preferred even when legacy route also exists in OpenAPI doc).
	style, err := client.DetectReplyRoute(context.Background())
	if err != nil || style != ReplyRouteV1 || client.RouteStyle() != ReplyRouteV1 {
		t.Fatalf("DetectReplyRoute v1 = (%q, %v)", style, err)
	}

	// Track a real Tier B approval with tricky URL characters requiring escaping.
	specialID := "per_1/2?a=b#c%20d e"
	wantEscaped := "/permission/per_1%2F2%3Fa=b%23c%2520d%20e/reply"
	tierBEv, err := adp.TranslateInbound([]byte(fmt.Sprintf(
		`{"directory":"/repo","payload":{"type":"permission.asked","properties":{"id":%q,"sessionID":"ses_1","permission":"edit","metadata":{"filePath":"/repo/app.go"}}}}`,
		specialID,
	)), agent.InboundSSE)
	if err != nil || tierBEv.Approval.PolicyTier != proto.PolicyTierBAsk {
		t.Fatalf("track Tier B approval: ev=%+v err=%v", tierBEv, err)
	}
	tierBInfo, ok := adp.LookupReplyInfo(tierBEv.Approval.ApprovalID)
	if !ok {
		t.Fatal("expected tracked ReplyInfo for Tier B approval")
	}

	cases := []struct {
		info     ReplyInfo
		dec      proto.ApprovalDecision
		wantBody string
	}{
		{
			info:     tierBInfo,
			dec:      proto.ApprovalDecision{ApprovalID: tierBInfo.ApprovalID, Allow: true, Scope: proto.ApprovalScopeOnce, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs + 100},
			wantBody: `{"reply":"once"}`,
		},
		{
			info:     tierBInfo,
			dec:      proto.ApprovalDecision{ApprovalID: tierBInfo.ApprovalID, Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMobile, DecidedAtUnixMs: nowMs + 100},
			wantBody: `{"reply":"always"}`,
		},
		{
			// Untracked/evicted approval with workspace scope MUST fail closed to "once".
			info:     ReplyInfo{ApprovalID: "apr-evicted", RequestID: specialID, SessionID: "ses_1"},
			dec:      proto.ApprovalDecision{ApprovalID: "apr-evicted", Allow: true, Scope: proto.ApprovalScopeWorkspace, Source: proto.DecisionUserMobile, DecidedAtUnixMs: nowMs + 100},
			wantBody: `{"reply":"once"}`,
		},
		{
			info:     tierBInfo,
			dec:      proto.ApprovalDecision{ApprovalID: tierBInfo.ApprovalID, Allow: false, Reason: "blocked remotely", Source: proto.DecisionUserMobile, DecidedAtUnixMs: nowMs + 100},
			wantBody: `{"reply":"reject","message":"blocked remotely"}`,
		},
	}
	for _, tc := range cases {
		if err := client.ReplyPermission(context.Background(), tc.info, tc.dec); err != nil {
			t.Fatalf("ReplyPermission(%s): %v", tc.wantBody, err)
		}
		mu.Lock()
		gotEscaped := lastReq.URL.EscapedPath()
		gotQuery := lastReq.URL.RawQuery
		gotFrag := lastReq.URL.Fragment
		gotAuth := lastReq.Header.Get("Authorization")
		gotBody := lastBody
		mu.Unlock()
		if gotEscaped != wantEscaped || gotQuery != "" || gotFrag != "" {
			t.Fatalf("URL escaped=%q query=%q frag=%q, want %q", gotEscaped, gotQuery, gotFrag, wantEscaped)
		}
		if gotBody != tc.wantBody {
			t.Fatalf("body = %s, want %s", gotBody, tc.wantBody)
		}
		if !strings.HasPrefix(gotAuth, "Basic ") {
			t.Fatalf("missing Basic Auth header: %q", gotAuth)
		}
	}

	// Tracked approval whose TTL has elapsed rejects Allow via ReplyPermission, while reject still works.
	curNow = tierBEv.Approval.ExpiresAtUnixMs
	if err := client.ReplyPermission(context.Background(), tierBInfo, proto.ApprovalDecision{
		ApprovalID: tierBInfo.ApprovalID, Allow: true, Scope: proto.ApprovalScopeOnce, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs + 100,
	}); !errors.Is(err, agent.ErrApprovalExpired) {
		t.Fatalf("expired ReplyPermission allow: got err=%v, want ErrApprovalExpired", err)
	}
	if err := client.ReplyPermission(context.Background(), tierBInfo, proto.ApprovalDecision{
		ApprovalID: tierBInfo.ApprovalID, Allow: false, Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: curNow,
	}); err != nil {
		t.Fatalf("expired ReplyPermission reject should still succeed: %v", err)
	}
	curNow = nowMs

	// Detect legacy route and verify path format + escaping.
	mu.Lock()
	docBody = legacyDoc
	mu.Unlock()
	style, err = client.DetectReplyRoute(context.Background())
	if err != nil || style != ReplyRouteLegacy || client.RouteStyle() != ReplyRouteLegacy {
		t.Fatalf("DetectReplyRoute legacy = (%q, %v)", style, err)
	}
	if err := client.ReplyPermission(context.Background(), ReplyInfo{ApprovalID: "apr-1", RequestID: "per/9", SessionID: "ses/8"}, proto.ApprovalDecision{
		ApprovalID: "apr-1", Allow: true, Scope: proto.ApprovalScopeOnce, Source: proto.DecisionUserMac, DecidedAtUnixMs: nowMs,
	}); err != nil {
		t.Fatalf("legacy ReplyPermission: %v", err)
	}
	mu.Lock()
	gotLegacyPath := lastReq.URL.EscapedPath()
	mu.Unlock()
	if gotLegacyPath != "/session/ses%2F8/permissions/per%2F9" {
		t.Fatalf("legacy escaped path = %q", gotLegacyPath)
	}

	// Legacy route rejects missing sessionID; both reject embedded and exact traversal IDs.
	if err := client.ReplyPermission(context.Background(), ReplyInfo{RequestID: "per_9"}, cases[0].dec); err == nil {
		t.Fatal("expected error for missing sessionID on legacy route")
	}
	for _, badID := range []string{"", ".", "..", "../admin", "foo/../bar", "foo/./bar", `..\admin`, `foo\..\bar`, "foo/..", "foo/.", "per\x001", " per_1"} {
		if err := client.ReplyPermission(context.Background(), ReplyInfo{RequestID: badID, SessionID: "ses_1"}, cases[0].dec); err == nil {
			t.Fatalf("expected error for bad requestID %q", badID)
		}
	}

	// OpenAPI document missing reply routes or non-object "post": false returns an error.
	if _, err := DetectReplyRouteFromOpenAPI([]byte(`{"openapi":"3.1.0","paths":{"/health":{"get":{}}}}`)); err == nil {
		t.Fatal("expected error for OpenAPI without permission reply routes")
	}
	if _, err := DetectReplyRouteFromOpenAPI([]byte(`{"openapi":"3.1.0","paths":{"/permission/{id}/reply":{"post":false}}}`)); err == nil {
		t.Fatal("expected error for non-object post: false OpenAPI entry")
	}

	// Reject control characters in Basic Auth password.
	if _, err := NewSSEClient(SSEClientConfig{BaseURL: "http://127.0.0.1:4096", Password: "bad\r\npw"}); err == nil {
		t.Fatal("expected error for CR/LF in password")
	}
}

func TestConcurrentRaceSafety(t *testing.T) {
	adp, err := New(WithMaxTrackedEntries(64))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}
	client, err := NewSSEClient(SSEClientConfig{
		BaseURL:  "http://127.0.0.1:4096",
		Password: "race-password",
		Adapter:  adp,
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			if r.URL.Path == "/doc" {
				return newHTTPResponse(http.StatusOK, "application/json", io.NopCloser(strings.NewReader(`{"paths":{"/permission/{id}/reply":{"post":{}}}}`))), nil
			}
			return newHTTPResponse(http.StatusOK, "application/json", io.NopCloser(strings.NewReader("true"))), nil
		}),
	})
	if err != nil {
		t.Fatalf("NewSSEClient: %v", err)
	}

	const workers = 8
	const iters = 30
	var wg sync.WaitGroup
	errCh := make(chan error, workers*iters)

	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for i := 0; i < iters; i++ {
				sid := fmt.Sprintf("airtty-w%d-s%d", worker, i%4)
				ocSID := fmt.Sprintf("ses_w%d_%d", worker, i%4)
				reqID := fmt.Sprintf("per_w%d_%d", worker, i)

				patch, err := adp.PrepareSession(agent.SessionLaunchSpec{SessionID: sid})
				if err != nil {
					errCh <- err
					return
				}
				_ = adp.Manifest()
				_ = adp.BindSession(sid, ocSID)

				asked := fmt.Sprintf(`{"type":"permission.asked","properties":{"id":"%s","sessionID":"%s","permission":"bash","patterns":["go vet ./..."]}}`, reqID, ocSID)
				ev, err := adp.TranslateInbound([]byte(asked), agent.InboundSSE)
				if err != nil || ev == nil {
					errCh <- fmt.Errorf("asked failed: %v", err)
					return
				}
				info, ok := adp.LookupReplyInfo(ev.Approval.ApprovalID)
				if ok {
					dec := proto.ApprovalDecision{
						ApprovalID:      ev.Approval.ApprovalID,
						Allow:           i%2 == 0,
						Source:          proto.DecisionUserMac,
						DecidedAtUnixMs: time.Now().UnixMilli(),
					}
					if err := client.ReplyPermission(context.Background(), info, dec); err != nil {
						errCh <- err
						return
					}
				}
				if i%5 == 0 {
					_, _ = client.DetectReplyRoute(context.Background())
				}
				replied := fmt.Sprintf(`{"type":"permission.replied","properties":{"sessionID":"%s","requestID":"%s","reply":"once"}}`, ocSID, reqID)
				if _, err := adp.TranslateInbound([]byte(replied), agent.InboundSSE); err != nil {
					errCh <- err
					return
				}
				if i%10 == 0 {
					_ = patch.SafeCleanup()
				}
			}
		}(w)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("concurrent error: %v", err)
	}
	if adp.TrackedApprovals() > 64 {
		t.Fatalf("TrackedApprovals exceeded bound: %d", adp.TrackedApprovals())
	}
}
