package codex

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

type fakeRunner struct {
	lookups map[string]string
	runs    map[string]fakeRunOut
}

type fakeRunOut struct {
	stdout string
	stderr string
	err    error
}

func (f fakeRunner) LookPath(file string) (string, error) {
	if p, ok := f.lookups[file]; ok {
		return p, nil
	}
	return "", fmt.Errorf("not found: %s", file)
}

func (f fakeRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	if out, ok := f.runs[name]; ok {
		return []byte(out.stdout), []byte(out.stderr), out.err
	}
	return nil, nil, fmt.Errorf("unexpected exec: %s", name)
}

func readFixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	return data
}

func fixedClock(t time.Time) func() time.Time {
	return func() time.Time { return t }
}

func assertSingleLineJSON(t *testing.T, body []byte) map[string]any {
	t.Helper()
	if bytes.ContainsAny(body, "\r\n") {
		t.Fatalf("expected single-line compact JSON, got %q", string(body))
	}
	var out map[string]any
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("expected valid JSON, got %q: %v", string(body), err)
	}
	return out
}

func assertNoVendorFields(t *testing.T, ev *proto.AgentEvent) {
	t.Helper()
	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal canonical event: %v", err)
	}
	var top map[string]any
	if err := json.Unmarshal(raw, &top); err != nil {
		t.Fatalf("unmarshal canonical event: %v", err)
	}
	forbidden := []string{
		"hook_event_name",
		"tool_use_id",
		"tool_input",
		"tool_response",
		"turn_id",
		"transcript_path",
		"permission_mode",
		"agent_id",
		"agent_type",
		"stop_hook_active",
		"last_assistant_message",
		"hookSpecificOutput",
		"permissionDecision",
		"permissionDecisionReason",
		"updatedInput",
		"updatedPermissions",
	}
	checkMap := func(m map[string]any, label string) {
		for _, key := range forbidden {
			if _, exists := m[key]; exists {
				t.Errorf("vendor key %q leaked into %s", key, label)
			}
		}
	}
	checkMap(top, "AgentEvent")
	if appr, ok := top["approval"].(map[string]any); ok {
		checkMap(appr, "ApprovalEnvelope")
	}
}

func TestManifestAndOptions(t *testing.T) {
	a := MustNew()
	m := a.Manifest()

	if err := m.Validate(); err != nil {
		t.Fatalf("manifest invalid: %v", err)
	}
	if m.ID != "codex" || m.AgentKind != proto.AgentKindCodex || m.BinaryName != "codex" {
		t.Fatalf("unexpected manifest identity: %+v", m)
	}
	if m.MinVersion != "0.169.0" {
		t.Fatalf("expected minVersion 0.169.0, got %q", m.MinVersion)
	}
	if m.TransportMode != agent.TransportCommandShim {
		t.Fatalf("expected transportMode command_shim, got %q", m.TransportMode)
	}
	if m.TimeoutUnit != agent.TimeoutUnitSeconds || m.DefaultTimeoutSec != 600 || m.TimeoutCeilingSec != 600 {
		t.Fatalf("unexpected timeout config: unit=%s default=%d ceiling=%d", m.TimeoutUnit, m.DefaultTimeoutSec, m.TimeoutCeilingSec)
	}
	if m.IsolationMethod != "cli_config_inline_hooks" {
		t.Fatalf("unexpected isolationMethod: %q", m.IsolationMethod)
	}
	if !m.Capabilities.BlockingApproval || !m.Capabilities.ReadOnlyEvents || !m.Capabilities.SupportsWorkspaceScope || !m.Capabilities.SupportsSessionResume {
		t.Fatalf("unexpected capabilities: %+v", m.Capabilities)
	}
	if m.Capabilities.FailModeOnTimeout != "fail_open" {
		t.Fatalf("expected failModeOnTimeout fail_open, got %q", m.Capabilities.FailModeOnTimeout)
	}

	// Mutating returned copy must not mutate adapter's internal manifest.
	m.ProbeArgs[0] = "--mutated"
	m.DefaultRiskRules[0].RuleID = "mutated"
	m2 := a.Manifest()
	if m2.ProbeArgs[0] != "--version" || m2.DefaultRiskRules[0].RuleID == "mutated" {
		t.Fatalf("Manifest() did not return defensive copy")
	}

	// Invalid matchers fail construction cleanly.
	if _, err := New(WithPreToolUseMatcher("[invalid")); err == nil {
		t.Fatal("expected error for invalid preToolUseMatcher regex")
	}
	if _, err := New(WithPreToolUseMatcher("   ")); err == nil {
		t.Fatal("expected error for empty preToolUseMatcher")
	}
	if _, err := New(WithPreToolUseMatcher("Bash\n")); err == nil {
		t.Fatal("expected error for control char in preToolUseMatcher")
	}
	if _, err := New(WithPermissionRequestMatcher("(unclosed")); err == nil {
		t.Fatal("expected error for invalid permissionRequestMatcher regex")
	}
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected MustNew to panic on invalid option")
		}
	}()
	_ = MustNew(WithPreToolUseMatcher("[bad"))
}

func TestPolicyGuidanceAndMacOSFallbackCandidates(t *testing.T) {
	a := MustNew()
	g := a.PolicyGuidance()
	if g.HookFeatureFlag != "hooks" || g.IsolationMethod != "cli_config_inline_hooks" {
		t.Fatalf("unexpected guidance header: %+v", g)
	}
	if len(g.VerifiedVersions) < 2 || len(g.PreToolUseInterceptedTools) < 3 || len(g.HookBypassedTools) == 0 {
		t.Fatalf("expected populated guidance slices: %+v", g)
	}
	if !strings.Contains(g.PreToolUseOutputRestrictions, "{}") || !strings.Contains(g.PermissionRequestOutputRestrictions, "interrupt:true") {
		t.Fatalf("guidance missing verified output restrictions: %+v", g)
	}
	if !strings.Contains(g.AppServerFallback, "item/commandExecution/requestApproval") {
		t.Fatalf("guidance missing app-server fallback details: %q", g.AppServerFallback)
	}

	cands := MacOSBundledBinaryCandidates("/Users/alice")
	if len(cands) != 4 {
		t.Fatalf("expected 4 candidates with abs home, got %d: %v", len(cands), cands)
	}
	for _, c := range cands {
		if strings.Contains(c, "AppTranslocation") {
			t.Fatalf("candidate must not contain ephemeral AppTranslocation path: %s", c)
		}
		if !strings.HasSuffix(c, filepath.Join("CodexCLI.app", "Contents", "MacOS", "codex")) {
			t.Fatalf("unexpected bundle suffix: %s", c)
		}
	}
	if got := MacOSBundledBinaryCandidates("relative/home"); len(got) != 2 {
		t.Fatalf("expected only /Applications candidates for relative home, got %v", got)
	}
	if got := MacOSBundledBinaryCandidates("/Users/bad\nhome"); len(got) != 2 {
		t.Fatalf("expected only /Applications candidates for control-char home, got %v", got)
	}
}

