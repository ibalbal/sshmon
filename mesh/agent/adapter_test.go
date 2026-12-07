package agent

import (
	"context"
	"errors"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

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
	return "", errors.New("executable not found")
}

func (s stubRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	return []byte(s.stdout[name]), []byte(s.stderr[name]), s.errs[name]
}

type stubAdapter struct {
	manifest AdapterManifest
}

func (a stubAdapter) Manifest() AdapterManifest { return a.manifest }

func (a stubAdapter) Probe(ctx context.Context, runner CommandRunner) ProbeResult {
	return ProbeManifest(ctx, a.manifest, runner)
}

func (a stubAdapter) PrepareSession(_ SessionLaunchSpec) (SessionLaunchPatch, error) {
	return SessionLaunchPatch{Tier: proto.IntegrationAdapterL1}, nil
}

func (a stubAdapter) TranslateInbound(_ []byte, _ InboundKind) (*proto.AgentEvent, error) {
	return nil, nil
}

func (a stubAdapter) TranslateDecision(_ proto.ApprovalEnvelope, _ proto.ApprovalDecision) ([]byte, int, error) {
	return []byte(`{"ok":true}`), 200, nil
}

func TestManifestParseAndFormatTimeout(t *testing.T) {
	raw := `{
		"id": "gemini",
		"displayName": "Gemini CLI",
		"binaryName": "gemini",
		"minVersion": "0.5.0",
		"probeArgs": ["--version"],
		"versionRegex": "gemini\\s+v?(\\d+\\.\\d+\\.\\d+)",
		"transportMode": "command_shim",
		"timeoutUnit": "ms",
		"defaultTimeoutSec": 300,
		"timeoutCeilingSec": 600,
		"isolationMethod": "env_temp_file",
		"capabilities": {
			"blockingApproval": true,
			"readOnlyEvents": true,
			"failModeOnTimeout": "fail_open"
		},
		"defaultRiskRules": [
			{
				"ruleId": "gemini.read",
				"toolPattern": "read_file",
				"actionKind": "read",
				"riskLevel": "low",
				"policyTier": "tier_a_auto"
			}
		]
	}`
	m, err := ParseManifestJSON([]byte(raw))
	if err != nil {
		t.Fatalf("ParseManifestJSON failed: %v", err)
	}
	if m.CanonicalAgentKind() != proto.AgentKindGemini {
		t.Fatalf("got kind %q, want gemini", m.CanonicalAgentKind())
	}
	if got := m.FormatTimeout(0); got != 300000 {
		t.Fatalf("default timeout ms = %d, want 300000", got)
	}
	if got := m.FormatTimeout(900); got != 600000 {
		t.Fatalf("clamped ceiling ms = %d, want 600000", got)
	}
	if got := m.FormatTimeout(45); got != 45000 {
		t.Fatalf("explicit timeout ms = %d, want 45000", got)
	}
	ver, err := m.ExtractVersion("gemini v0.12.3 (stable)")
	if err != nil || ver != "0.12.3" {
		t.Fatalf("ExtractVersion = (%q, %v), want (0.12.3, nil)", ver, err)
	}

	// Unknown field rejected strictly.
	if _, err := ParseManifestJSON([]byte(`{"id":"x","unknown":1}`)); err == nil {
		t.Fatal("expected error for unknown JSON field")
	}

	// Seconds unit stays in seconds.
	m.TimeoutUnit = TimeoutUnitSeconds
	if got := m.FormatTimeout(120); got != 120 {
		t.Fatalf("seconds timeout = %d, want 120", got)
	}
}