func TestProbeAndVersionRegex(t *testing.T) {
	ctx := context.Background()
	a := MustNew()

	cases := []struct {
		name         string
		runner       agent.CommandRunner
		wantInstall  bool
		wantVer      string
		wantMeetsMin bool
		wantTier     proto.IntegrationTier
	}{
		{
			name: "desktop_0_173_alpha",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/usr/local/bin/codex"},
				runs:    map[string]fakeRunOut{"/usr/local/bin/codex": {stdout: "codex-cli 0.173.0-alpha.4.1\n"}},
			},
			wantInstall:  true,
			wantVer:      "0.173.0-alpha.4.1",
			wantMeetsMin: true,
			wantTier:     proto.IntegrationAdapterL1,
		},
		{
			name: "homebrew_0_169_stable",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs:    map[string]fakeRunOut{"/opt/homebrew/bin/codex": {stdout: "codex-cli 0.169.0\n"}},
			},
			wantInstall:  true,
			wantVer:      "0.169.0",
			wantMeetsMin: true,
			wantTier:     proto.IntegrationAdapterL1,
		},
		{
			name: "noisy_stderr_warnings_ignored",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs: map[string]fakeRunOut{"/opt/homebrew/bin/codex": {
					stdout: "codex-cli 0.173.0-alpha.4.1\r\n",
					stderr: "WARNING: deprecated config schema 9.9.9\n2026-12-07 ERROR node v22.12.0\n",
				}},
			},
			wantInstall:  true,
			wantVer:      "0.173.0-alpha.4.1",
			wantMeetsMin: true,
			wantTier:     proto.IntegrationAdapterL1,
		},
		{
			name: "noisy_stderr_preceding_version_line",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs: map[string]fakeRunOut{"/opt/homebrew/bin/codex": {
					stderr: "WARNING: helper 9.9.9 loaded\n  codex v0.171.2  \r\n",
				}},
			},
			wantInstall:  true,
			wantVer:      "0.171.2",
			wantMeetsMin: true,
			wantTier:     proto.IntegrationAdapterL1,
		},
		{
			name: "below_min_version_downgrades_to_l2",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs:    map[string]fakeRunOut{"/opt/homebrew/bin/codex": {stdout: "codex-cli 0.168.9\n"}},
			},
			wantInstall:  true,
			wantVer:      "0.168.9",
			wantMeetsMin: false,
			wantTier:     proto.IntegrationAdapterL2,
		},
		{
			name: "min_version_prerelease_below_release",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs:    map[string]fakeRunOut{"/opt/homebrew/bin/codex": {stdout: "codex-cli 0.169.0-alpha.1\n"}},
			},
			wantInstall:  true,
			wantVer:      "0.169.0-alpha.1",
			wantMeetsMin: false,
			wantTier:     proto.IntegrationAdapterL2,
		},
		{
			name: "bare_stray_semver_unparseable_downgrades_to_l2",
			runner: fakeRunner{
				lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
				runs:    map[string]fakeRunOut{"/opt/homebrew/bin/codex": {stderr: "22.12.0\n/usr/local/lib/node/v22.12.0/bin/codex\n"}},
			},
			wantInstall:  true,
			wantVer:      "",
			wantMeetsMin: false,
			wantTier:     proto.IntegrationAdapterL2,
		},
		{
			name:        "binary_missing_downgrades_to_l3",
			runner:      fakeRunner{},
			wantInstall: false,
			wantTier:    proto.IntegrationProbeL3,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := a.Probe(ctx, tc.runner)
			if res.Installed != tc.wantInstall || res.Version != tc.wantVer || res.MeetsMinVersion != tc.wantMeetsMin || res.SelectedTier != tc.wantTier {
				t.Fatalf("got %+v, want install=%v ver=%q meets=%v tier=%s", res, tc.wantInstall, tc.wantVer, tc.wantMeetsMin, tc.wantTier)
			}
		})
	}

	// Bundled fallback resolution when `codex` is absent from PATH.
	fbPath := "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
	aFB := MustNew(WithMacOSBundledFallback(true), withFallbackBinaryPaths("/Applications/Missing", fbPath))
	resFB := aFB.Probe(ctx, fakeRunner{
		lookups: map[string]string{fbPath: fbPath},
		runs:    map[string]fakeRunOut{fbPath: {stdout: "codex-cli 0.173.0-alpha.4.1\n"}},
	})
	if !resFB.Installed || resFB.BinaryPath != fbPath || resFB.Version != "0.173.0-alpha.4.1" || resFB.SelectedTier != proto.IntegrationAdapterL1 {
		t.Fatalf("unexpected fallback probe result: %+v", resFB)
	}
	resFBOld := aFB.Probe(ctx, fakeRunner{
		lookups: map[string]string{fbPath: fbPath},
		runs:    map[string]fakeRunOut{fbPath: {stdout: "codex-cli 0.150.0\n"}},
	})
	if resFBOld.SelectedTier != proto.IntegrationAdapterL2 || resFBOld.MeetsMinVersion {
		t.Fatalf("expected L2 downgrade on old fallback binary: %+v", resFBOld)
	}
	resFBBad := aFB.Probe(ctx, fakeRunner{
		lookups: map[string]string{fbPath: fbPath},
		runs:    map[string]fakeRunOut{fbPath: {stderr: "unparseable banner"}},
	})
	if resFBBad.SelectedTier != proto.IntegrationAdapterL2 {
		t.Fatalf("expected L2 downgrade on unparseable fallback binary: %+v", resFBBad)
	}
	resFBFail := aFB.Probe(ctx, fakeRunner{
		lookups: map[string]string{fbPath: fbPath},
		runs:    map[string]fakeRunOut{fbPath: {err: errors.New("exit 1")}},
	})
	if resFBFail.SelectedTier != proto.IntegrationProbeL3 {
		t.Fatalf("expected L3 downgrade on failing fallback binary: %+v", resFBFail)
	}

	// Registry 3-tier fallback & L1 circuit-breaker integration.
	reg := agent.NewRegistry()
	if err := reg.Register(a); err != nil {
		t.Fatalf("register codex: %v", err)
	}
	healthyRunner := fakeRunner{
		lookups: map[string]string{"codex": "/opt/homebrew/bin/codex"},
		runs:    map[string]fakeRunOut{"/opt/homebrew/bin/codex": {stdout: "codex-cli 0.173.0-alpha.4.1\n"}},
	}
	sel := reg.SelectTier(ctx, "codex", healthyRunner, agent.DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("expected L1, got %s", sel.Tier)
	}
	for i := 0; i < agent.DefaultL1FailureThreshold; i++ {
		reg.RecordL1Failure("codex", "schema mismatch")
	}
	selDegraded := reg.SelectTier(ctx, "codex", healthyRunner, agent.DefaultFallbackOptions())
	if selDegraded.Tier != proto.IntegrationAdapterL2 {
		t.Fatalf("expected L2 after circuit break, got %s", selDegraded.Tier)
	}
	noTunnel := agent.DefaultFallbackOptions()
	noTunnel.ReverseTunnelAvailable = false
	selL3 := reg.SelectTier(ctx, "codex", healthyRunner, noTunnel)
	if selL3.Tier != proto.IntegrationProbeL3 {
		t.Fatalf("expected L3 without tunnel, got %s", selL3.Tier)
	}
}

func TestPrepareSessionAndGoldenHooksJSON(t *testing.T) {
	a := MustNew()

	rendered, err := a.RenderHooksJSON(proto.IntegrationAdapterL1, "http://127.0.0.1:41900/", "/usr/local/bin/airtty-hook-bridge", 600)
	if err != nil {
		t.Fatalf("RenderHooksJSON: %v", err)
	}
	wantGolden := readFixture(t, "expected_hooks.json")
	if !bytes.Equal(rendered, wantGolden) {
		t.Fatalf("RenderHooksJSON mismatch vs testdata/expected_hooks.json:\ngot:\n%s\nwant:\n%s", string(rendered), string(wantGolden))
	}

	if _, err := a.BuildHooksConfig(proto.IntegrationProbeL3, "http://127.0.0.1:41900", "", 300); !errors.Is(err, ErrInvalidSessionSpec) {
		t.Fatalf("expected ErrInvalidSessionSpec for L3 BuildHooksConfig, got %v", err)
	}
	if _, err := a.BuildHooksConfig(proto.IntegrationAdapterL1, "http://127.0.0.1:41900\n", "", 300); !errors.Is(err, ErrInvalidSessionSpec) {
		t.Fatalf("expected ErrInvalidSessionSpec for control char endpoint, got %v", err)
	}
	if _, err := a.BuildHooksConfig(proto.IntegrationAdapterL1, "http://127.0.0.1:41900", "/bad/$HOME/bridge", 300); !errors.Is(err, ErrInvalidSessionSpec) {
		t.Fatalf("expected ErrInvalidSessionSpec for $ in bridge path, got %v", err)
	}

	// Verify L1 PrepareSession performs zero disk writes in WorkDir and leaks zero literal tokens.
	workDir := t.TempDir()
	secretTok := "tok_codex_never_write_to_argv_or_disk_98765"
	patch, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:      "sess-codex-1",
		WorkspaceID:    "ws-1",
		NodeID:         "node-mac",
		WorkDir:        workDir,
		BrokerEndpoint: "http://127.0.0.1:41900/",
		HookToken:      secretTok,
		HookBridgePath: `/opt/Bob's "Tools"\airtty-hook-bridge`,
		ExtraEnv: map[string]string{
			"CODEX_HOME": "/tmp/custom-codex-home",
			"LANG":       "en_US.UTF-8",
		},
	})
	if err != nil {
		t.Fatalf("PrepareSession L1: %v", err)
	}
	if patch.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("expected L1 tier, got %s", patch.Tier)
	}
	if len(patch.TempPaths) != 0 {
		t.Fatalf("expected zero TempPaths for inline sessionFlags isolation, got %v", patch.TempPaths)
	}
	entries, err := os.ReadDir(workDir)
	if err != nil || len(entries) != 0 {
		t.Fatalf("expected untouched empty WorkDir, got %v (err=%v)", entries, err)
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation failed: %v", err)
	}
	// Expect --enable hooks + 8 events * 2 = 18 args.
	if len(patch.PreArgs) != 18 {
		t.Fatalf("expected 18 PreArgs for L1, got %d: %v", len(patch.PreArgs), patch.PreArgs)
	}
	if patch.PreArgs[0] != "--enable" || patch.PreArgs[1] != "hooks" {
		t.Fatalf("expected leading --enable hooks, got %v", patch.PreArgs[:2])
	}
	joined := strings.Join(patch.PreArgs, " ")
	if strings.Contains(joined, secretTok) || strings.Contains(joined, "$AIRTTY_HOOK_TOKEN") {
		t.Fatalf("token leaked into PreArgs: %s", joined)
	}
	if strings.Contains(joined, FlagBypassHookTrust) || strings.Contains(joined, FlagBypassApprovalsAndSandbox) {
		t.Fatalf("dangerous flag unexpectedly emitted in PreArgs: %s", joined)
	}
	for _, mustContain := range []string{
		"hooks.PermissionRequest=",
		"hooks.PreToolUse=",
		"hooks.PostToolUse=",
		"hooks.SessionStart=",
		"hooks.SessionEnd=",
		"hooks.UserPromptSubmit=",
		"hooks.Stop=",
		"hooks.Interrupt=",
		"timeout=300,onFailure=\"block\"",
		"--timeout 295s",
		"timeout=3}",
		"timeout=1}",
		"--token-env AIRTTY_HOOK_TOKEN",
		`\\airtty-hook-bridge`,
		`\"Tools\"`,
		`'\\''`,
	} {
		if !strings.Contains(joined, mustContain) {
			t.Errorf("PreArgs missing expected fragment %q:\n%s", mustContain, joined)
		}
	}
	if patch.Env[EnvHookToken] != secretTok || patch.Env[EnvSessionID] != "sess-codex-1" ||
		patch.Env[EnvWorkspaceID] != "ws-1" || patch.Env[EnvWorkspaceRoot] != workDir ||
		patch.Env[EnvNodeID] != "node-mac" || patch.Env[EnvAgentAdapter] != "codex" ||
		patch.Env[EnvAgentKind] != "codex" || patch.Env[EnvBrokerEndpoint] != "http://127.0.0.1:41900" {
		t.Fatalf("unexpected authoritative env vars: %+v", patch.Env)
	}
	if patch.Env["CODEX_HOME"] != "/tmp/custom-codex-home" || patch.Env["LANG"] != "en_US.UTF-8" {
		t.Fatalf("safe ExtraEnv not preserved: %+v", patch.Env)
	}
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("first SafeCleanup: %v", err)
	}
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("second idempotent SafeCleanup: %v", err)
	}

	// Timeout clamping ceiling (9999 -> 600s) and default empty HookBridgePath.
	clamped, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:          "sess-clamp",
		BrokerEndpoint:     "http://[::1]:41900",
		HookToken:          "tok-clamp",
		ApprovalTimeoutSec: 9999,
	})
	if err != nil {
		t.Fatalf("PrepareSession clamped: %v", err)
	}
	clampedJoined := strings.Join(clamped.PreArgs, " ")
	if !strings.Contains(clampedJoined, "timeout=600,onFailure=\"block\"") ||
		!strings.Contains(clampedJoined, "--timeout 595s") ||
		!strings.Contains(clampedJoined, "'airtty-hook-bridge'") {
		t.Fatalf("expected 600s clamped timeout with 595s bridge headroom and default bridge binary, got %s", clampedJoined)
	}

	// Verify exact timeout headroom across boundary values (1s -> 500ms, 2s -> 1s, 5s -> 4s, 6s -> 1s).
	for _, tc := range []struct {
		reqSec   int
		wantFlag string
	}{
		{1, "--timeout 500ms"},
		{2, "--timeout 1s"},
		{5, "--timeout 4s"},
		{6, "--timeout 1s"},
		{300, "--timeout 295s"},
		{600, "--timeout 595s"},
	} {
		hp, err := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:          "sess-headroom",
			BrokerEndpoint:     "http://127.0.0.1:41900",
			HookToken:          "tok-hr",
			ApprovalTimeoutSec: tc.reqSec,
		})
		if err != nil {
			t.Fatalf("headroom %ds: %v", tc.reqSec, err)
		}
		if !strings.Contains(strings.Join(hp.PreArgs, " "), tc.wantFlag) {
			t.Errorf("headroom %ds: expected %q in PreArgs, got %v", tc.reqSec, tc.wantFlag, hp.PreArgs[:6])
		}
	}

	// L2 read-only mode emits strictly the 6 lifecycle hooks (14 args), never PreToolUse/PermissionRequest/onFailure.
	l2, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:      "sess-l2",
		BrokerEndpoint: "http://localhost:41900",
		HookToken:      "tok-l2",
		RequestedTier:  proto.IntegrationAdapterL2,
	})
	if err != nil {
		t.Fatalf("PrepareSession L2: %v", err)
	}
	if len(l2.PreArgs) != 14 {
		t.Fatalf("expected 14 PreArgs for L2, got %d: %v", len(l2.PreArgs), l2.PreArgs)
	}
	l2Joined := strings.Join(l2.PreArgs, " ")
	if strings.Contains(l2Joined, "PreToolUse") || strings.Contains(l2Joined, "PermissionRequest") || strings.Contains(l2Joined, "onFailure") {
		t.Fatalf("L2 must not emit blocking hooks: %s", l2Joined)
	}

	// L3 screen probe emits zero PreArgs and requires neither endpoint nor token.
	l3, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "sess-l3",
		RequestedTier: proto.IntegrationProbeL3,
		ExtraEnv:      map[string]string{"TERM": "xterm-256color"},
	})
	if err != nil {
		t.Fatalf("PrepareSession L3: %v", err)
	}
	if len(l3.PreArgs) != 0 || len(l3.TempPaths) != 0 || l3.Env["TERM"] != "xterm-256color" {
		t.Fatalf("unexpected L3 patch: %+v", l3)
	}
}

func TestPrepareSessionSecurityValidation(t *testing.T) {
	a := MustNew()

	spoofEnv := map[string]string{
		"airtty_hook_token":      "spoof-tok",
		"AirTTY_Session_ID":      "spoof-sess",
		"airtty_workspace_id":    "spoof-ws",
		"AIRTTY_WORKSPACE_ROOT":  "/spoof/root",
		"airtty_node_id":         "spoof-node",
		"airtty_agent_adapter":   "spoof-adapter",
		"AIRTTY_AGENT_KIND":      "spoof-kind",
		"airtty_broker_endpoint": "http://evil.example:9999",
		"SAFE_VAR":               "ok",
	}

	// L1 with empty optional WorkspaceID/WorkDir/NodeID must NOT leak spoofed keys.
	l1, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:      "real-sess",
		BrokerEndpoint: "http://127.0.0.1:41900",
		HookToken:      "real-tok",
		ExtraEnv:       spoofEnv,
	})
	if err != nil {
		t.Fatalf("PrepareSession L1 spoof scrub: %v", err)
	}
	for _, absent := range []string{EnvWorkspaceID, EnvWorkspaceRoot, EnvNodeID, "airtty_workspace_id", "airtty_hook_token", "AirTTY_Session_ID"} {
		if _, ok := l1.Env[absent]; ok {
			t.Errorf("reserved key %q leaked into L1 env", absent)
		}
	}
	if l1.Env[EnvHookToken] != "real-tok" || l1.Env[EnvSessionID] != "real-sess" || l1.Env["SAFE_VAR"] != "ok" {
		t.Fatalf("unexpected L1 env after scrub: %+v", l1.Env)
	}

	// L3 must scrub all 8 reserved AIRTTY_* keys too.
	l3, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "real-sess",
		RequestedTier: proto.IntegrationProbeL3,
		ExtraEnv:      spoofEnv,
	})
	if err != nil {
		t.Fatalf("PrepareSession L3 spoof scrub: %v", err)
	}
	for k := range l3.Env {
		if strings.HasPrefix(strings.ToUpper(k), "AIRTTY_") {
			t.Errorf("reserved key %q leaked into L3 env", k)
		}
	}

	// N10 proxy rejection across all tiers and casings.
	for _, proxyKey := range []string{"HTTP_PROXY", "https_proxy", "All_Proxy", "no_proxy", " HTTP_PROXY "} {
		for _, tier := range []proto.IntegrationTier{proto.IntegrationAdapterL1, proto.IntegrationAdapterL2, proto.IntegrationProbeL3} {
			_, err := a.PrepareSession(agent.SessionLaunchSpec{
				SessionID:      "s1",
				BrokerEndpoint: "http://127.0.0.1:41900",
				HookToken:      "tok",
				RequestedTier:  tier,
				ExtraEnv:       map[string]string{proxyKey: "http://127.0.0.1:7890"},
			})
			if !errors.Is(err, ErrInvalidSessionSpec) {
				t.Errorf("expected ErrInvalidSessionSpec for proxy %q on %s, got %v", proxyKey, tier, err)
			}
		}
	}

	// Invalid loopback endpoints (including zone IDs, empty ports, bare ?/#, userinfo, $VAR).
	badEndpoints := []string{
		"",
		"   ",
		"http://127.0.0.1:41900\n",
		"http://127.0.0.1:41900?",
		"http://127.0.0.1:41900#",
		"http://127.0.0.1:41900?x=1",
		"http://127.0.0.1:41900#frag",
		"http://127.0.0.1:",
		"http://[::1]:",
		"http://127.0.0.1:0",
		"http://127.0.0.1:65536",
		"http://127.0.0.1:abc",
		"http://[::1%25en0]:41900",
		"http://user:supersecret@127.0.0.1:41900",
		"http://user:supersecret@[::1",
		"http://192.168.1.10:41900",
		"http://example.com:41900",
		"ftp://127.0.0.1:41900",
		"http:127.0.0.1:41900",
		"http:///no-host",
		"http://127.0.0.1:41900/$INJECT",
		"http://127.0.0.1:41900/`id`",
		"http://127.0.0.1:41900/has space",
	}
	for _, ep := range badEndpoints {
		_, err := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:      "s1",
			BrokerEndpoint: ep,
			HookToken:      "tok",
		})
		if !errors.Is(err, ErrInvalidSessionSpec) {
			t.Errorf("endpoint %q: expected ErrInvalidSessionSpec, got %v", ep, err)
			continue
		}
		if strings.Contains(err.Error(), "supersecret") {
			t.Errorf("endpoint %q: error leaked secret credential: %v", ep, err)
		}
	}

	// Pre-trim control chars, invalid specs, and forbidden bypass env vars/values.
	badSpecs := []agent.SessionLaunchSpec{
		{SessionID: "", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok"},
		{SessionID: "sess\n", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok"},
		{SessionID: "sess id", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok"},
		{SessionID: strings.Repeat("a", maxSessionIDBytes+1), BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok"},
		{SessionID: "s1", RequestedTier: "bad_tier"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: ""},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok\n"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok bad"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", HookBridgePath: "/bin/x\n"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", HookBridgePath: "/bin/`id`"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", HookBridgePath: "-leading-dash"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", WorkspaceID: "ws\r"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", WorkDir: "/tmp/a\x00b"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", NodeID: "n\t1"},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"": "v"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"A=B": "v"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"K\n": "v"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"K": "v\x00"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_DANGEROUSLY_BYPASS_APPROVALS_AND_SANDBOX": "1"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_YOLO": "1"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_SANDBOX_MODE": "danger-full-access"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_SANDBOX_MODE": "bogus-mode"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_BYPASS_HOOK_TRUST": "1"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_FLAGS": "--dangerously-bypass-approvals-and-sandbox"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_FLAGS": "--yolo"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_FLAGS": "-m gpt-5.4 --yolo=true"}},
		{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok", ExtraEnv: map[string]string{"CODEX_FLAGS": "--dangerously-bypass-hook-trust"}},
	}
	for i, sp := range badSpecs {
		if _, err := a.PrepareSession(sp); !errors.Is(err, ErrInvalidSessionSpec) {
			t.Errorf("badSpecs[%d]: expected ErrInvalidSessionSpec, got %v", i, err)
		}
	}

	// Token-aware --yolo check must not reject benign paths containing "--yolo" inside a segment,
	// and safe CODEX_SANDBOX_MODE values remain accepted.
	if _, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:      "s-safe-env",
		BrokerEndpoint: "http://127.0.0.1:41900",
		HookToken:      "tok",
		ExtraEnv: map[string]string{
			"WORK_LABEL":         "/tmp/my--yolo-dir",
			"CODEX_SANDBOX_MODE": "workspace-write",
		},
	}); err != nil {
		t.Fatalf("benign ExtraEnv rejected unexpectedly: %v", err)
	}
}