func TestManifestValidationErrors(t *testing.T) {
	base := AdapterManifest{
		ID:                "claude",
		DisplayName:       "Claude Code",
		BinaryName:        "claude",
		MinVersion:        "2.0.0",
		TransportMode:     TransportHTTPHook,
		TimeoutUnit:       TimeoutUnitSeconds,
		DefaultTimeoutSec: 300,
		TimeoutCeilingSec: 600,
		IsolationMethod:   "cli_flag_temp_file",
	}
	if err := base.Validate(); err != nil {
		t.Fatalf("base manifest should validate: %v", err)
	}

	bad := base
	bad.ID = "Bad ID!"
	if err := bad.Validate(); err == nil {
		t.Error("expected invalid ID error")
	}

	bad = base
	bad.BinaryName = "/usr/local/bin/claude"
	if err := bad.Validate(); err == nil {
		t.Error("expected bare binaryName error")
	}

	bad = base
	bad.TimeoutCeilingSec = 100
	if err := bad.Validate(); err == nil {
		t.Error("expected timeout ceiling < default error")
	}

	bad = base
	bad.VersionRegex = "[unclosed"
	if err := bad.Validate(); err == nil {
		t.Error("expected invalid versionRegex error")
	}

	bad = base
	bad.TransportMode = "unknown"
	if err := bad.Validate(); err == nil {
		t.Error("expected invalid transportMode error")
	}
}

func TestSemverComparison(t *testing.T) {
	cases := []struct {
		actual string
		min    string
		want   bool
	}{
		{"2.1.337", "2.1.0", true},
		{"v2.1.0", "2.1.0", true},
		{"2.1", "2.1.0", true},
		{"2.0.99", "2.1.0", false},
		{"1.0.0", "1.0.0-rc.1", true},
		{"1.0.0-alpha.2", "1.0.0-alpha.10", false},
		{"1.0.0-beta", "1.0.0-alpha.9", true},
		{"1.0.0+build.123", "1.0.0", true},
		{"0.1.0", "", true},
	}
	for _, tc := range cases {
		got, err := VersionAtLeast(tc.actual, tc.min)
		if err != nil {
			t.Fatalf("VersionAtLeast(%q, %q) unexpected err: %v", tc.actual, tc.min, err)
		}
		if got != tc.want {
			t.Errorf("VersionAtLeast(%q, %q) = %v, want %v", tc.actual, tc.min, got, tc.want)
		}
	}
	if _, err := ParseSemver("not-a-version"); err == nil {
		t.Error("expected ParseSemver error")
	}
}