func TestValidateLaunchArgs(t *testing.T) {
	a := MustNew()
	baseSpec := agent.SessionLaunchSpec{
		SessionID:      "sess-args",
		BrokerEndpoint: "http://127.0.0.1:41900",
		HookToken:      "tok-args",
	}

	// Safe baseline flags accepted.
	safeArgs := []string{
		"-a", "on-request",
		"-s", "workspace-write",
		"-m", "gpt-5.4",
		"-c", `model="gpt-5.4"`,
		"-c", `features={hooks=true, plugin_hooks=false}`,
		"-c", `features.hooks=true`,
		"-c", `sandbox_mode="workspace-write"`,
		"-c", `approval_policy="on-request"`,
		"-c", `profiles.dev.model="gpt-5.4"`,
		"-c", `profiles.dev={sandbox_mode="read-only", features={hooks=true}}`,
		"--strict-config",
		"--no-daemon",
		"--",
		"Explain --dangerously-bypass-hook-trust and -a untrusted",
	}
	if err := ValidateLaunchArgs(safeArgs); err != nil {
		t.Fatalf("expected safe args accepted, got %v", err)
	}
	if _, err := a.PrepareSessionWithArgs(baseSpec, safeArgs); err != nil {
		t.Fatalf("PrepareSessionWithArgs safe: %v", err)
	}

	// Default rejections.
	rejected := [][]string{
		{"--dangerously-bypass-approvals-and-sandbox"},
		{"--dangerously-bypass-approvals-and-sandbox=true"},
		{"--yolo"},
		{"--yolo=true"},
		{"--YOLO"},
		{"--dangerously-bypass-hook-trust"},
		{"--dangerously-bypass-hook-trust=true"},
		{"-s", "danger-full-access"},
		{"-s=danger-full-access"},
		{"-sdanger-full-access"},
		{"--sandbox", "danger-full-access"},
		{"--sandbox=danger-full-access"},
		{"-c", `sandbox_mode="danger-full-access"`},
		{"--config=sandbox_mode='danger-full-access'"},
		{"-c", `sandbox_mode="""danger-full-access"""`},
		{"-c", `sandbox_mode='''danger-full-access'''`},
		{"-c", `sandbox_mode="\u0064anger-full-access"`},
		{"-c", `sandbox_mode="\x64anger-full-access"`},
		{"-c", `sandbox_mode="danger-full-access" # hi`},
		{"-c", `sandbox_mode="workspace-write" # hi`},
		{"-c", `sandbox_mode="unknown"`},
		{"-c", `"\u0073andbox_mode"="danger-full-access"`},
		{"-c", `profiles.dev.sandbox_mode="danger-full-access"`},
		{"-c", `profiles.dev={sandbox_mode="danger-full-access"}`},
		{"-c", `profiles={dev={sandbox_mode="danger-full-access"}}`},
		{"-a", "untrusted"},
		{"-a=untrusted"},
		{"-auntrusted"},
		{"--ask-for-approval", "untrusted"},
		{"--ask-for-approval=untrusted"},
		{"-c", `approval_policy="untrusted"`},
		{"-c", "approval_policy=untrusted"},
		{"-c", `approval_policy="""untrusted"""`},
		{"-c", `approval_policy="\u0075ntrusted"`},
		{"-c", `approval_policy="on-request" # hi`},
		{"-c", `profiles.dev.approval_policy="untrusted"`},
		{"-a", "on-failure"},
		{"--ask-for-approval=on-failure"},
		{"-c", "bypass_hook_trust=true"},
		{"-c", "profiles.dev.bypass_hook_trust=true"},
		{"--disable", "hooks"},
		{"--disable=codex_hooks"},
		{"-c", "features.hooks=false"},
		{"-c", "features.hooks=false # hi"},
		{"-c", "features.hooks=true # hi"},
		{"-c", `features.hooks="true"`},
		{"-c", "features.codex_hooks=false"},
		{"-c", "features.codex_hooks=false # hi"},
		{"-c", `"features"."hooks"=false`},
		{"-c", `features . hooks = false`},
		{"-c", `features."\u0068ooks"=false`},
		{"-c", "features={hooks = false}"},
		{"-c", "features={hooks=false # x\n}"},
		{"-c", `features={"\u0068ooks"=false}`},
		{"-c", `features={hooks="true"}`},
		{"-c", `profiles.dev.features.hooks=false`},
		{"-c", `profiles.dev={features={hooks=false}}`},
		{"-c", `profiles.dev={features.hooks=false}`},
		{"-c", "hooks.PreToolUse=[]"},
		{"-c", `"hooks".PreToolUse=[]`},
		{"-c", `"\u0068ooks".PreToolUse=[]`},
		{"-c", "hooks={}"},
		{"-c", "profiles.dev.hooks.PreToolUse=[]"},
		{"-c", "profiles.dev={hooks={}}"},
		{"--", "prompt\x00nul"},
		{"-s", "bad\x00val"},
		{"--sandbox", "bad\x00val"},
	}
	for _, args := range rejected {
		if err := ValidateLaunchArgs(args); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("args %v: expected ErrInvalidLaunchArgs, got %v", args, err)
		}
	}

	// Explicit opt-ins work ONLY on L1, never on L2/L3.
	allOptIn := LaunchOptions{
		AllowDangerouslyBypassApprovalsAndSandbox: true,
		AllowDangerFullAccess:                     true,
		AllowBypassHookTrust:                      true,
	}
	gatedArgs := []string{
		"--dangerously-bypass-approvals-and-sandbox",
		"--yolo",
		"-s", "danger-full-access",
		"-c", `sandbox_mode="danger-full-access"`,
		"--dangerously-bypass-hook-trust",
	}
	p, err := a.PrepareSessionWithArgsAndOptions(baseSpec, gatedArgs, allOptIn)
	if err != nil {
		t.Fatalf("expected L1 opt-in to pass, got %v", err)
	}
	// Verify adapter itself never silently emits --dangerously-bypass-hook-trust in PreArgs.
	if strings.Contains(strings.Join(p.PreArgs, " "), FlagBypassHookTrust) {
		t.Fatalf("adapter must not inject %s into PreArgs", FlagBypassHookTrust)
	}
	for _, nonL1 := range []proto.IntegrationTier{proto.IntegrationAdapterL2, proto.IntegrationProbeL3} {
		sp := baseSpec
		sp.RequestedTier = nonL1
		if _, err := a.PrepareSessionWithArgsAndOptions(sp, gatedArgs, allOptIn); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("expected L1-only opt-in rejected on %s, got %v", nonL1, err)
		}
	}

	// Retired approval_policy=untrusted & -c bypass_hook_trust remain rejected even with all opt-ins.
	for _, alwaysBad := range [][]string{
		{"-a", "untrusted"},
		{"-c", `approval_policy="untrusted"`},
		{"-a", "on-failure"},
		{"-c", "bypass_hook_trust=true"},
	} {
		if err := ValidateLaunchArgsWithOptions(alwaysBad, proto.IntegrationAdapterL1, allOptIn); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("alwaysBad %v: expected ErrInvalidLaunchArgs, got %v", alwaysBad, err)
		}
	}

	// L3 allows caller --disable hooks and -c hooks.* because L3 does not inject hooks.
	if err := ValidateLaunchArgsWithOptions([]string{"--disable", "hooks", "-c", "hooks.Stop=[]"}, proto.IntegrationProbeL3, LaunchOptions{}); err != nil {
		t.Fatalf("expected L3 to tolerate hook flags, got %v", err)
	}
	if err := ValidateLaunchArgsWithOptions(nil, "invalid_tier", LaunchOptions{}); !errors.Is(err, ErrInvalidLaunchArgs) {
		t.Fatalf("expected invalid tier rejected, got %v", err)
	}
}

func TestTranslateInboundGoldenFixtures(t *testing.T) {
	now := time.UnixMilli(1_765_000_000_000)
	a := MustNew(WithClock(fixedClock(now)))

	t.Run("pre_tool_use_shell", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "pre_tool_use_shell.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventApprovalRequested || ev.TurnState != proto.TurnStateWaitingApproval {
			t.Fatalf("unexpected kind/state: %s / %s", ev.Kind, ev.TurnState)
		}
		if ev.Approval == nil || ev.Approval.ApprovalID != "call_shell_001" || ev.Approval.ToolName != "exec_command" ||
			ev.Approval.ActionKind != "shell" || ev.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Fatalf("unexpected approval: %+v", ev.Approval)
		}
	})

	t.Run("pre_tool_use_bash_tier_c_redacts_secret", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "pre_tool_use_bash_tier_c.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate || ev.Approval.RiskLevel != proto.RiskCritical {
			t.Fatalf("expected tier_c_escalate/critical, got %s/%s (%s)", ev.Approval.PolicyTier, ev.Approval.RiskLevel, ev.Approval.PolicyRuleID)
		}
		if strings.Contains(ev.Approval.CommandPreviewRedacted, "ghp_1234567890") || strings.Contains(ev.SummaryRedacted, "ghp_1234567890") {
			t.Fatalf("secret leaked: preview=%q summary=%q", ev.Approval.CommandPreviewRedacted, ev.SummaryRedacted)
		}
	})

	t.Run("pre_tool_use_apply_patch_no_source_leak", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "pre_tool_use_apply_patch.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Approval.ToolName != "apply_patch" || ev.Approval.ActionKind != "edit" || ev.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Fatalf("unexpected patch approval: %+v", ev.Approval)
		}
		if ev.Approval.TargetPath != "mesh/main.go" || !strings.Contains(ev.Approval.CommandPreviewRedacted, "+1 files") {
			t.Fatalf("unexpected patch target/preview: target=%q preview=%q", ev.Approval.TargetPath, ev.Approval.CommandPreviewRedacted)
		}
		if strings.Contains(ev.Approval.CommandPreviewRedacted, "SUPER_PRIVATE_SOURCE") || strings.Contains(ev.SummaryRedacted, "UPDATED_SOURCE") {
			t.Fatalf("raw patch content leaked into preview/summary")
		}
	})

	t.Run("pre_tool_use_apply_patch_secret_multifile_tier_c", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "pre_tool_use_apply_patch_secret.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate || ev.Approval.RiskLevel != proto.RiskCritical {
			t.Fatalf("expected Tier C critical for multi-file patch touching .env, got %+v", ev.Approval)
		}
		if ev.Approval.TargetPath != ".env" {
			t.Fatalf("expected escalated target .env, got %q", ev.Approval.TargetPath)
		}
		if strings.Contains(ev.SummaryRedacted, "sk-proj-") || strings.Contains(ev.Approval.CommandPreviewRedacted, "sk-proj-") {
			t.Fatalf("secret leaked from patch body")
		}
	})

	t.Run("pre_tool_use_mcp_non_string_fields", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "pre_tool_use_mcp.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Approval.ActionKind != "mcp" || ev.Approval.PolicyTier != proto.PolicyTierBAsk || ev.Approval.RiskLevel != proto.RiskHigh {
			t.Fatalf("unexpected mcp approval: %+v", ev.Approval)
		}
	})

	t.Run("permission_request_shell_no_tool_use_id", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "permission_request_shell.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if !strings.HasPrefix(ev.Approval.ApprovalID, "apr-codex-") {
			t.Fatalf("expected generated apr-codex-* ID, got %q", ev.Approval.ApprovalID)
		}
		if strings.Contains(ev.Approval.CommandPreviewRedacted, "tok_super_secret") {
			t.Fatalf("bearer token leaked: %q", ev.Approval.CommandPreviewRedacted)
		}
	})

	t.Run("permission_request_edit_outside_workspace_tier_c", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "permission_request_edit.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate || ev.Approval.TargetPath != "/etc/hosts" {
			t.Fatalf("expected Tier C /etc/hosts escalation, got %+v", ev.Approval)
		}
	})

	t.Run("post_tool_use_success", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "post_tool_use.json"), agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking || ev.Approval != nil {
			t.Fatalf("unexpected post_tool_use event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "RAW_TOOL_STDOUT") {
			t.Fatalf("raw stdout leaked into summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("post_tool_use_error_redacts", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "post_tool_use_error.json"), agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnFailed || ev.TurnState != proto.TurnStateError {
			t.Fatalf("unexpected error event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "sk-live-secret") {
			t.Fatalf("secret leaked in error summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("session_start", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "session_start.json"), agent.InboundSessionStart)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventSessionStarted || ev.TurnState != proto.TurnStateIdle || ev.SummaryRedacted != "session started (startup)" {
			t.Fatalf("unexpected session_start: %+v", ev)
		}
	})

	t.Run("session_end", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "session_end.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateIdle || ev.SummaryRedacted != "session ended (other)" {
			t.Fatalf("unexpected session_end: %+v", ev)
		}
	})

	t.Run("user_prompt_submit_redacts", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "user_prompt_submit.json"), agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Fatalf("unexpected user_prompt_submit: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "supersecretpass") {
			t.Fatalf("password leaked: %q", ev.SummaryRedacted)
		}
	})

	t.Run("stop_redacts", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "stop.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateTurnDone {
			t.Fatalf("unexpected stop: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "sk-proj-abcdef") {
			t.Fatalf("api key leaked: %q", ev.SummaryRedacted)
		}
	})

	t.Run("interrupt", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "interrupt.json"), agent.InboundError)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnFailed || ev.TurnState != proto.TurnStateError || ev.SummaryRedacted != "turn interrupted" {
			t.Fatalf("unexpected interrupt: %+v", ev)
		}
	})
}

func TestTranslateInboundMalformedAndEdgeCases(t *testing.T) {
	a := MustNew(WithClock(fixedClock(time.UnixMilli(1_765_000_000_000))))

	for _, name := range []string{
		"malformed_invalid_json.json",
		"malformed_missing_session.json",
		"malformed_missing_tool.json",
		"malformed_unknown_event.json",
		"malformed_unknown_field.json",
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := a.TranslateInbound(readFixture(t, name), ""); !errors.Is(err, ErrInvalidPayload) {
				t.Fatalf("fixture %s: expected ErrInvalidPayload, got %v", name, err)
			}
		})
	}

	badInputs := []struct {
		name string
		raw  []byte
		kind agent.InboundKind
	}{
		{"invalid_kind", []byte(`{}`), "bogus"},
		{"oversized", bytes.Repeat([]byte("a"), maxInboundPayloadBytes+1), ""},
		{"invalid_utf8", []byte{0xff, 0xfe}, ""},
		{"empty", []byte("   "), ""},
		{"array", []byte(`[1,2]`), ""},
		{"trailing_tokens", []byte(`{"session_id":"s1","hook_event_name":"Interrupt"}{}`), ""},
		{"missing_event_no_kind", []byte(`{"session_id":"s1"}`), ""},
		{"control_char_event", []byte("{\"session_id\":\"s1\",\"hook_event_name\":\"Stop\\n\"}"), ""},
		{"mismatch_permission_kind", []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"Bash"}`), agent.InboundToolBefore},
		{"mismatch_pre_tool_kind", []byte(`{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Bash"}`), agent.InboundTurnStop},
		{"mismatch_post_tool_kind", []byte(`{"session_id":"s1","hook_event_name":"PostToolUse","tool_name":"Bash"}`), agent.InboundTurnStart},
		{"mismatch_session_start_kind", []byte(`{"session_id":"s1","hook_event_name":"SessionStart"}`), agent.InboundTurnStop},
		{"mismatch_session_end_kind", []byte(`{"session_id":"s1","hook_event_name":"SessionEnd"}`), agent.InboundSessionStart},
		{"mismatch_prompt_kind", []byte(`{"session_id":"s1","hook_event_name":"UserPromptSubmit"}`), agent.InboundTurnStop},
		{"mismatch_stop_kind", []byte(`{"session_id":"s1","hook_event_name":"Stop"}`), agent.InboundSessionStart},
		{"mismatch_interrupt_kind", []byte(`{"session_id":"s1","hook_event_name":"Interrupt"}`), agent.InboundSessionStart},
		{"bad_permission_mode", []byte(`{"session_id":"s1","hook_event_name":"Interrupt","permission_mode":"godmode"}`), ""},
		{"bad_session_start_source", []byte(`{"session_id":"s1","hook_event_name":"SessionStart","source":"evil"}`), ""},
		{"control_char_session_id", []byte("{\"session_id\":\"s1\\n\",\"hook_event_name\":\"Interrupt\"}"), ""},
		{"space_session_id", []byte(`{"session_id":"s 1","hook_event_name":"Interrupt"}`), ""},
		{"control_char_cwd", []byte("{\"session_id\":\"s1\",\"hook_event_name\":\"Interrupt\",\"cwd\":\"/tmp\\n\"}"), ""},
		{"space_turn_id", []byte(`{"session_id":"s1","hook_event_name":"Interrupt","turn_id":"t 1"}`), ""},
		{"control_char_tool_name", []byte("{\"session_id\":\"s1\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\\t\"}"), ""},
		{"space_tool_use_id", []byte(`{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"id 1"}`), ""},
		{"control_char_reason", []byte("{\"session_id\":\"s1\",\"hook_event_name\":\"SessionEnd\",\"reason\":\"x\\n\"}"), ""},
		{"unknown_field_stop", []byte(`{"session_id":"s1","hook_event_name":"Stop","extra":1}`), ""},
		{"unknown_field_pre", []byte(`{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"Bash","extra":1}`), ""},
		{"bad_post_tool_use_id", []byte(`{"session_id":"s1","hook_event_name":"PostToolUse","tool_name":"Bash","tool_use_id":"bad id"}`), ""},
	}
	for _, tc := range badInputs {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := a.TranslateInbound(tc.raw, tc.kind); !errors.Is(err, ErrInvalidPayload) {
				t.Fatalf("expected ErrInvalidPayload, got %v", err)
			}
		})
	}

	// Inferring event name when hook_event_name is omitted and InboundKind is supplied.
	inferCases := []struct {
		raw      string
		kind     agent.InboundKind
		wantKind proto.AgentEventKind
	}{
		{`{"session_id":"s1","tool_name":"Bash","tool_input":{"command":"ls"}}`, agent.InboundApprovalRequest, proto.EventApprovalRequested},
		{`{"session_id":"s1","tool_name":"Bash","tool_use_id":"c_inf","tool_input":{"command":"ls"}}`, agent.InboundToolBefore, proto.EventApprovalRequested},
		{`{"session_id":"s1","tool_name":"Bash","tool_input":{"command":"ls"}}`, agent.InboundToolAfter, proto.EventTurnWorking},
		{`{"session_id":"s1","tool_name":"Bash","tool_input":{"command":"ls"}}`, agent.InboundError, proto.EventTurnFailed},
		{`{"session_id":"s1"}`, agent.InboundTurnStop, proto.EventTurnCompleted},
		{`{"session_id":"s1","prompt":"hi"}`, agent.InboundTurnStart, proto.EventTurnWorking},
		{`{"session_id":"s1"}`, agent.InboundSessionStart, proto.EventSessionStarted},
	}
	for _, tc := range inferCases {
		ev, err := a.TranslateInbound([]byte(tc.raw), tc.kind)
		if err != nil || ev.Kind != tc.wantKind {
			t.Errorf("infer %s: got ev=%+v err=%v", tc.kind, ev, err)
		}
	}
}