func TestRegistryAndThreeTierFallback(t *testing.T) {
	reg := NewRegistry()
	reg.SetL1FailureThreshold(2)

	claudeM := AdapterManifest{
		ID:                "claude",
		DisplayName:       "Claude Code",
		BinaryName:        "claude",
		MinVersion:        "2.1.0",
		TransportMode:     TransportHTTPHook,
		TimeoutUnit:       TimeoutUnitSeconds,
		DefaultTimeoutSec: 300,
		TimeoutCeilingSec: 600,
		IsolationMethod:   "cli_flag_temp_file",
		Capabilities: AdapterCapabilities{
			BlockingApproval: true,
			ReadOnlyEvents:   true,
		},
	}
	agyM := AdapterManifest{
		ID:                "agy",
		DisplayName:       "Antigravity CLI",
		BinaryName:        "agy",
		MinVersion:        "1.5.0",
		TransportMode:     TransportCommandShim,
		TimeoutUnit:       TimeoutUnitSeconds,
		DefaultTimeoutSec: 300,
		TimeoutCeilingSec: 600,
		IsolationMethod:   "isolated_plugin_dir",
		Capabilities: AdapterCapabilities{
			BlockingApproval: true,
			ReadOnlyEvents:   false,
		},
	}

	if err := reg.Register(stubAdapter{manifest: claudeM}); err != nil {
		t.Fatalf("register claude: %v", err)
	}
	if err := reg.Register(stubAdapter{manifest: agyM}); err != nil {
		t.Fatalf("register agy: %v", err)
	}
	if err := reg.Register(stubAdapter{manifest: claudeM}); err == nil {
		t.Fatal("expected duplicate registration error")
	}

	ids := reg.IDs()
	if len(ids) != 2 || ids[0] != "agy" || ids[1] != "claude" {
		t.Fatalf("IDs not deterministic/sorted: %v", ids)
	}
	if a, ok := reg.Get("CLAUDE"); !ok || a.Manifest().ID != "claude" {
		t.Fatal("case-insensitive Get failed")
	}
	if a, ok := reg.FindByBinary("agy"); !ok || a.Manifest().ID != "agy" {
		t.Fatal("FindByBinary failed")
	}
	if list := reg.FindByAgentKind(proto.AgentKindClaude); len(list) != 1 {
		t.Fatalf("FindByAgentKind len = %d, want 1", len(list))
	}

	ctx := context.Background()
	runnerOK := stubRunner{
		paths:  map[string]string{"claude": "/usr/local/bin/claude", "agy": "/usr/local/bin/agy"},
		stdout: map[string]string{"/usr/local/bin/claude": "2.1.337 (Claude Code)", "/usr/local/bin/agy": "agy 1.4.0"},
	}

	// L1 selected when version >= minVersion and healthy.
	sel := reg.SelectTier(ctx, "claude", runnerOK, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("claude tier = %q (%s), want adapter_l1", sel.Tier, sel.Reason)
	}

	// Consecutive L1 failures trip circuit breaker -> L2 readonly.
	if degraded := reg.RecordL1Failure("claude", "schema mismatch"); degraded {
		t.Fatal("should not degrade after 1 failure when threshold is 2")
	}
	if degraded := reg.RecordL1Failure("claude", "schema mismatch"); !degraded {
		t.Fatal("should degrade after 2 failures")
	}
	sel = reg.SelectTier(ctx, "claude", runnerOK, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL2 {
		t.Fatalf("degraded claude tier = %q (%s), want adapter_l2", sel.Tier, sel.Reason)
	}

	// Disabling L2 drops to L3 screen probe.
	optsNoL2 := DefaultFallbackOptions()
	optsNoL2.AllowReadOnlyL2 = false
	sel = reg.SelectTier(ctx, "claude", runnerOK, optsNoL2)
	if sel.Tier != proto.IntegrationProbeL3 {
		t.Fatalf("claude without L2 tier = %q, want probe_l3", sel.Tier)
	}

	// Resetting health restores L1.
	reg.RecordL1Success("claude")
	sel = reg.SelectTier(ctx, "claude", runnerOK, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("recovered claude tier = %q, want adapter_l1", sel.Tier)
	}

	// Missing reverse tunnel drops directly to L3.
	optsNoTunnel := DefaultFallbackOptions()
	optsNoTunnel.ReverseTunnelAvailable = false
	sel = reg.SelectTier(ctx, "claude", runnerOK, optsNoTunnel)
	if sel.Tier != proto.IntegrationProbeL3 {
		t.Fatalf("no-tunnel tier = %q, want probe_l3", sel.Tier)
	}

	// Below minVersion without L2 drops to L3.
	sel = reg.SelectTier(ctx, "agy", runnerOK, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationProbeL3 {
		t.Fatalf("old agy tier = %q (%s), want probe_l3", sel.Tier, sel.Reason)
	}

	// Missing binary drops to L3.
	sel = reg.SelectTier(ctx, "claude", stubRunner{}, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationProbeL3 {
		t.Fatalf("missing binary tier = %q, want probe_l3", sel.Tier)
	}

	// Unknown adapter drops to L3 cleanly.
	sel = reg.SelectTier(ctx, "custom-agent", runnerOK, DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationProbeL3 || !strings.Contains(sel.Reason, "no adapter registered") {
		t.Fatalf("unknown adapter sel = %+v", sel)
	}
}

func TestSessionLaunchPatchCleanupAndProxyGuard(t *testing.T) {
	var order []string
	cleanup := ComposeCleanup(
		func() error { order = append(order, "first"); return nil },
		nil,
		func() error { order = append(order, "second"); return nil },
	)
	patch := SessionLaunchPatch{
		Env:     map[string]string{"AIRTTY_SESSION_ID": "sess-1"},
		Cleanup: cleanup,
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("unexpected proxy guard error: %v", err)
	}
	// Idempotent LIFO cleanup.
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("cleanup failed: %v", err)
	}
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("second cleanup failed: %v", err)
	}
	if len(order) != 2 || order[0] != "second" || order[1] != "first" {
		t.Fatalf("cleanup order = %v, want [second first]", order)
	}

	for _, key := range []string{"HTTP_PROXY", "https_proxy", "ALL_PROXY", "NO_PROXY"} {
		bad := SessionLaunchPatch{Env: map[string]string{key: ""}}
		if err := bad.ValidateNoProxyMutation(); err == nil {
			t.Errorf("expected proxy guard to reject %q", key)
		}
	}
}