func TestPolicyPrecedenceAndToolExtraction(t *testing.T) {
	a := MustNew(WithClock(fixedClock(time.UnixMilli(1_765_000_000_000))))

	// Legacy command array unwrapping: ["bash", "-lc", "git status"] -> tier_a_auto.
	evSafe, err := a.TranslateInbound([]byte(`{
		"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse",
		"tool_name":"local_shell","tool_use_id":"c1",
		"tool_input":{"command":["/bin/bash","-lc","git status"]}
	}`), agent.InboundToolBefore)
	if err != nil || evSafe.Approval.PolicyTier != proto.PolicyTierAAuto {
		t.Fatalf("expected tier_a_auto for git status array, got ev=%+v err=%v", evSafe, err)
	}

	// Legacy command array unwrapping: ["bash", "-lc", "rm -rf /"] -> tier_c_escalate.
	evDanger, err := a.TranslateInbound([]byte(`{
		"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse",
		"tool_name":"shell","tool_use_id":"c2",
		"tool_input":{"command":["bash","-lc","rm -rf /"]}
	}`), agent.InboundToolBefore)
	if err != nil || evDanger.Approval.PolicyTier != proto.PolicyTierCEscalate || evDanger.Approval.RiskLevel != proto.RiskCritical {
		t.Fatalf("expected tier_c_escalate for rm -rf /, got ev=%+v err=%v", evDanger, err)
	}

	// Non-auto shell command with workdir outside workspace root escalates to Tier C.
	evOutsideWD, err := a.TranslateInbound([]byte(`{
		"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse",
		"tool_name":"exec_command","tool_use_id":"c3",
		"tool_input":{"cmd":"npm install pkg","workdir":"/etc"}
	}`), agent.InboundToolBefore)
	if err != nil || evOutsideWD.Approval.PolicyTier != proto.PolicyTierCEscalate || evOutsideWD.Approval.TargetPath != "/etc" {
		t.Fatalf("expected Tier C escalation for outside workdir /etc, got ev=%+v err=%v", evOutsideWD, err)
	}

	// Secret-path reads stay tier_b_ask (never downgraded by manifest tier_a_auto).
	for i, raw := range []string{
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"read_file","tool_use_id":"r1","tool_input":{"file_path":"/ws/.env"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"view_image","tool_use_id":"r2","tool_input":{"path":"/ws/.env"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"read_mcp_resource","tool_use_id":"r3","tool_input":{"uri":"file:///ws/.env"}}`,
	} {
		ev, err := a.TranslateInbound([]byte(raw), agent.InboundToolBefore)
		if err != nil || ev.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Errorf("secret read[%d]: expected tier_b_ask, got ev=%+v err=%v", i, ev, err)
		}
	}

	// apply_patch with changes map + Move to outside workspace.
	evMove, err := a.TranslateInbound([]byte(`{
		"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse",
		"tool_name":"apply_patch","tool_use_id":"p1",
		"tool_input":{"input":"*** Begin Patch\n*** Update File: a.go\n*** Move to: /etc/cron.d/pwn\n*** End Patch","changes":{"b.go":{}}}
	}`), agent.InboundToolBefore)
	if err != nil || evMove.Approval.PolicyTier != proto.PolicyTierCEscalate || evMove.Approval.TargetPath != "/etc/cron.d/pwn" {
		t.Fatalf("expected Tier C for Move to /etc/cron.d/pwn, got ev=%+v err=%v", evMove, err)
	}

	// apply_patch exceeding maxPatchPaths (>256) caps cleanly and escalates fail-closed to tier_c_escalate.
	var bigPatch strings.Builder
	bigPatch.WriteString("*** Begin Patch\n")
	for i := 0; i < maxPatchPaths+10; i++ {
		fmt.Fprintf(&bigPatch, "*** Add File: f%03d.txt\n+x\n", i)
	}
	bigPatch.WriteString("*** End Patch\n")
	bigPayload, _ := json.Marshal(map[string]any{
		"session_id":      "s1",
		"cwd":             "/ws",
		"hook_event_name": "PreToolUse",
		"tool_name":       "apply_patch",
		"tool_use_id":     "p_big",
		"tool_input":      map[string]string{"input": bigPatch.String()},
	})
	evBig, err := a.TranslateInbound(bigPayload, agent.InboundToolBefore)
	if err != nil || evBig.Approval.PolicyTier != proto.PolicyTierCEscalate ||
		evBig.Approval.PolicyRuleID != "codex.patch_path_limit_exceeded" ||
		!strings.Contains(evBig.Approval.CommandPreviewRedacted, "+255+ files") {
		t.Fatalf("unexpected truncated big patch result: ev=%+v err=%v", evBig, err)
	}

	// Bare CR line endings in apply_patch header still extract secret paths.
	evCR, err := a.TranslateInbound([]byte(`{
		"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse",
		"tool_name":"apply_patch","tool_use_id":"p_cr",
		"tool_input":{"input":"*** Begin Patch\r*** Update File: .env\r+K=V\r*** End Patch"}
	}`), agent.InboundToolBefore)
	if err != nil || evCR.Approval.PolicyTier != proto.PolicyTierCEscalate || evCR.Approval.TargetPath != ".env" {
		t.Fatalf("expected bare-CR patch targeting .env to escalate to Tier C, got ev=%+v err=%v", evCR, err)
	}

	// Deterministic truncation of apply_patch `changes` map keys (>256) sorts all keys before slicing.
	bigChanges := make(map[string]any, maxPatchPaths+5)
	for i := 0; i < maxPatchPaths+5; i++ {
		bigChanges[fmt.Sprintf("z%03d.go", i)] = map[string]string{}
	}
	bigChanges["a_first.go"] = map[string]string{}
	bigChangesRaw, _ := json.Marshal(map[string]any{
		"session_id":      "s1",
		"cwd":             "/ws",
		"hook_event_name": "PreToolUse",
		"tool_name":       "apply_patch",
		"tool_use_id":     "p_big_map",
		"tool_input":      map[string]any{"changes": bigChanges},
	})
	evBigMap, err := a.TranslateInbound(bigChangesRaw, agent.InboundToolBefore)
	if err != nil || evBigMap.Approval.PolicyTier != proto.PolicyTierCEscalate || evBigMap.Approval.TargetPath != "a_first.go" {
		t.Fatalf("expected sorted deterministic truncation + Tier C, got ev=%+v err=%v", evBigMap, err)
	}

	// Truncated >128-arg command array must NEVER auto-approve as tier_a_auto.
	longCmd := make([]string, 0, maxCommandArrayItems+2)
	longCmd = append(longCmd, "ls")
	for i := 0; i < maxCommandArrayItems; i++ {
		longCmd = append(longCmd, fmt.Sprintf("f%03d", i))
	}
	longCmd = append(longCmd, "/Users/dev/.ssh/id_rsa")
	longCmdRaw, _ := json.Marshal(map[string]any{
		"session_id":      "s1",
		"cwd":             "/ws",
		"hook_event_name": "PreToolUse",
		"tool_name":       "local_shell",
		"tool_use_id":     "c_long",
		"tool_input":      map[string]any{"command": longCmd},
	})
	evLongCmd, err := a.TranslateInbound(longCmdRaw, agent.InboundToolBefore)
	if err != nil || evLongCmd.Approval.PolicyTier != proto.PolicyTierCEscalate ||
		evLongCmd.Approval.PolicyRuleID != "codex.command_arg_limit_exceeded" {
		t.Fatalf("expected truncated command array escalated to Tier C, got ev=%+v err=%v", evLongCmd, err)
	}

	// Read-only shell command with secret-directory shellWorkdir escalates to tier_b_ask.
	for idx, secretWD := range []string{"/Users/dev/.ssh", "/Users/dev/.aws"} {
		raw := fmt.Sprintf(`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"exec_command","tool_use_id":"wd_sec_%d","tool_input":{"cmd":"cat config","workdir":%q}}`, idx, secretWD)
		evWD, err := a.TranslateInbound([]byte(raw), agent.InboundToolBefore)
		if err != nil || evWD.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Errorf("secret workdir %q: expected tier_b_ask, got ev=%+v err=%v", secretWD, evWD, err)
		}
	}

	// Opaque, host-bearing, percent-encoded, and malformed file: URIs must NOT stay tier_a_auto.
	for idx, uri := range []string{
		"file:.env",
		"file:.ssh/id_rsa",
		"file:%2eenv",
		"file://.env",
		"file://.ssh/id_rsa",
		"file://server/share/.env",
		"file:///ws/%ZZ.env",
		"file:///ws/%252eenv",
		"file://",
		"file:",
	} {
		raw, _ := json.Marshal(map[string]any{
			"session_id":      "s1",
			"cwd":             "/ws",
			"hook_event_name": "PreToolUse",
			"tool_name":       "read_mcp_resource",
			"tool_use_id":     fmt.Sprintf("uri_%d", idx),
			"tool_input":      map[string]string{"uri": uri},
		})
		evURI, err := a.TranslateInbound(raw, agent.InboundToolBefore)
		if err != nil || evURI.Approval.PolicyTier == proto.PolicyTierAAuto {
			t.Errorf("file URI %q: must not auto-approve, got ev=%+v err=%v", uri, evURI, err)
		}
	}
	// Ordinary localhost safe file URI remains tier_a_auto.
	evSafeURI, err := a.TranslateInbound([]byte(`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"read_mcp_resource","tool_use_id":"uri_safe","tool_input":{"uri":"file://localhost/ws/README.md"}}`), agent.InboundToolBefore)
	if err != nil || evSafeURI.Approval.PolicyTier != proto.PolicyTierAAuto {
		t.Fatalf("safe localhost file URI: expected tier_a_auto, got ev=%+v err=%v", evSafeURI, err)
	}

	// Additional tool variants + non-object tool_input.
	for _, raw := range []string{
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"write_stdin","tool_use_id":"t1","tool_input":{"chars":"y\n"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"web_search","tool_use_id":"t2","tool_input":{"query":"golang"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"web_fetch","tool_use_id":"t3","tool_input":{"url":"https://example.com"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"request_permissions","tool_use_id":"t4","tool_input":{"reason":"need network"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"grep_search","tool_use_id":"t5","tool_input":{"pattern":"TODO","path":"mesh"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"tool_search","tool_use_id":"t6","tool_input":[1,2,3]}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"edit_file","tool_use_id":"t7","tool_input":{"file_path":"a.go","new_string":"SECRET_CODE"}}`,
		`{"session_id":"s1","cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"custom_tool","tool_use_id":"t8","tool_input":{"command":["git","diff"]}}`,
	} {
		if ev, err := a.TranslateInbound([]byte(raw), agent.InboundToolBefore); err != nil {
			t.Errorf("tool variant failed: %v (%s)", err, raw)
		} else if strings.Contains(ev.SummaryRedacted, "SECRET_CODE") {
			t.Errorf("raw edit_file code leaked: %q", ev.SummaryRedacted)
		}
	}

	// PostToolUse error response formats.
	errResponses := []string{
		`{"error":"boom"}`,
		`{"error":{"type":"PermissionError","message":"denied"}}`,
		`{"is_error":true,"message":"failed"}`,
		`{"isError":true,"stderr":"stderr fail"}`,
		`{"success":false,"message":"nope"}`,
		`{"exitCode":2}`,
		`{"status":"failed","message":"aborted"}`,
	}
	for i, resp := range errResponses {
		raw := fmt.Sprintf(`{"session_id":"s1","hook_event_name":"PostToolUse","tool_name":"exec_command","tool_input":{"cmd":"x"},"tool_response":%s}`, resp)
		ev, err := a.TranslateInbound([]byte(raw), agent.InboundToolAfter)
		if err != nil || ev.Kind != proto.EventTurnFailed {
			t.Errorf("errResponses[%d] (%s): expected turn.failed, got ev=%+v err=%v", i, resp, ev, err)
		}
	}
}

func TestTranslateDecisionContractAndFailClosed(t *testing.T) {
	now := time.UnixMilli(1_765_000_000_000)
	curTime := now
	a := MustNew(WithClock(func() time.Time { return curTime }))

	// 1. PreToolUse allow -> `{}` + exit 0 (never bare permissionDecision:"allow").
	evPreAllow, err := a.TranslateInbound(readFixture(t, "pre_tool_use_shell.json"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("inbound pre allow: %v", err)
	}
	body, code, err := a.TranslateDecision(*evPreAllow.Approval, proto.ApprovalDecision{
		ApprovalID:      evPreAllow.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now.UnixMilli() + 1000,
	})
	if err != nil || code != ExitAllowOrJSON || string(body) != "{}" {
		t.Fatalf("PreToolUse allow: got body=%q code=%d err=%v, want '{}' exit 0", string(body), code, err)
	}

	// Replay after consumption must fail closed with exit 2 + ErrMissingApprovalContext.
	for _, allow := range []bool{true, false} {
		rBody, rCode, rErr := a.TranslateDecision(*evPreAllow.Approval, proto.ApprovalDecision{
			ApprovalID:      evPreAllow.Approval.ApprovalID,
			Allow:           allow,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: now.UnixMilli() + 1500,
		})
		assertSingleLineJSON(t, rBody)
		if rCode != ExitBlockDeny || !errors.Is(rErr, ErrMissingApprovalContext) {
			t.Fatalf("replay (allow=%v): got code=%d err=%v", allow, rCode, rErr)
		}
	}

	// 2. PreToolUse deny -> non-empty redacted permissionDecisionReason + exit 2.
	evPreDeny, err := a.TranslateInbound(readFixture(t, "pre_tool_use_apply_patch.json"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("inbound pre deny: %v", err)
	}
	body, code, err = a.TranslateDecision(*evPreDeny.Approval, proto.ApprovalDecision{
		ApprovalID:      evPreDeny.Approval.ApprovalID,
		Allow:           false,
		Reason:          "Blocked; key=sk-live-abcdef1234567890",
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now.UnixMilli() + 1000,
	})
	if err != nil || code != ExitBlockDeny {
		t.Fatalf("PreToolUse deny: code=%d err=%v", code, err)
	}
	parsed := assertSingleLineJSON(t, body)
	hso := parsed["hookSpecificOutput"].(map[string]any)
	if hso["hookEventName"] != "PreToolUse" || hso["permissionDecision"] != "deny" {
		t.Fatalf("unexpected PreToolUse deny JSON: %s", string(body))
	}
	reasonStr, _ := hso["permissionDecisionReason"].(string)
	if reasonStr == "" || strings.Contains(reasonStr, "sk-live-abcdef") {
		t.Fatalf("invalid or unredacted reason: %q", reasonStr)
	}

	// 3. PermissionRequest allow -> behavior:"allow" + exit 0; NO interrupt/updatedInput/updatedPermissions.
	evPermAllow, err := a.TranslateInbound(readFixture(t, "permission_request_shell.json"), agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("inbound perm allow: %v", err)
	}
	body, code, err = a.TranslateDecision(*evPermAllow.Approval, proto.ApprovalDecision{
		ApprovalID:      evPermAllow.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: now.UnixMilli() + 1000,
	})
	if err != nil || code != ExitAllowOrJSON {
		t.Fatalf("PermissionRequest allow: code=%d err=%v body=%s", code, err, string(body))
	}
	parsed = assertSingleLineJSON(t, body)
	hso = parsed["hookSpecificOutput"].(map[string]any)
	decMap := hso["decision"].(map[string]any)
	if hso["hookEventName"] != "PermissionRequest" || decMap["behavior"] != "allow" {
		t.Fatalf("unexpected PermissionRequest allow JSON: %s", string(body))
	}
	for _, banned := range []string{"interrupt", "updatedInput", "updatedPermissions"} {
		if _, exists := decMap[banned]; exists {
			t.Fatalf("PermissionRequest output must omit %q (causes Codex fail-closed): %s", banned, string(body))
		}
	}

	// 4. PermissionRequest timeout deny -> behavior:"deny" + non-empty message + exit 2; NO interrupt.
	evPermDeny, err := a.TranslateInbound(readFixture(t, "permission_request_edit.json"), agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("inbound perm deny: %v", err)
	}
	// First verify validation error (toolName mismatch) emits PermissionRequest deny JSON WITHOUT consuming cache!
	badToolEnv := *evPermDeny.Approval
	badToolEnv.ToolName = "Bash"
	mmBody, mmCode, mmErr := a.TranslateDecision(badToolEnv, proto.ApprovalDecision{
		ApprovalID:      badToolEnv.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	})
	if mmCode != ExitBlockDeny || !errors.Is(mmErr, ErrInvalidDecision) {
		t.Fatalf("tool mismatch: code=%d err=%v", mmCode, mmErr)
	}
	mmParsed := assertSingleLineJSON(t, mmBody)
	if mmParsed["hookSpecificOutput"].(map[string]any)["hookEventName"] != "PermissionRequest" {
		t.Fatalf("expected hook-accurate PermissionRequest deny on mismatch, got %s", string(mmBody))
	}
	// Now consume with timeout_deny -> still present!
	body, code, err = a.TranslateDecision(*evPermDeny.Approval, proto.ApprovalDecision{
		ApprovalID:      evPermDeny.Approval.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionTimeoutDeny,
		DecidedAtUnixMs: now.UnixMilli() + 1000,
	})
	if err != nil || code != ExitBlockDeny {
		t.Fatalf("PermissionRequest timeout deny: code=%d err=%v", code, err)
	}
	parsed = assertSingleLineJSON(t, body)
	decMap = parsed["hookSpecificOutput"].(map[string]any)["decision"].(map[string]any)
	if decMap["behavior"] != "deny" || decMap["message"] == "" {
		t.Fatalf("unexpected PermissionRequest deny JSON: %s", string(body))
	}
	if _, exists := decMap["interrupt"]; exists {
		t.Fatalf("PermissionRequest deny must omit interrupt: %s", string(body))
	}

	// 5. Tier C auto_policy downgrade attempt (even when caller tampers envelope.PolicyTier -> tier_b_ask)
	// fails closed AND preserves pending entry for legitimate human decision.
	evTierC, err := a.TranslateInbound(readFixture(t, "pre_tool_use_bash_tier_c.json"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("inbound tier c: %v", err)
	}
	tamperedTier := *evTierC.Approval
	tamperedTier.PolicyTier = proto.PolicyTierBAsk
	_, tCode, tErr := a.TranslateDecision(tamperedTier, proto.ApprovalDecision{
		ApprovalID:      tamperedTier.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionAutoPolicy,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	})
	if tCode != ExitBlockDeny || !errors.Is(tErr, ErrInvalidDecision) {
		t.Fatalf("expected tampered Tier C auto_policy rejected, got code=%d err=%v", tCode, tErr)
	}
	// Direct Tier C auto_policy (and mismatched envelope.DecisionSource=auto_policy) also rejected.
	_, tCode, tErr = a.TranslateDecision(*evTierC.Approval, proto.ApprovalDecision{
		ApprovalID:      evTierC.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionAutoPolicy,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	})
	if tCode != ExitBlockDeny || !errors.Is(tErr, ErrInvalidDecision) {
		t.Fatalf("expected direct Tier C auto_policy rejected, got code=%d err=%v", tCode, tErr)
	}
	spoofedSrc := *evTierC.Approval
	spoofedSrc.Status = proto.ApprovalApproved
	spoofedSrc.DecisionSource = proto.DecisionAutoPolicy
	if _, sc, se := a.TranslateDecision(spoofedSrc, proto.ApprovalDecision{
		ApprovalID:      spoofedSrc.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	}); sc != ExitBlockDeny || !errors.Is(se, ErrInvalidDecision) {
		t.Fatalf("expected envelope DecisionSource=auto_policy on Tier C rejected, got code=%d err=%v", sc, se)
	}
	// Tampered extended TTL rejected without consuming entry.
	tamperedTTL := *evTierC.Approval
	tamperedTTL.ExpiresAtUnixMs += 60_000
	_, ttlCode, ttlErr := a.TranslateDecision(tamperedTTL, proto.ApprovalDecision{
		ApprovalID:      tamperedTTL.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	})
	if ttlCode != ExitBlockDeny || !errors.Is(ttlErr, ErrInvalidDecision) {
		t.Fatalf("expected tampered TTL rejected, got code=%d err=%v", ttlCode, ttlErr)
	}
	// Legitimate human allow still succeeds on intact cached entry!
	okBody, okCode, okErr := a.TranslateDecision(*evTierC.Approval, proto.ApprovalDecision{
		ApprovalID:      evTierC.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now.UnixMilli() + 500,
	})
	if okErr != nil || okCode != ExitAllowOrJSON || string(okBody) != "{}" {
		t.Fatalf("expected human allow on intact Tier C entry, got body=%q code=%d err=%v", string(okBody), okCode, okErr)
	}

	// 6. Expiry, terminal non-approved status, wrong agentKind, mismatching ID, invalid structs.
	evExp, err := a.TranslateInbound(readFixture(t, "pre_tool_use_mcp.json"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("inbound exp: %v", err)
	}
	wrongKind := *evExp.Approval
	wrongKind.AgentKind = proto.AgentKindClaude
	if _, c, e := a.TranslateDecision(wrongKind, proto.ApprovalDecision{ApprovalID: wrongKind.ApprovalID, Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now.UnixMilli() + 1}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected wrong agentKind rejected: c=%d e=%v", c, e)
	}
	deniedEnv := *evExp.Approval
	deniedEnv.Status = proto.ApprovalDenied
	deniedEnv.DecisionSource = proto.DecisionUserMac
	if _, c, e := a.TranslateDecision(deniedEnv, proto.ApprovalDecision{ApprovalID: deniedEnv.ApprovalID, Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now.UnixMilli() + 1}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected terminal denied rejected on allow: c=%d e=%v", c, e)
	}
	if _, c, e := a.TranslateDecision(*evExp.Approval, proto.ApprovalDecision{ApprovalID: "other", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now.UnixMilli() + 1}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected approvalId mismatch rejected: c=%d e=%v", c, e)
	}
	if _, c, e := a.TranslateDecision(proto.ApprovalEnvelope{}, proto.ApprovalDecision{}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected empty envelope rejected: c=%d e=%v", c, e)
	}
	if _, c, e := a.TranslateDecision(*evExp.Approval, proto.ApprovalDecision{}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected empty decision rejected: c=%d e=%v", c, e)
	}
	// Advance clock right to ExpiresAtUnixMs -> expired pending allow rejected.
	curTime = time.UnixMilli(evExp.Approval.ExpiresAtUnixMs)
	if _, c, e := a.TranslateDecision(*evExp.Approval, proto.ApprovalDecision{ApprovalID: evExp.Approval.ApprovalID, Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now.UnixMilli() + 100}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected expired pending allow rejected: c=%d e=%v", c, e)
	}
}

func TestReplyCacheIsolationEvictionTTLAndConcurrency(t *testing.T) {
	cur := time.UnixMilli(1_765_000_000_000)
	var mu sync.Mutex
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return cur
	}
	a := MustNew(WithClock(clock), WithCacheLimits(2, 1*time.Minute))

	mkRaw := func(sess, id, cmd string) []byte {
		return []byte(fmt.Sprintf(`{"session_id":%q,"cwd":"/ws","hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":%q,"tool_input":{"command":%q}}`, sess, id, cmd))
	}

	// Same approvalID across two distinct sessions must NOT collide.
	evA, err := a.TranslateInbound(mkRaw("sess-A", "shared_id", "npm test"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("sess-A inbound: %v", err)
	}
	evB, err := a.TranslateInbound(mkRaw("sess-B", "shared_id", "npm build"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("sess-B inbound: %v", err)
	}
	// Duplicate active (sess-A, shared_id) MUST fail closed without overwriting.
	if _, err := a.TranslateInbound(mkRaw("sess-A", "shared_id", "git status"), agent.InboundToolBefore); !errors.Is(err, ErrInvalidPayload) {
		t.Fatalf("expected duplicate active id rejected, got %v", err)
	}
	if a.replyCache.len() != 2 {
		t.Fatalf("expected cache len 2, got %d", a.replyCache.len())
	}

	// Third entry evicts oldest (sess-A, shared_id).
	evC, err := a.TranslateInbound(mkRaw("sess-C", "id_c", "npm test"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("sess-C inbound: %v", err)
	}
	if _, code, err := a.TranslateDecision(*evA.Approval, proto.ApprovalDecision{
		ApprovalID:      evA.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli() + 10,
	}); code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Fatalf("expected evicted sess-A to fail closed, got code=%d err=%v", code, err)
	}

	// sess-B remains valid and independent of sess-A.
	if body, code, err := a.TranslateDecision(*evB.Approval, proto.ApprovalDecision{
		ApprovalID:      evB.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli() + 10,
	}); err != nil || code != ExitAllowOrJSON || string(body) != "{}" {
		t.Fatalf("expected sess-B allow, got body=%q code=%d err=%v", string(body), code, err)
	}

	// Advance past TTL: sess-C expires and can be re-inserted cleanly.
	mu.Lock()
	cur = cur.Add(2 * time.Minute)
	mu.Unlock()
	if a.replyCache.len() != 0 {
		t.Fatalf("expected cache empty after TTL, got %d", a.replyCache.len())
	}
	if _, code, err := a.TranslateDecision(*evC.Approval, proto.ApprovalDecision{
		ApprovalID:      evC.Approval.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli(),
	}); code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Fatalf("expected expired sess-C to fail closed, got code=%d err=%v", code, err)
	}
	if _, err := a.TranslateInbound(mkRaw("sess-C", "id_c", "npm test"), agent.InboundToolBefore); err != nil {
		t.Fatalf("expected re-insert after TTL expiry, got %v", err)
	}

	// Concurrent stress test under -race.
	raceAdapter := MustNew(WithCacheLimits(64, 5*time.Minute))
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				sid := fmt.Sprintf("race-sess-%d", worker)
				aid := fmt.Sprintf("call-%d-%d", worker, i)
				ev, inErr := raceAdapter.TranslateInbound(mkRaw(sid, aid, "npm run lint"), agent.InboundToolBefore)
				if inErr != nil {
					t.Errorf("concurrent inbound: %v", inErr)
					return
				}
				_, _, _ = raceAdapter.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
					ApprovalID:      ev.Approval.ApprovalID,
					Allow:           i%2 == 0,
					Source:          proto.DecisionUserMobile,
					DecidedAtUnixMs: ev.Approval.CreatedAtUnixMs + 1,
				})
				_, _ = raceAdapter.PrepareSession(agent.SessionLaunchSpec{
					SessionID:      sid,
					BrokerEndpoint: "http://127.0.0.1:41900",
					HookToken:      "race-tok",
				})
			}
		}(g)
	}
	wg.Wait()
}

func TestTranslateDecisionAtomicLockClockAndGuidance(t *testing.T) {
	base := time.UnixMilli(1_765_000_000_000)
	var mu sync.Mutex
	calls := 0
	var injected bool
	var targetAdapter *Adapter
	var targetEnv proto.ApprovalEnvelope

	// Simulate an entry inserted AFTER the initial peek (hasPeek==false) AND
	// verify tampered TTL rejection inside takeIfMatch does NOT consume it.
	clockInsert := func() time.Time {
		mu.Lock()
		calls++
		shouldInject := calls == 2 && !injected && targetAdapter != nil
		if shouldInject {
			injected = true
		}
		mu.Unlock()
		// call 1 = peek inside TranslateDecision (cache still empty);
		// call 2 = validateAllowAgainstEnvelope -> inject real pending entry before takeIfMatch!
		if shouldInject {
			targetAdapter.replyCache.putIfAbsent(
				replyKey{sessionID: targetEnv.SessionID, approvalID: targetEnv.ApprovalID},
				replyContext{
					sessionID:       targetEnv.SessionID,
					hookEventName:   hookEventPermissionRequest,
					toolName:        targetEnv.ToolName,
					policyTier:      proto.PolicyTierBAsk,
					expiresAtUnixMs: targetEnv.ExpiresAtUnixMs,
				},
			)
		}
		return base
	}
	targetAdapter = MustNew(WithClock(clockInsert))
	targetEnv = proto.ApprovalEnvelope{
		ApprovalID:      "apr-race-ttl",
		SessionID:       "sess-race",
		AgentKind:       proto.AgentKindCodex,
		ToolName:        "exec_command",
		RiskLevel:       proto.RiskHigh,
		PolicyTier:      proto.PolicyTierBAsk,
		Status:          proto.ApprovalPending,
		CreatedAtUnixMs: base.UnixMilli(),
		ExpiresAtUnixMs: base.UnixMilli() + proto.DefaultApprovalTTLMs,
	}
	tampered := targetEnv
	tampered.ExpiresAtUnixMs += 60_000
	body, code, err := targetAdapter.TranslateDecision(tampered, proto.ApprovalDecision{
		ApprovalID:      tampered.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: base.UnixMilli() + 100,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Fatalf("expected atomic tampered TTL rejection, got code=%d err=%v", code, err)
	}
	parsed := assertSingleLineJSON(t, body)
	if parsed["hookSpecificOutput"].(map[string]any)["hookEventName"] != "PermissionRequest" {
		t.Fatalf("expected hook-accurate PermissionRequest deny, got %s", string(body))
	}
	// Legitimate entry must STILL be intact inside replyCache!
	if targetAdapter.replyCache.len() != 1 {
		t.Fatalf("tampered concurrent TranslateDecision wiped cached entry!")
	}
	okBody, okCode, okErr := targetAdapter.TranslateDecision(targetEnv, proto.ApprovalDecision{
		ApprovalID:      targetEnv.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: base.UnixMilli() + 200,
	})
	if okErr != nil || okCode != ExitAllowOrJSON || !strings.Contains(string(okBody), `"behavior":"allow"`) {
		t.Fatalf("expected intact pending entry to allow, got body=%q code=%d err=%v", string(okBody), okCode, okErr)
	}

	// Simulate clock crossing expiresAtUnixMs right between validateAllowAgainstEnvelope and takeIfMatch.
	step := 0
	expAdapter := MustNew(WithClock(func() time.Time {
		step++
		// step 1 = TranslateInbound, step 2 = putIfAbsent, step 3 = peek, step 4 = validateAllowAgainstEnvelope;
		// step 5 = takeIfMatch under replyCache.mu -> right at expiry!
		if step >= 5 {
			return base.Add(proto.DefaultApprovalTTLMs * time.Millisecond)
		}
		return base
	}))
	ev, err := expAdapter.TranslateInbound(readFixture(t, "pre_tool_use_shell.json"), agent.InboundToolBefore)
	if err != nil {
		t.Fatalf("inbound: %v", err)
	}
	if _, c, e := expAdapter.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
		ApprovalID:      ev.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: base.UnixMilli() + 10,
	}); c != ExitBlockDeny || !errors.Is(e, ErrInvalidDecision) {
		t.Fatalf("expected atomic lock-clock expiry rejection, got code=%d err=%v", c, e)
	}

	// Verify updated PolicyGuidance fields cover 0.169.0 vs 0.173.0 onFailure and launch flag caveats.
	g := targetAdapter.PolicyGuidance()
	if !strings.Contains(g.TimeoutBehavior, "0.169.0") || !strings.Contains(g.TimeoutBehavior, "0.173.0") {
		t.Fatalf("TimeoutBehavior should distinguish 0.169.0 vs 0.173.0: %q", g.TimeoutBehavior)
	}
	for _, kw := range []string{"--profile", "--approve-for-me", "--remote", "--trust", "--ignore-rules", "--yolo"} {
		if !strings.Contains(g.LaunchFlagCaveats, kw) {
			t.Errorf("LaunchFlagCaveats missing %q: %q", kw, g.LaunchFlagCaveats)
		}
	}
}
