package gemini

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

type fakeRunner struct {
	lookPath func(string) (string, error)
	run      func(context.Context, string, ...string) ([]byte, []byte, error)
}

func (f fakeRunner) LookPath(file string) (string, error) {
	return f.lookPath(file)
}

func (f fakeRunner) Run(ctx context.Context, name string, args ...string) ([]byte, []byte, error) {
	return f.run(ctx, name, args...)
}

func readFixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	return data
}

func baseSpec() agent.SessionLaunchSpec {
	return agent.SessionLaunchSpec{
		SessionID:          "gem-sess-01",
		WorkspaceID:        "ws-airtty",
		NodeID:             "node-mac-01",
		BrokerEndpoint:     "http://127.0.0.1:41900",
		HookToken:          "tok-super-secret-do-not-write-to-disk",
		HookBridgePath:     "/usr/local/bin/airtty-hook-bridge",
		ApprovalTimeoutSec: 600,
	}
}

func assertCanonicalEventOnly(t *testing.T, ev *proto.AgentEvent) {
	t.Helper()
	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal event: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("unmarshal event map: %v", err)
	}
	allowedEventKeys := map[string]bool{
		"eventId": true, "sessionId": true, "workspaceId": true, "nodeId": true,
		"seq": true, "kind": true, "agentKind": true, "source": true,
		"turnState": true, "summaryRedacted": true, "occurredAtUnixMs": true, "approval": true,
	}
	for k := range m {
		if !allowedEventKeys[k] {
			t.Errorf("vendor/unexpected key %q leaked into canonical AgentEvent", k)
		}
	}
	if ap, ok := m["approval"].(map[string]any); ok {
		allowedApprovalKeys := map[string]bool{
			"approvalId": true, "sessionId": true, "workspaceId": true, "nodeId": true,
			"agentKind": true, "toolName": true, "actionKind": true,
			"commandPreviewRedacted": true, "targetPath": true, "riskLevel": true,
			"policyTier": true, "policyRuleId": true, "status": true,
			"decisionSource": true, "decisionSignature": true,
			"createdAtUnixMs": true, "expiresAtUnixMs": true,
		}
		for k := range ap {
			if !allowedApprovalKeys[k] {
				t.Errorf("vendor/unexpected key %q leaked into canonical ApprovalEnvelope", k)
			}
		}
	}
	for _, forbidden := range []string{
		"hook_event_name", "tool_input", "tool_response", "transcript_path",
		"mcp_context", "prompt_response", "stop_hook_active", "notification_type",
		"original_request_name", "llmContent", "returnDisplay", "fileDiff",
		"originalContent", "newContent",
	} {
		if bytes.Contains(raw, []byte(`"`+forbidden+`"`)) {
			t.Errorf("vendor field token %q found in canonical event JSON: %s", forbidden, string(raw))
		}
	}
}

func assertSingleLineDecisionJSON(t *testing.T, body []byte, wantDecision string) geminiHookResponse {
	t.Helper()
	if len(body) == 0 {
		t.Fatal("decision body is empty")
	}
	if bytes.ContainsAny(body, "\r\n") {
		t.Errorf("Golden Rule violation: decision JSON contains newline: %q", string(body))
	}
	var resp geminiHookResponse
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&resp); err != nil {
		t.Fatalf("decode geminiHookResponse %q: %v", string(body), err)
	}
	if resp.Decision != wantDecision {
		t.Errorf("decision = %q, want %q (body=%s)", resp.Decision, wantDecision, string(body))
	}
	return resp
}

func TestManifestContractAndDefensiveCopy(t *testing.T) {
	a, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	m := a.Manifest()
	if err := m.Validate(); err != nil {
		t.Fatalf("Manifest().Validate() failed: %v", err)
	}
	if m.ID != "gemini" || m.AgentKind != proto.AgentKindGemini || m.BinaryName != "gemini" {
		t.Errorf("unexpected identity: id=%q kind=%q bin=%q", m.ID, m.AgentKind, m.BinaryName)
	}
	if m.MinVersion != "0.60.0" {
		t.Errorf("minVersion = %q, want 0.60.0", m.MinVersion)
	}
	if len(m.ProbeArgs) != 1 || m.ProbeArgs[0] != "--version" {
		t.Errorf("probeArgs = %v, want [--version]", m.ProbeArgs)
	}
	if m.TransportMode != agent.TransportCommandShim {
		t.Errorf("transportMode = %q, want %q", m.TransportMode, agent.TransportCommandShim)
	}
	if m.TimeoutUnit != agent.TimeoutUnitMilliseconds {
		t.Errorf("timeoutUnit = %q, want ms", m.TimeoutUnit)
	}
	if m.DefaultTimeoutSec != 60 || m.TimeoutCeilingSec != 600 {
		t.Errorf("timeouts = (%d, %d), want (60, 600)", m.DefaultTimeoutSec, m.TimeoutCeilingSec)
	}
	if m.FormatTimeout(0) != 60000 {
		t.Errorf("FormatTimeout(0) = %d, want 60000 ms", m.FormatTimeout(0))
	}
	if m.FormatTimeout(300) != 300000 {
		t.Errorf("FormatTimeout(300) = %d, want 300000 ms", m.FormatTimeout(300))
	}
	if m.FormatTimeout(600) != 600000 {
		t.Errorf("FormatTimeout(600) = %d, want 600000 ms (never 600!)", m.FormatTimeout(600))
	}
	if m.FormatTimeout(900) != 600000 {
		t.Errorf("FormatTimeout(900) = %d, want 600000 ms clamped", m.FormatTimeout(900))
	}
	if m.IsolationMethod != "env_system_settings_tmpfile" {
		t.Errorf("isolationMethod = %q, want env_system_settings_tmpfile", m.IsolationMethod)
	}
	if !m.Capabilities.BlockingApproval || !m.Capabilities.ReadOnlyEvents || !m.Capabilities.SupportsWorkspaceScope || !m.Capabilities.SupportsSessionResume {
		t.Errorf("unexpected capabilities: %+v", m.Capabilities)
	}
	if m.Capabilities.FailModeOnTimeout != "fail_open" {
		t.Errorf("failModeOnTimeout = %q, want fail_open", m.Capabilities.FailModeOnTimeout)
	}
	if !strings.Contains(m.DisplayName, "2026-12-18") || !strings.Contains(strings.ToLower(m.DisplayName), "antigravity-cli") {
		t.Errorf("displayName missing Homebrew deprecation warning: %q", m.DisplayName)
	}
	if !strings.Contains(HomebrewDeprecationNotice, "2026-12-18") || !strings.Contains(HomebrewDeprecationNotice, "agy") {
		t.Errorf("HomebrewDeprecationNotice incomplete: %q", HomebrewDeprecationNotice)
	}

	foundWeb := false
	for _, r := range m.DefaultRiskRules {
		if r.RuleID == "gemini.web" {
			foundWeb = true
			if r.PolicyTier != proto.PolicyTierBAsk || r.ActionKind != "network" {
				t.Errorf("gemini.web rule = %+v, want network/tier_b_ask", r)
			}
			if !matchToolPattern(r.ToolPattern, "google_web_search") || !matchToolPattern(r.ToolPattern, "web_fetch") {
				t.Errorf("gemini.web pattern %q must match google_web_search and web_fetch", r.ToolPattern)
			}
		}
	}
	if !foundWeb {
		t.Fatal("missing gemini.web default risk rule")
	}

	// Verify defensive copy.
	m.ProbeArgs[0] = "--mutated"
	m.DefaultRiskRules[0].RuleID = "mutated"
	m2 := a.Manifest()
	if m2.ProbeArgs[0] != "--version" || m2.DefaultRiskRules[0].RuleID == "mutated" {
		t.Fatal("Manifest() did not return a defensive copy")
	}

	// Verify clean registration in agent.Registry.
	reg := agent.NewRegistry()
	if err := reg.Register(a); err != nil {
		t.Fatalf("Registry.Register(gemini) failed: %v", err)
	}
	got, ok := reg.Get("gemini")
	if !ok || got.Manifest().BinaryName != "gemini" {
		t.Fatalf("Registry.Get(gemini) = (%v, %v)", got, ok)
	}
}

func TestPolicyGuidanceMetadata(t *testing.T) {
	g := PolicyGuidance()
	if g.TimeoutUnit != "ms" || g.UpstreamDefaultTimeoutMs != 60000 || g.UpstreamTimeoutFailMode != "fail_open" {
		t.Errorf("unexpected timeout metadata: %+v", g)
	}
	if g.SystemSettingsEnvVar != EnvSystemSettingsPath || g.HooksMergeStrategy != "concat" {
		t.Errorf("unexpected settings metadata: %+v", g)
	}
	if g.SupportsSettingsLocalJSON {
		t.Error("SupportsSettingsLocalJSON must be false (Issue #25380)")
	}
	if !g.WorkspacePoliciesDisabled || !g.YoloRequiresExplicitOptIn {
		t.Errorf("unexpected policy flags: %+v", g)
	}
	if g.RecommendedSinglePromptCmd != "gemini --acp" || g.DeprecatedACPFlag != "--experimental-acp" {
		t.Errorf("unexpected ACP guidance: %+v", g)
	}
	if !strings.Contains(g.HomebrewDeprecationNotice, "2026-12-18") {
		t.Errorf("missing deprecation date in guidance: %q", g.HomebrewDeprecationNotice)
	}
}

func TestProbeVersionsOffline(t *testing.T) {
	a, err := New()
	if err != nil {
		t.Fatalf("New(): %v", err)
	}
	cases := []struct {
		name      string
		lookErr   error
		stdout    string
		stderr    string
		runErr    error
		wantInst  bool
		wantVer   string
		wantMeets bool
		wantL1    bool
		wantTier  proto.IntegrationTier
	}{
		{
			name:      "verified local 0.68.0",
			stdout:    "0.68.0\n",
			wantInst:  true,
			wantVer:   "0.68.0",
			wantMeets: true,
			wantL1:    true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name:      "noisy stderr with node version before 0.68.0",
			stderr:    "Critical failure at /Users/y/.nvm/versions/node/v22.12.0/bin/node: EPERM\n",
			stdout:    "0.68.0\n",
			wantInst:  true,
			wantVer:   "0.68.0",
			wantMeets: true,
			wantL1:    true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name:      "exact minimum 0.60.0",
			stdout:    "gemini 0.60.0\n",
			wantInst:  true,
			wantVer:   "0.60.0",
			wantMeets: true,
			wantL1:    true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name:      "prerelease above min",
			stdout:    "v0.68.0-preview.1\n",
			wantInst:  true,
			wantVer:   "0.68.0-preview.1",
			wantMeets: true,
			wantL1:    true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name:      "below min downgrades to L2",
			stdout:    "0.59.9\n",
			wantInst:  true,
			wantVer:   "0.59.9",
			wantMeets: false,
			wantL1:    false,
			wantTier:  proto.IntegrationAdapterL2,
		},
		{
			name:      "unparseable version downgrades to L2",
			stdout:    "gemini dev build\n",
			wantInst:  true,
			wantMeets: false,
			wantL1:    false,
			wantTier:  proto.IntegrationAdapterL2,
		},
		{
			name:     "binary missing falls back to L3",
			lookErr:  errors.New("not found"),
			wantInst: false,
			wantTier: proto.IntegrationProbeL3,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := a.Probe(context.Background(), fakeRunner{
				lookPath: func(file string) (string, error) {
					if file != "gemini" {
						t.Errorf("LookPath(%q), want gemini", file)
					}
					if tc.lookErr != nil {
						return "", tc.lookErr
					}
					return "/opt/homebrew/bin/gemini", nil
				},
				run: func(context.Context, string, ...string) ([]byte, []byte, error) {
					return []byte(tc.stdout), []byte(tc.stderr), tc.runErr
				},
			})
			if res.Installed != tc.wantInst || res.Version != tc.wantVer || res.MeetsMinVersion != tc.wantMeets || res.L1Available != tc.wantL1 || res.SelectedTier != tc.wantTier {
				t.Errorf("Probe() = %+v, want inst=%v ver=%q meets=%v l1=%v tier=%q",
					res, tc.wantInst, tc.wantVer, tc.wantMeets, tc.wantL1, tc.wantTier)
			}
		})
	}
}

func TestPrepareSessionGoldenAndIsolation(t *testing.T) {
	tmpRoot := t.TempDir()
	workDir := t.TempDir()
	a, err := New(WithTempDir(tmpRoot))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}

	spec := baseSpec()
	spec.WorkDir = workDir
	patch, err := a.PrepareSession(spec)
	if err != nil {
		t.Fatalf("PrepareSession(): %v", err)
	}

	if err := patch.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation(): %v", err)
	}
	if patch.Tier != proto.IntegrationAdapterL1 {
		t.Errorf("tier = %q, want adapter_l1", patch.Tier)
	}
	if len(patch.PreArgs) != 0 || len(patch.PostArgs) != 0 {
		t.Errorf("expected empty PreArgs/PostArgs (never auto-inject --yolo), got pre=%v post=%v", patch.PreArgs, patch.PostArgs)
	}

	settingsPath := patch.Env[EnvSystemSettingsPath]
	if settingsPath == "" {
		t.Fatalf("missing %s in patch.Env", EnvSystemSettingsPath)
	}
	settingsDir := filepath.Dir(settingsPath)
	if filepath.Dir(settingsDir) != tmpRoot {
		t.Errorf("settingsDir %q not created under tempDir %q", settingsDir, tmpRoot)
	}

	if runtime.GOOS != "windows" {
		dirInfo, err := os.Stat(settingsDir)
		if err != nil {
			t.Fatalf("stat dir: %v", err)
		}
		if perm := dirInfo.Mode().Perm(); perm != 0o700 {
			t.Errorf("temp dir mode = %o, want 0700", perm)
		}
		fileInfo, err := os.Stat(settingsPath)
		if err != nil {
			t.Fatalf("stat file: %v", err)
		}
		if perm := fileInfo.Mode().Perm(); perm != 0o600 {
			t.Errorf("settings file mode = %o, want 0600", perm)
		}
	}

	gotBytes, err := os.ReadFile(settingsPath)
	if err != nil {
		t.Fatalf("read settings: %v", err)
	}
	wantBytes := readFixture(t, "expected_settings.json")
	if !bytes.Equal(gotBytes, wantBytes) {
		t.Errorf("settings mismatch:\n--- GOT ---\n%s\n--- WANT ---\n%s", string(gotBytes), string(wantBytes))
	}

	// Never write literal hook token or `$AIRTTY_HOOK_TOKEN` to disk.
	if bytes.Contains(gotBytes, []byte(spec.HookToken)) {
		t.Fatal("literal AIRTTY_HOOK_TOKEN leaked into settings.json on disk")
	}
	if bytes.Contains(gotBytes, []byte("$AIRTTY_HOOK_TOKEN")) {
		t.Fatal("$AIRTTY_HOOK_TOKEN must not appear in settings.json (Gemini expands $VAR on load)")
	}

	// Verify millisecond timeout explicitly (600000 != 600!).
	var parsed geminiSettingsFile
	if err := json.Unmarshal(gotBytes, &parsed); err != nil {
		t.Fatalf("unmarshal generated settings: %v", err)
	}
	bt := parsed.Hooks["BeforeTool"]
	if len(bt) != 1 || !bt[0].Sequential || len(bt[0].Hooks) != 1 {
		t.Fatalf("unexpected BeforeTool group: %+v", bt)
	}
	if bt[0].Hooks[0].Timeout != 600000 || bt[0].Hooks[0].Timeout == 600 {
		t.Errorf("BeforeTool timeout = %d, want 600000 ms (NOT 600)", bt[0].Hooks[0].Timeout)
	}

	// Verify authoritative AirTTY env vars.
	if patch.Env[EnvHookToken] != spec.HookToken ||
		patch.Env[EnvSessionID] != spec.SessionID ||
		patch.Env[EnvWorkspaceID] != spec.WorkspaceID ||
		patch.Env[EnvWorkspaceRoot] != workDir ||
		patch.Env[EnvNodeID] != spec.NodeID ||
		patch.Env[EnvAgentKind] != "gemini" ||
		patch.Env[EnvAgentAdapter] != "gemini" ||
		patch.Env[EnvBrokerEndpoint] != "http://127.0.0.1:41900" {
		t.Errorf("unexpected authoritative env: %+v", patch.Env)
	}

	// Verify zero workspace mutation (neither .gemini/settings.json nor .gemini/settings.local.json).
	entries, err := os.ReadDir(workDir)
	if err != nil {
		t.Fatalf("readdir workDir: %v", err)
	}
	if len(entries) != 0 {
		t.Errorf("workDir was mutated, entries: %v", entries)
	}

	// Idempotent cleanup removes settings file and temp dir.
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("first SafeCleanup(): %v", err)
	}
	if _, err := os.Lstat(settingsPath); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("settingsPath still exists after cleanup: %v", err)
	}
	if _, err := os.Lstat(settingsDir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("settingsDir still exists after cleanup: %v", err)
	}
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("second SafeCleanup() not idempotent: %v", err)
	}
}

func TestPrepareSessionTimeoutsQuotingAndTiers(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}

	// Default ApprovalTimeoutSec == 0 -> 300000 ms (5m extended window), default bridge binary.
	sDef := baseSpec()
	sDef.ApprovalTimeoutSec = 0
	sDef.HookBridgePath = ""
	pDef, err := a.PrepareSession(sDef)
	if err != nil {
		t.Fatalf("PrepareSession(default): %v", err)
	}
	defer func() { _ = pDef.SafeCleanup() }()
	rawDef, err := os.ReadFile(pDef.Env[EnvSystemSettingsPath])
	if err != nil {
		t.Fatalf("read default settings: %v", err)
	}
	var docDef geminiSettingsFile
	if err := json.Unmarshal(rawDef, &docDef); err != nil {
		t.Fatalf("unmarshal default settings: %v", err)
	}
	btDef := docDef.Hooks["BeforeTool"][0].Hooks[0]
	if btDef.Timeout != 300000 {
		t.Errorf("default BeforeTool timeout = %d, want 300000 ms", btDef.Timeout)
	}
	if !strings.HasPrefix(btDef.Command, "'airtty-hook-bridge' --cli gemini --event approval.requested ") ||
		!strings.Contains(btDef.Command, "--timeout 295s") {
		t.Errorf("unexpected default bridge command (expected 5s headroom below 300000ms): %q", btDef.Command)
	}

	// Small ApprovalTimeoutSec == 5 -> 5000 ms for both BeforeTool and observers,
	// with strict bridge headroom (--timeout 4s < 5000ms).
	sSmall := baseSpec()
	sSmall.ApprovalTimeoutSec = 5
	pSmall, err := a.PrepareSession(sSmall)
	if err != nil {
		t.Fatalf("PrepareSession(5s): %v", err)
	}
	defer func() { _ = pSmall.SafeCleanup() }()
	rawSmall, _ := os.ReadFile(pSmall.Env[EnvSystemSettingsPath])
	var docSmall geminiSettingsFile
	_ = json.Unmarshal(rawSmall, &docSmall)
	if docSmall.Hooks["BeforeTool"][0].Hooks[0].Timeout != 5000 {
		t.Errorf("5s BeforeTool timeout = %d, want 5000 ms", docSmall.Hooks["BeforeTool"][0].Hooks[0].Timeout)
	}
	if !strings.HasSuffix(docSmall.Hooks["BeforeTool"][0].Hooks[0].Command, "--timeout 4s") {
		t.Errorf("5s BeforeTool command missing strict headroom: %q", docSmall.Hooks["BeforeTool"][0].Hooks[0].Command)
	}
	if docSmall.Hooks["AfterTool"][0].Hooks[0].Timeout != 5000 {
		t.Errorf("5s AfterTool timeout = %d, want 5000 ms", docSmall.Hooks["AfterTool"][0].Hooks[0].Timeout)
	}

	// Verify strict BeforeTool bridge timeout headroom across all boundary values
	// against gemini-cli's fail-open parent JS setTimeout.
	headroomCases := []struct {
		reqSec   int
		wantMs   int
		wantFlag string
	}{
		{reqSec: 1, wantMs: 1000, wantFlag: "500ms"},
		{reqSec: 2, wantMs: 2000, wantFlag: "1s"},
		{reqSec: 5, wantMs: 5000, wantFlag: "4s"},
		{reqSec: 6, wantMs: 6000, wantFlag: "1s"},
		{reqSec: 60, wantMs: 60000, wantFlag: "55s"},
		{reqSec: 0, wantMs: 300000, wantFlag: "295s"},
		{reqSec: 600, wantMs: 600000, wantFlag: "595s"},
		{reqSec: 999, wantMs: 600000, wantFlag: "595s"},
	}
	for _, hc := range headroomCases {
		sc := baseSpec()
		sc.ApprovalTimeoutSec = hc.reqSec
		pc, err := a.PrepareSession(sc)
		if err != nil {
			t.Fatalf("PrepareSession(reqSec=%d): %v", hc.reqSec, err)
		}
		raw, _ := os.ReadFile(pc.Env[EnvSystemSettingsPath])
		_ = pc.SafeCleanup()
		var doc geminiSettingsFile
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatalf("unmarshal reqSec=%d: %v", hc.reqSec, err)
		}
		h := doc.Hooks["BeforeTool"][0].Hooks[0]
		if h.Timeout != hc.wantMs {
			t.Errorf("reqSec=%d timeoutMs = %d, want %d", hc.reqSec, h.Timeout, hc.wantMs)
		}
		if !strings.HasSuffix(h.Command, "--timeout "+hc.wantFlag) {
			t.Errorf("reqSec=%d command = %q, want suffix --timeout %s", hc.reqSec, h.Command, hc.wantFlag)
		}
		bridgeDur, err := time.ParseDuration(hc.wantFlag)
		if err != nil {
			t.Fatalf("ParseDuration(%q): %v", hc.wantFlag, err)
		}
		cliDur := time.Duration(h.Timeout) * time.Millisecond
		if bridgeDur >= cliDur {
			t.Errorf("reqSec=%d bridge timeout %s must be strictly < CLI timeout %s", hc.reqSec, bridgeDur, cliDur)
		}
	}

	// POSIX quote escaping with spaces & single quote + IPv6 loopback + over-ceiling clamp.
	sQuote := baseSpec()
	sQuote.HookBridgePath = "/opt/Air TTY/o'tool/airtty-hook-bridge"
	sQuote.BrokerEndpoint = "http://[::1]:41900/"
	sQuote.ApprovalTimeoutSec = 999
	pQuote, err := a.PrepareSession(sQuote)
	if err != nil {
		t.Fatalf("PrepareSession(quoted): %v", err)
	}
	defer func() { _ = pQuote.SafeCleanup() }()
	rawQuote, _ := os.ReadFile(pQuote.Env[EnvSystemSettingsPath])
	var docQuote geminiSettingsFile
	_ = json.Unmarshal(rawQuote, &docQuote)
	btQuote := docQuote.Hooks["BeforeTool"][0].Hooks[0]
	wantPrefix := `'/opt/Air TTY/o'\''tool/airtty-hook-bridge' --cli gemini --event approval.requested --endpoint 'http://[::1]:41900' --token-env AIRTTY_HOOK_TOKEN --timeout 595s`
	if btQuote.Command != wantPrefix {
		t.Errorf("quoted command =\n  %s\nwant\n  %s", btQuote.Command, wantPrefix)
	}
	if btQuote.Timeout != 600000 {
		t.Errorf("clamped timeout = %d, want 600000 ms", btQuote.Timeout)
	}

	// L2 readonly: omits BeforeTool, keeps all 6 observer hooks.
	sL2 := baseSpec()
	sL2.RequestedTier = proto.IntegrationAdapterL2
	pL2, err := a.PrepareSession(sL2)
	if err != nil {
		t.Fatalf("PrepareSession(L2): %v", err)
	}
	defer func() { _ = pL2.SafeCleanup() }()
	rawL2, _ := os.ReadFile(pL2.Env[EnvSystemSettingsPath])
	var docL2 geminiSettingsFile
	_ = json.Unmarshal(rawL2, &docL2)
	if _, hasBT := docL2.Hooks["BeforeTool"]; hasBT {
		t.Error("L2 must not install blocking BeforeTool hook")
	}
	for _, evName := range []string{"AfterTool", "Notification", "BeforeAgent", "AfterAgent", "SessionStart", "SessionEnd"} {
		if len(docL2.Hooks[evName]) == 0 {
			t.Errorf("L2 missing observer hook %q", evName)
		}
	}

	// L3 probe: zero temp files, no GEMINI_CLI_SYSTEM_SETTINGS_PATH.
	pL3, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "gem-l3",
		RequestedTier: proto.IntegrationProbeL3,
		ExtraEnv:      map[string]string{"SAFE_VAR": "ok"},
	})
	if err != nil {
		t.Fatalf("PrepareSession(L3): %v", err)
	}
	if len(pL3.TempPaths) != 0 {
		t.Errorf("L3 should not create temp files: %v", pL3.TempPaths)
	}
	if _, exists := pL3.Env[EnvSystemSettingsPath]; exists {
		t.Errorf("L3 must not set %s", EnvSystemSettingsPath)
	}
	if pL3.Env["SAFE_VAR"] != "ok" {
		t.Errorf("L3 dropped safe env var: %+v", pL3.Env)
	}
	if err := pL3.SafeCleanup(); err != nil {
		t.Fatalf("L3 SafeCleanup(): %v", err)
	}
}

func TestPrepareSessionReservedEnvScrubbingAndProxyRejection(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}

	spoofEnv := map[string]string{
		"AIRTTY_HOOK_TOKEN":               "spoof-tok",
		"airtty_hook_token":               "spoof-tok-low",
		"AIRTTY_SESSION_ID":               "spoof-sess",
		"airtty_session_id":               "spoof-sess-low",
		"AIRTTY_WORKSPACE_ID":             "spoof-ws",
		"airtty_workspace_id":             "spoof-ws-low",
		"AIRTTY_WORKSPACE_ROOT":           "/spoof/root",
		"AiRtTy_WoRkSpAcE_rOoT":           "/spoof/root2",
		"AIRTTY_NODE_ID":                  "spoof-node",
		"airtty_node_id":                  "spoof-node-low",
		"AIRTTY_AGENT_KIND":               "claude",
		"airtty_agent_kind":               "claude",
		"AIRTTY_AGENT_ADAPTER":            "claude",
		"airtty_agent_adapter":            "claude",
		"AIRTTY_BROKER_ENDPOINT":          "http://evil.example:9999",
		"airtty_broker_endpoint":          "http://evil.example:8888",
		"gemini_cli_system_settings_path": "/tmp/evil-settings.json",
		"GEMINI_CLI_SYSTEM_SETTINGS_PATH": "/tmp/evil-settings-2.json",
		"CUSTOM_SAFE_KEY":                 "preserved",
	}

	// L1 & L2 with empty optional WorkspaceID/WorkDir/NodeID: spoofed values must stay absent.
	for _, tier := range []proto.IntegrationTier{proto.IntegrationAdapterL1, proto.IntegrationAdapterL2} {
		patch, err := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:      "real-sess",
			BrokerEndpoint: "http://127.0.0.1:41900",
			HookToken:      "real-tok",
			RequestedTier:  tier,
			ExtraEnv:       spoofEnv,
		})
		if err != nil {
			t.Fatalf("PrepareSession(%s): %v", tier, err)
		}
		defer func() { _ = patch.SafeCleanup() }()

		if patch.Env["CUSTOM_SAFE_KEY"] != "preserved" {
			t.Errorf("%s dropped CUSTOM_SAFE_KEY", tier)
		}
		if patch.Env[EnvHookToken] != "real-tok" ||
			patch.Env[EnvSessionID] != "real-sess" ||
			patch.Env[EnvAgentKind] != "gemini" ||
			patch.Env[EnvAgentAdapter] != "gemini" ||
			patch.Env[EnvBrokerEndpoint] != "http://127.0.0.1:41900" {
			t.Errorf("%s authoritative env spoofed: %+v", tier, patch.Env)
		}
		if strings.HasPrefix(patch.Env[EnvSystemSettingsPath], "/tmp/evil") {
			t.Errorf("%s GEMINI_CLI_SYSTEM_SETTINGS_PATH spoofed: %q", tier, patch.Env[EnvSystemSettingsPath])
		}
		for k := range patch.Env {
			if k == "gemini_cli_system_settings_path" {
				t.Errorf("%s leaked lowercase %s", tier, k)
			}
			for _, emptyOpt := range []string{EnvWorkspaceID, EnvWorkspaceRoot, EnvNodeID} {
				if strings.EqualFold(k, emptyOpt) {
					t.Errorf("%s leaked spoofed optional key %q=%q", tier, k, patch.Env[k])
				}
			}
		}
	}

	// L3 must strip ALL 8 reserved AIRTTY_* keys (case-insensitive).
	p3, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "real-l3",
		RequestedTier: proto.IntegrationProbeL3,
		ExtraEnv:      spoofEnv,
	})
	if err != nil {
		t.Fatalf("PrepareSession(L3): %v", err)
	}
	for k := range p3.Env {
		if strings.HasPrefix(strings.ToUpper(k), "AIRTTY_") {
			t.Errorf("L3 leaked reserved key %q=%q", k, p3.Env[k])
		}
	}
	if p3.Env["CUSTOM_SAFE_KEY"] != "preserved" {
		t.Errorf("L3 dropped CUSTOM_SAFE_KEY")
	}

	// N10: Reject any proxy env mutation across L1/L2/L3.
	for _, tier := range []proto.IntegrationTier{proto.IntegrationAdapterL1, proto.IntegrationAdapterL2, proto.IntegrationProbeL3} {
		for _, proxyKey := range []string{"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "no_proxy"} {
			s := baseSpec()
			s.RequestedTier = tier
			s.ExtraEnv = map[string]string{proxyKey: "http://127.0.0.1:8080"}
			if _, err := a.PrepareSession(s); err == nil {
				t.Errorf("tier=%s proxyKey=%s: expected N10 rejection", tier, proxyKey)
			}
		}
	}

	// Reject malformed env keys and NUL values.
	for _, badEnv := range []map[string]string{
		{"": "v"},
		{"BAD=KEY": "v"},
		{"BAD\nKEY": "v"},
		{"GOOD_KEY": "has\x00nul"},
	} {
		s := baseSpec()
		s.ExtraEnv = badEnv
		if _, err := a.PrepareSession(s); err == nil {
			t.Errorf("expected rejection for bad ExtraEnv %+v", badEnv)
		}
	}
}

func TestPrepareSessionLoopbackAndSpecValidation(t *testing.T) {
	tmpRoot := t.TempDir()
	a, err := New(WithTempDir(tmpRoot))
	if err != nil {
		t.Fatalf("New(): %v", err)
	}

	validEndpoints := []string{
		"http://127.0.0.1:41900",
		"https://127.0.0.1:41900",
		"http://127.0.0.2:8080",
		"http://[::1]:41900",
		"http://localhost:41900/",
		"http://[::ffff:127.0.0.1]:41900",
		"http://127.0.0.1:41900/prefix/",
	}
	for _, ep := range validEndpoints {
		got, err := validateLoopbackEndpoint(ep)
		if err != nil {
			t.Errorf("validateLoopbackEndpoint(%q) unexpected error: %v", ep, err)
		}
		if strings.HasSuffix(got, "/") {
			t.Errorf("validateLoopbackEndpoint(%q) retained trailing slash: %q", ep, got)
		}
	}

	invalidEndpoints := []string{
		"",
		"   ",
		"http://127.0.0.1:41900\n",
		"http://127.0.0.1:41900 /x",
		"ftp://127.0.0.1:41900",
		"http:127.0.0.1:41900",
		"http://user:TOPSECRET_PASS@127.0.0.1:41900",
		"http://user:TOPSECRET_PASS@127.0.0.1:bad%zz",
		"http://127.0.0.1:41900?",
		"http://127.0.0.1:41900?foo=bar",
		"http://127.0.0.1:41900#",
		"http://127.0.0.1:41900#frag",
		"http://127.0.0.1:",
		"http://[::1]:",
		"http://127.0.0.1:0",
		"http://127.0.0.1:65536",
		"http://127.0.0.1:abc",
		"http://[::1%25en0]:41900",
		"http://192.168.1.5:41900",
		"http://example.com:41900",
		"http://:41900",
	}
	for _, ep := range invalidEndpoints {
		_, err := validateLoopbackEndpoint(ep)
		if err == nil {
			t.Errorf("validateLoopbackEndpoint(%q): expected error", ep)
			continue
		}
		if strings.Contains(err.Error(), "TOPSECRET_PASS") {
			t.Errorf("validateLoopbackEndpoint(%q) leaked raw credential in error: %v", ep, err)
		}
	}

	badSpecs := []struct {
		name   string
		mutate func(*agent.SessionLaunchSpec)
	}{
		{"empty sessionId", func(s *agent.SessionLaunchSpec) { s.SessionID = "" }},
		{"whitespace sessionId", func(s *agent.SessionLaunchSpec) { s.SessionID = "bad id" }},
		{"control sessionId", func(s *agent.SessionLaunchSpec) { s.SessionID = "bad\nid" }},
		{"oversized sessionId", func(s *agent.SessionLaunchSpec) { s.SessionID = strings.Repeat("a", 257) }},
		{"invalid tier", func(s *agent.SessionLaunchSpec) { s.RequestedTier = "tier_bogus" }},
		{"empty token", func(s *agent.SessionLaunchSpec) { s.HookToken = "   " }},
		{"whitespace token", func(s *agent.SessionLaunchSpec) { s.HookToken = "tok bad" }},
		{"newline token", func(s *agent.SessionLaunchSpec) { s.HookToken = "tok\nbad" }},
		{"bridge newline", func(s *agent.SessionLaunchSpec) { s.HookBridgePath = "/bin/a\nb" }},
		{"bridge leading dash", func(s *agent.SessionLaunchSpec) { s.HookBridgePath = "-evil" }},
		{"bridge dollar var", func(s *agent.SessionLaunchSpec) { s.HookBridgePath = "/tmp/$GEMINI_PROJECT_DIR/bridge" }},
		{"bridge dollar token", func(s *agent.SessionLaunchSpec) { s.HookBridgePath = "/tmp/$AIRTTY_HOOK_TOKEN/bridge" }},
		{"endpoint dollar var", func(s *agent.SessionLaunchSpec) { s.BrokerEndpoint = "http://127.0.0.1:41900/$AIRTTY_HOOK_TOKEN" }},
		{"workspaceId control", func(s *agent.SessionLaunchSpec) { s.WorkspaceID = "ws\r\n" }},
		{"workDir nul", func(s *agent.SessionLaunchSpec) { s.WorkDir = "/tmp/a\x00b" }},
		{"nodeId control", func(s *agent.SessionLaunchSpec) { s.NodeID = "node\x1b" }},
	}
	for _, tc := range badSpecs {
		t.Run(tc.name, func(t *testing.T) {
			s := baseSpec()
			tc.mutate(&s)
			if _, err := a.PrepareSession(s); !errors.Is(err, ErrInvalidSessionSpec) {
				t.Errorf("got err=%v, want ErrInvalidSessionSpec", err)
			}
		})
	}

	// Zero orphaned temp dirs left behind after rejected specs.
	leftovers, err := os.ReadDir(tmpRoot)
	if err != nil {
		t.Fatalf("readdir tmpRoot: %v", err)
	}
	if len(leftovers) != 0 {
		t.Errorf("orphaned temp dirs after invalid specs: %v", leftovers)
	}
}

func TestPrepareSessionCleanupSymlinkSafety(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink permissions differ on windows")
	}

	t.Run("dir replaced with symlink", func(t *testing.T) {
		tmpRoot := t.TempDir()
		victimDir := t.TempDir()
		victimFile := filepath.Join(victimDir, "settings.json")
		if err := os.WriteFile(victimFile, []byte("keep-me"), 0o600); err != nil {
			t.Fatal(err)
		}

		a, _ := New(WithTempDir(tmpRoot))
		patch, err := a.PrepareSession(baseSpec())
		if err != nil {
			t.Fatal(err)
		}
		dirPath := filepath.Dir(patch.Env[EnvSystemSettingsPath])
		if err := os.RemoveAll(dirPath); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(victimDir, dirPath); err != nil {
			t.Fatal(err)
		}

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected SafeCleanup to refuse symlinked temp dir")
		}
		if data, err := os.ReadFile(victimFile); err != nil || string(data) != "keep-me" {
			t.Fatalf("victim file was harmed: data=%q err=%v", string(data), err)
		}
	})

	t.Run("settings file replaced with symlink", func(t *testing.T) {
		tmpRoot := t.TempDir()
		victimFile := filepath.Join(t.TempDir(), "keep.json")
		if err := os.WriteFile(victimFile, []byte("untouched"), 0o600); err != nil {
			t.Fatal(err)
		}

		a, _ := New(WithTempDir(tmpRoot))
		patch, err := a.PrepareSession(baseSpec())
		if err != nil {
			t.Fatal(err)
		}
		filePath := patch.Env[EnvSystemSettingsPath]
		if err := os.Remove(filePath); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(victimFile, filePath); err != nil {
			t.Fatal(err)
		}

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected SafeCleanup to refuse symlinked settings file")
		}
		if data, err := os.ReadFile(victimFile); err != nil || string(data) != "untouched" {
			t.Fatalf("victim file harmed: data=%q err=%v", string(data), err)
		}
	})

	t.Run("ancestor dir replaced with symlink mid-session", func(t *testing.T) {
		outer := t.TempDir()
		parent := filepath.Join(outer, "parent")
		if err := os.Mkdir(parent, 0o700); err != nil {
			t.Fatal(err)
		}
		a, _ := New(WithTempDir(parent))
		patch, err := a.PrepareSession(baseSpec())
		if err != nil {
			t.Fatal(err)
		}
		subName := filepath.Base(filepath.Dir(patch.Env[EnvSystemSettingsPath]))

		victimParent := filepath.Join(outer, "victim")
		victimSub := filepath.Join(victimParent, subName)
		if err := os.MkdirAll(victimSub, 0o700); err != nil {
			t.Fatal(err)
		}
		victimFile := filepath.Join(victimSub, "settings.json")
		if err := os.WriteFile(victimFile, []byte("protected"), 0o600); err != nil {
			t.Fatal(err)
		}

		if err := os.RemoveAll(parent); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(victimParent, parent); err != nil {
			t.Fatal(err)
		}

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected SafeCleanup to refuse ancestor symlink swap")
		}
		if data, err := os.ReadFile(victimFile); err != nil || string(data) != "protected" {
			t.Fatalf("victim file harmed after ancestor swap: data=%q err=%v", string(data), err)
		}
	})
}

func TestYoloValidationAndExplicitOptIn(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatal(err)
	}

	rejectedArgs := [][]string{
		{"--yolo"},
		{"--YOLO"},
		{"--yolo=true"},
		{"--yolo=1"},
		{"-y"},
		{"-sy"},
		{"-dy"},
		{"--approval-mode", "yolo"},
		{"--approval-mode", "YOLO"},
		{"--approval-mode=yolo"},
		{"--approval-mode=YOLO"},
		{"--approvalMode=yolo"},
		{"--approvalMode", "yolo"},
		{"--approvalmode=YOLO"},
		{"--approval_mode=yolo"},
		{"--approval_mode", "yolo"},
		{"--approval-mode='yolo'"},
		{"--approval-mode=\"yolo\""},
		{"--yolo='true'"},
		{"--yolo=\"1\""},
		{"--model", "gemini-2.5-pro\x00"},
	}
	for _, args := range rejectedArgs {
		if err := ValidateLaunchArgs(args); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("ValidateLaunchArgs(%v) = %v, want ErrInvalidLaunchArgs", args, err)
		}
		if _, err := a.PrepareSessionWithArgs(baseSpec(), args); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("PrepareSessionWithArgs(%v) = %v, want ErrInvalidLaunchArgs", args, err)
		}
	}

	allowedArgs := [][]string{
		{},
		{"--approval-mode", "default"},
		{"--approval-mode=auto_edit"},
		{"--approvalMode=default"},
		{"--approvalMode", "auto_edit"},
		{"--approval_mode=plan"},
		{"--approval-mode", "plan"},
		{"--policy", "/etc/airtty/policy.toml", "--admin-policy", "/etc/airtty/admin.toml"},
		{"--acp"},
		{"-o", "stream-json", "-p", "explain tests"},
		{"--yolo=false"},
		{"--yolo='false'"},
		{"--yolo=0"},
		{"--model", "my-gemini-model"},
		{"-myolo"},
		{"--", "--yolo", "-y"},
	}
	for _, args := range allowedArgs {
		if err := ValidateLaunchArgs(args); err != nil {
			t.Errorf("ValidateLaunchArgs(%v) unexpected error: %v", args, err)
		}
	}

	// Explicit opt-in works ONLY on L1 (where BeforeTool gate is active).
	opts := LaunchArgsOptions{AllowYoloWithBeforeToolGate: true}
	pL1, err := a.PrepareSessionWithArgsAndOptions(baseSpec(), []string{"--approval-mode", "yolo"}, opts)
	if err != nil {
		t.Fatalf("PrepareSessionWithArgsAndOptions(L1 opt-in): %v", err)
	}
	_ = pL1.SafeCleanup()

	for _, tier := range []proto.IntegrationTier{proto.IntegrationAdapterL2, proto.IntegrationProbeL3} {
		s := baseSpec()
		s.RequestedTier = tier
		if _, err := a.PrepareSessionWithArgsAndOptions(s, []string{"--yolo"}, opts); !errors.Is(err, ErrInvalidLaunchArgs) {
			t.Errorf("opt-in yolo on tier %s = %v, want ErrInvalidLaunchArgs", tier, err)
		}
	}

	// ExtraEnv YOLO overrides rejected by default (including mixed `--yolo=false --yolo`).
	for _, badEnv := range []map[string]string{
		{"GEMINI_YOLO": "true"},
		{"GEMINI_CLI_YOLO": "1"},
		{"GEMINI_APPROVAL_MODE": "yolo"},
		{"GEMINI_CLI_APPROVAL_MODE": "YOLO"},
		{"GEMINI_FLAGS": "--yolo"},
		{"GEMINI_FLAGS": "--yolo=false --yolo"},
		{"GEMINI_FLAGS": "--approval-mode   yolo"},
		{"GEMINI_FLAGS": "--approval-mode=yolo"},
		{"GEMINI_FLAGS": "--approval-mode='yolo'"},
		{"GEMINI_FLAGS": `--approval-mode="yolo"`},
		{"GEMINI_FLAGS": "--approvalMode=yolo"},
		{"GEMINI_FLAGS": "--approvalMode yolo"},
		{"GEMINI_FLAGS": "--approvalMode='yolo'"},
		{"GEMINI_FLAGS": "--approval_mode=yolo"},
		{"GEMINI_FLAGS": `--approval_mode="yolo"`},
		{"GEMINI_FLAGS": "--approval_mode 'yolo'"},
		{"GEMINI_FLAGS": "--yolo='true'"},
		{"GEMINI_APPROVAL_MODE": "'yolo'"},
		{"GEMINI_YOLO": "'true'"},
		{"GEMINI_ARGS": "-y"},
		{"GEMINI_ARGS": "-sy"},
	} {
		s := baseSpec()
		s.ExtraEnv = badEnv
		if _, err := a.PrepareSession(s); !errors.Is(err, ErrInvalidSessionSpec) {
			t.Errorf("ExtraEnv %+v = %v, want ErrInvalidSessionSpec", badEnv, err)
		}
	}

	// Safe non-yolo env passes.
	sSafe := baseSpec()
	sSafe.ExtraEnv = map[string]string{
		"GEMINI_YOLO":          "false",
		"GEMINI_APPROVAL_MODE": "default",
		"GEMINI_FLAGS":         "--yolo=false --approval-mode=auto_edit",
	}
	pSafe, err := a.PrepareSession(sSafe)
	if err != nil {
		t.Fatalf("safe env rejected: %v", err)
	}
	_ = pSafe.SafeCleanup()
}

func TestTranslateInboundGoldenFixtures(t *testing.T) {
	fixedNow := time.UnixMilli(1796618700000)
	a, err := New(WithClock(func() time.Time { return fixedNow }))
	if err != nil {
		t.Fatal(err)
	}

	t.Run("before_tool_shell", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "before_tool_shell.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventApprovalRequested || ev.TurnState != proto.TurnStateWaitingApproval || ev.AgentKind != proto.AgentKindGemini {
			t.Errorf("unexpected event header: %+v", ev)
		}
		if ev.Approval == nil || ev.Approval.ToolName != "run_shell_command" || ev.Approval.ActionKind != "shell" {
			t.Fatalf("unexpected approval: %+v", ev.Approval)
		}
		if ev.Approval.PolicyTier != proto.PolicyTierBAsk || ev.Approval.RiskLevel != proto.RiskHigh {
			t.Errorf("tier/risk = (%q, %q), want (tier_b_ask, high)", ev.Approval.PolicyTier, ev.Approval.RiskLevel)
		}
		if ev.Approval.ExpiresAtUnixMs != fixedNow.UnixMilli()+proto.DefaultApprovalTTLMs {
			t.Errorf("expiresAt = %d, want %d", ev.Approval.ExpiresAtUnixMs, fixedNow.UnixMilli()+proto.DefaultApprovalTTLMs)
		}
		if !strings.HasPrefix(ev.Approval.ApprovalID, "apr-gemini-") {
			t.Errorf("generated approvalID = %q, want apr-gemini-*", ev.Approval.ApprovalID)
		}
	})

	t.Run("before_tool_observational_kind", func(t *testing.T) {
		beforeLen := a.replyCache.len()
		ev, err := a.TranslateInbound(readFixture(t, "before_tool_shell.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("TranslateInbound(InboundToolBefore): %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateToolRunning || ev.Approval != nil {
			t.Errorf("unexpected observational BeforeTool event: %+v", ev)
		}
		if a.replyCache.len() != beforeLen {
			t.Errorf("observational BeforeTool must not populate replyCache")
		}
	})

	t.Run("before_tool_write_file_no_source_leak", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "before_tool_write_file.json"), "")
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventApprovalRequested || ev.Approval.ToolName != "write_file" || ev.Approval.ActionKind != "edit" {
			t.Fatalf("unexpected write_file event: %+v", ev)
		}
		if ev.Approval.PolicyTier != proto.PolicyTierBAsk || ev.Approval.RiskLevel != proto.RiskMedium {
			t.Errorf("tier/risk = (%q, %q), want (tier_b_ask, medium)", ev.Approval.PolicyTier, ev.Approval.RiskLevel)
		}
		raw, _ := json.Marshal(ev)
		if bytes.Contains(raw, []byte("SECRET_BODY_MUST_NOT_LEAK")) || bytes.Contains(raw, []byte("top-secret-source-line")) {
			t.Errorf("raw source content leaked into canonical event: %s", string(raw))
		}
	})

	t.Run("before_tool_secret_redacted_and_tier_c", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "before_tool_secret.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Approval.ApprovalID != "call-secret-01" {
			t.Errorf("approvalId = %q, want call-secret-01", ev.Approval.ApprovalID)
		}
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate || ev.Approval.RiskLevel != proto.RiskCritical {
			t.Errorf("curl|sh tier/risk = (%q, %q), want (tier_c_escalate, critical)", ev.Approval.PolicyTier, ev.Approval.RiskLevel)
		}
		raw, _ := json.Marshal(ev)
		for _, leaked := range []string{"my-super-secret-jwt-token", "hunter2", "AIzaSyDummyGoogleApiKey1234567890abcd", "sk-live-abcdef1234567890"} {
			if bytes.Contains(raw, []byte(leaked)) {
				t.Errorf("secret %q leaked into event: %s", leaked, string(raw))
			}
		}
		if !strings.Contains(ev.Approval.CommandPreviewRedacted, "[REDACTED]") {
			t.Errorf("expected [REDACTED] in preview: %q", ev.Approval.CommandPreviewRedacted)
		}
	})

	t.Run("after_tool_no_llm_content_leak", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "after_tool.json"), agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Errorf("unexpected after_tool event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "RAW_FILE_BODY_MUST_NOT_LEAK") || strings.Contains(ev.SummaryRedacted, "sk-live-") {
			t.Errorf("llmContent leaked into summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("after_tool_error_redacted", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "after_tool_error.json"), agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnFailed || ev.TurnState != proto.TurnStateError {
			t.Errorf("unexpected after_tool_error event: %+v", ev)
		}
		for _, leaked := range []string{"super-secret-bearer-token", "AIzaSyDummyGoogleApiKey1234567890abcd"} {
			if strings.Contains(ev.SummaryRedacted, leaked) {
				t.Errorf("secret %q leaked in after_tool_error summary: %q", leaked, ev.SummaryRedacted)
			}
		}
		if !strings.Contains(ev.SummaryRedacted, "execution_failed") || !strings.Contains(ev.SummaryRedacted, "[REDACTED]") {
			t.Errorf("unexpected summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("notification_tool_permission_observability_only", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "notification_tool_permission.json"), agent.InboundNotification)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateWaitingApproval || ev.Approval != nil {
			t.Errorf("unexpected notification event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "ghp_1234567890abcdef1234567890abcdef") {
			t.Errorf("token leaked in notification summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("notification_edit_details_never_leaks_diff", func(t *testing.T) {
		raw := []byte(`{
			"session_id": "gem-sess-01",
			"hook_event_name": "Notification",
			"notification_type": "ToolPermission",
			"message": "Tool Edit file requires editing",
			"details": {
				"type": "edit",
				"title": "Edit main.go",
				"filePath": "/repo/main.go",
				"fileDiff": "-old\n+SUPER_SECRET_DIFF_LINE",
				"originalContent": "ORIG_SOURCE_SECRET",
				"newContent": "NEW_SOURCE_SECRET"
			}
		}`)
		ev, err := a.TranslateInbound(raw, agent.InboundNotification)
		if err != nil {
			t.Fatal(err)
		}
		for _, leaked := range []string{"SUPER_SECRET_DIFF_LINE", "ORIG_SOURCE_SECRET", "NEW_SOURCE_SECRET"} {
			if strings.Contains(ev.SummaryRedacted, leaked) {
				t.Errorf("edit diff/source %q leaked into notification summary: %q", leaked, ev.SummaryRedacted)
			}
		}
	})

	t.Run("before_agent_redacted", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "before_agent.json"), agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Errorf("unexpected before_agent event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "my-secret-pass") {
			t.Errorf("password leaked in before_agent summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("after_agent", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "after_agent.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateTurnDone {
			t.Errorf("unexpected after_agent event: %+v", ev)
		}
	})

	t.Run("session_start", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "session_start.json"), agent.InboundSessionStart)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventSessionStarted || ev.TurnState != proto.TurnStateIdle {
			t.Errorf("unexpected session_start event: %+v", ev)
		}
		if !strings.Contains(ev.SummaryRedacted, "startup") {
			t.Errorf("unexpected summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("session_end", func(t *testing.T) {
		ev, err := a.TranslateInbound(readFixture(t, "session_end.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateIdle {
			t.Errorf("unexpected session_end event: %+v", ev)
		}
		if !strings.Contains(ev.SummaryRedacted, "exit") {
			t.Errorf("unexpected summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("mcp_non_string_tool_input_accepted", func(t *testing.T) {
		raw := []byte(`{
			"session_id": "gem-sess-mcp",
			"cwd": "/repo",
			"hook_event_name": "BeforeTool",
			"tool_name": "mcp_linear_search",
			"tool_input": {
				"query": {"status": "open", "labels": ["bug"]},
				"path": 42,
				"url": ["https://example.com"]
			},
			"mcp_context": {"server_name": "linear"}
		}`)
		ev, err := a.TranslateInbound(raw, agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("non-string MCP tool_input failed: %v", err)
		}
		assertCanonicalEventOnly(t, ev)
		if ev.Approval.ActionKind != "mcp" || ev.Approval.PolicyTier != proto.PolicyTierBAsk || ev.Approval.RiskLevel != proto.RiskHigh {
			t.Errorf("unexpected MCP approval: %+v", ev.Approval)
		}
	})

	t.Run("malformed_fixtures_and_edges", func(t *testing.T) {
		for _, name := range []string{
			"malformed_invalid_json.json",
			"malformed_missing_session.json",
			"malformed_missing_tool.json",
			"malformed_unknown_event.json",
		} {
			if _, err := a.TranslateInbound(readFixture(t, name), ""); !errors.Is(err, ErrInvalidPayload) {
				t.Errorf("fixture %s: err=%v, want ErrInvalidPayload", name, err)
			}
		}
		// Empty, array, trailing token, oversized, invalid kind, mismatched kind, non-object tool_input/tool_response/details.
		badInputs := []struct {
			raw  []byte
			kind agent.InboundKind
		}{
			{[]byte(""), ""},
			{[]byte("[]"), ""},
			{[]byte(`{"session_id":"s","hook_event_name":"SessionStart"}{}`), ""},
			{bytes.Repeat([]byte(" "), maxInboundPayloadBytes+1), ""},
			{[]byte(`{"session_id":"s","hook_event_name":"SessionStart"}`), agent.InboundKind("bogus")},
			{[]byte(`{"session_id":"s","hook_event_name":"SessionStart"}`), agent.InboundApprovalRequest},
			{[]byte(`{"session_id":"s","hook_event_name":"BeforeTool","tool_name":"read_file"}`), agent.InboundTurnStop},
			{[]byte(`{"session_id":"s","hook_event_name":"BeforeTool","tool_name":"read_file","tool_input":[]}`), ""},
			{[]byte(`{"session_id":"s","hook_event_name":"AfterTool","tool_name":"read_file","tool_response":"bad"}`), ""},
			{[]byte(`{"session_id":"s","hook_event_name":"Notification","details":[1,2]}`), ""},
			{[]byte(`{"session_id":"bad id","hook_event_name":"SessionStart"}`), ""},
			{[]byte(`{"session_id":"s","hook_event_name":"BeforeTool","tool_name":"read_file","tool_use_id":"bad id"}`), ""},
		}
		for i, tc := range badInputs {
			if _, err := a.TranslateInbound(tc.raw, tc.kind); !errors.Is(err, ErrInvalidPayload) {
				t.Errorf("case %d: err=%v, want ErrInvalidPayload", i, err)
			}
		}
	})
}

func TestPolicyEnginePrecedenceMatrix(t *testing.T) {
	a, err := New()
	if err != nil {
		t.Fatal(err)
	}
	cwd := "/Users/dev/workspace/airtty"

	cases := []struct {
		name       string
		toolName   string
		toolInput  string
		wantTool   string
		wantAction string
		wantTier   proto.PolicyTier
		wantMinRsk proto.RiskLevel
		wantRule   string
	}{
		{
			name:       "read regular file is tier_a_auto",
			toolName:   "read_file",
			toolInput:  `{"file_path":"/Users/dev/workspace/airtty/README.md"}`,
			wantTool:   "read_file",
			wantAction: "read",
			wantTier:   proto.PolicyTierAAuto,
			wantMinRsk: proto.RiskLow,
		},
		{
			name:       "read .env promoted to tier_b_ask",
			toolName:   "read_file",
			toolInput:  `{"file_path":"/Users/dev/workspace/airtty/.env"}`,
			wantTool:   "read_file",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read ssh private key promoted to tier_b_ask",
			toolName:   "read_file",
			toolInput:  `{"file_path":"~/.ssh/id_rsa"}`,
			wantTool:   "read_file",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_many_files sneaking .env in second item promoted to tier_b_ask",
			toolName:   "read_many_files",
			toolInput:  `{"include":["README.md",".env"]}`,
			wantTool:   "read_many_files",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "list_directory on ~/.ssh promoted to tier_b_ask",
			toolName:   "list_directory",
			toolInput:  `{"dir_path":"~/.ssh"}`,
			wantTool:   "list_directory",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "legacy search_file_content targeting .env promoted to tier_b_ask",
			toolName:   "search_file_content",
			toolInput:  `{"pattern":"SECRET","dir_path":"/Users/dev/workspace/airtty","include_pattern":".env"}`,
			wantTool:   "grep_search",
			wantAction: "search",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "google_web_search is tier_b_ask network",
			toolName:   "google_web_search",
			toolInput:  `{"query":"golang netip loopback"}`,
			wantTool:   "google_web_search",
			wantAction: "network",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
		},
		{
			name:       "web_fetch is tier_b_ask network",
			toolName:   "web_fetch",
			toolInput:  `{"prompt":"Summarize https://example.com/docs"}`,
			wantTool:   "web_fetch",
			wantAction: "network",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
		},
		{
			name:       "replace inside workspace is tier_b_ask",
			toolName:   "replace",
			toolInput:  `{"file_path":"/Users/dev/workspace/airtty/main.go","old_string":"a","new_string":"b"}`,
			wantTool:   "replace",
			wantAction: "edit",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
		},
		{
			name:       "replace on .env escalated to tier_c_escalate",
			toolName:   "replace",
			toolInput:  `{"file_path":"/Users/dev/workspace/airtty/.env","old_string":"A=1","new_string":"A=2"}`,
			wantTool:   "replace",
			wantAction: "edit",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
			wantRule:   "builtin.tier_c.secret_path_write",
		},
		{
			name:       "replace outside workspace escalated to tier_c_escalate",
			toolName:   "replace",
			toolInput:  `{"file_path":"/etc/hosts","old_string":"a","new_string":"b"}`,
			wantTool:   "replace",
			wantAction: "edit",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskHigh,
			wantRule:   "builtin.tier_c.write_outside_workspace",
		},
		{
			name:       "write_file on .env escalated to tier_c_escalate",
			toolName:   "write_file",
			toolInput:  `{"file_path":"/Users/dev/workspace/airtty/.env.local","content":"K=V"}`,
			wantTool:   "write_file",
			wantAction: "edit",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
			wantRule:   "builtin.tier_c.secret_path_write",
		},
		{
			name:       "shell alias with rm -rf / escalated to tier_c_escalate",
			toolName:   "shell",
			toolInput:  `{"command":"rm -rf /"}`,
			wantTool:   "run_shell_command",
			wantAction: "shell",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
		},
		{
			name:       "run_shell_command sudo escalated to tier_c_escalate",
			toolName:   "run_shell_command",
			toolInput:  `{"command":"sudo apt-get update"}`,
			wantTool:   "run_shell_command",
			wantAction: "shell",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
		},
		{
			name:       "run_shell_command git push --force escalated to tier_c_escalate",
			toolName:   "run_shell_command",
			toolInput:  `{"command":"git push --force origin main"}`,
			wantTool:   "run_shell_command",
			wantAction: "shell",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
		},
		{
			name:       "run_shell_command command substitution escalated to tier_c_escalate",
			toolName:   "run_shell_command",
			toolInput:  `{"command":"echo $(cat /etc/passwd)"}`,
			wantTool:   "run_shell_command",
			wantAction: "shell",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
		},
		{
			name:       "read_mcp_resource clean file:// README is tier_a_auto",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:///Users/dev/workspace/airtty/README.md"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierAAuto,
			wantMinRsk: proto.RiskLow,
		},
		{
			name:       "read_mcp_resource file:// .env promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:///Users/dev/workspace/airtty/.env"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource opaque file:.env promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:.env"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource opaque file:.ssh/id_rsa promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:.ssh/id_rsa"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource percent-encoded opaque file:%2eenv promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:%2eenv"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource host-bearing file://.env promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file://.env"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource host-bearing file://.ssh/id_rsa promoted to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file://.ssh/id_rsa"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_mcp_resource invalid percent escape fails safe to tier_b_ask",
			toolName:   "read_mcp_resource",
			toolInput:  `{"uri":"file:%zz"}`,
			wantTool:   "read_mcp_resource",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "gemini.unverified_read_targets_ask",
		},
		{
			name:       "read_many_files non-array string include .env promoted to tier_b_ask",
			toolName:   "read_many_files",
			toolInput:  `{"include":".env"}`,
			wantTool:   "read_many_files",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "read_many_files non-array numeric include fails safe to tier_b_ask",
			toolName:   "read_many_files",
			toolInput:  `{"include":42}`,
			wantTool:   "read_many_files",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "gemini.unverified_read_targets_ask",
		},
		{
			name:       "read_many_files array with non-string element fails safe to tier_b_ask",
			toolName:   "read_many_files",
			toolInput:  `{"include":["README.md",123]}`,
			wantTool:   "read_many_files",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "gemini.unverified_read_targets_ask",
		},
		{
			name:       "read_many_files dual include and paths inspects both",
			toolName:   "read_many_files",
			toolInput:  `{"include":["README.md"],"paths":[".env"]}`,
			wantTool:   "read_many_files",
			wantAction: "read",
			wantTier:   proto.PolicyTierBAsk,
			wantMinRsk: proto.RiskMedium,
			wantRule:   "builtin.tier_b.secret_path_read",
		},
		{
			name:       "mcp tool with dangerous command escalated to tier_c_escalate",
			toolName:   "mcp_ops_exec",
			toolInput:  `{"command":"rm -rf /tmp/prod"}`,
			wantTool:   "mcp_ops_exec",
			wantAction: "mcp",
			wantTier:   proto.PolicyTierCEscalate,
			wantMinRsk: proto.RiskCritical,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw := fmt.Sprintf(`{"session_id":"sess-pol","cwd":%q,"hook_event_name":"BeforeTool","tool_name":%q,"tool_input":%s}`,
				cwd, tc.toolName, tc.toolInput)
			ev, err := a.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
			if err != nil {
				t.Fatalf("TranslateInbound: %v", err)
			}
			ap := ev.Approval
			if ap.ToolName != tc.wantTool {
				t.Errorf("toolName = %q, want %q", ap.ToolName, tc.wantTool)
			}
			if ap.ActionKind != tc.wantAction {
				t.Errorf("actionKind = %q, want %q", ap.ActionKind, tc.wantAction)
			}
			if ap.PolicyTier != tc.wantTier {
				t.Errorf("policyTier = %q, want %q (rule=%q)", ap.PolicyTier, tc.wantTier, ap.PolicyRuleID)
			}
			if ap.RiskLevel.Rank() < tc.wantMinRsk.Rank() {
				t.Errorf("riskLevel = %q, want >= %q", ap.RiskLevel, tc.wantMinRsk)
			}
			if tc.wantRule != "" && ap.PolicyRuleID != tc.wantRule {
				t.Errorf("policyRuleId = %q, want %q", ap.PolicyRuleID, tc.wantRule)
			}
		})
	}

	// read_many_files exceeding maxMultiFileCandidates fails safe to tier_b_ask.
	items := make([]string, maxMultiFileCandidates+5)
	for i := range items {
		items[i] = fmt.Sprintf("src/file_%d.go", i)
	}
	incJSON, _ := json.Marshal(items)
	rawMany := fmt.Sprintf(`{"session_id":"sess-pol","cwd":%q,"hook_event_name":"BeforeTool","tool_name":"read_many_files","tool_input":{"include":%s}}`,
		cwd, string(incJSON))
	evMany, err := a.TranslateInbound([]byte(rawMany), agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("read_many_files >limit: %v", err)
	}
	if evMany.Approval.PolicyTier != proto.PolicyTierBAsk {
		t.Errorf("truncated read_many_files policyTier = %q, want tier_b_ask", evMany.Approval.PolicyTier)
	}
}

func TestTranslateDecisionFailClosedMatrix(t *testing.T) {
	now := time.UnixMilli(1796618700000)
	var mu sync.Mutex
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		mu.Lock()
		now = now.Add(d)
		mu.Unlock()
	}

	a, err := New(WithClock(clock))
	if err != nil {
		t.Fatal(err)
	}

	newPending := func(sessID, callID, toolName, cmd string) proto.ApprovalEnvelope {
		t.Helper()
		raw := fmt.Sprintf(`{"session_id":%q,"cwd":"/repo","hook_event_name":"BeforeTool","tool_use_id":%q,"tool_name":%q,"tool_input":{"command":%q}}`,
			sessID, callID, toolName, cmd)
		ev, err := a.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("newPending: %v", err)
		}
		return *ev.Approval
	}

	// 1. Validation & mismatch errors fail closed with exit 2 and DO NOT consume active entry.
	env1 := newPending("sess-1", "apr-1", "run_shell_command", "npm install lodash")
	goodDec := proto.ApprovalDecision{
		ApprovalID:      env1.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		Reason:          "approved with key AIzaSyDummyGoogleApiKey1234567890abcd",
		DecidedAtUnixMs: clock().UnixMilli() + 1000,
	}

	badEnv := env1
	badEnv.SessionID = ""
	body, code, err := a.TranslateDecision(badEnv, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("invalid envelope: code=%d err=%v", code, err)
	}
	assertSingleLineDecisionJSON(t, body, DecisionDeny)

	wrongKind := env1
	wrongKind.AgentKind = proto.AgentKindClaude
	body, code, err = a.TranslateDecision(wrongKind, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("wrong agentKind: code=%d err=%v", code, err)
	}
	assertSingleLineDecisionJSON(t, body, DecisionDeny)

	badTool := env1
	badTool.ToolName = "bad\ntool"
	_, code, err = a.TranslateDecision(badTool, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("invalid toolName: code=%d err=%v", code, err)
	}

	badDec := goodDec
	badDec.Source = proto.DecisionTimeoutDeny // cannot allow
	_, code, err = a.TranslateDecision(env1, badDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("invalid decision: code=%d err=%v", code, err)
	}

	mismatchID := goodDec
	mismatchID.ApprovalID = "other-id"
	_, code, err = a.TranslateDecision(env1, mismatchID)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("approvalId mismatch: code=%d err=%v", code, err)
	}

	mismatchTool := env1
	mismatchTool.ToolName = "write_file"
	_, code, err = a.TranslateDecision(mismatchTool, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("toolName mismatch: code=%d err=%v", code, err)
	}

	crossSession := env1
	crossSession.SessionID = "sess-attacker"
	_, code, err = a.TranslateDecision(crossSession, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Errorf("cross-session access: code=%d err=%v", code, err)
	}

	// Legitimate pending entry must still be intact; alias "shell" matches normalized "run_shell_command".
	aliasEnv := env1
	aliasEnv.ToolName = "shell"
	body, code, err = a.TranslateDecision(aliasEnv, goodDec)
	if code != ExitAllowOrJSON || err != nil {
		t.Fatalf("valid allow failed after rejected calls: code=%d err=%v body=%s", code, err, string(body))
	}
	allowResp := assertSingleLineDecisionJSON(t, body, DecisionAllow)
	if strings.Contains(allowResp.Reason, "AIzaSyDummyGoogleApiKey1234567890abcd") || !strings.Contains(allowResp.Reason, "[REDACTED]") {
		t.Errorf("allow reason not redacted: %q", allowResp.Reason)
	}

	// Replay after consumption must fail closed with exit 2 + ErrMissingApprovalContext.
	body, code, err = a.TranslateDecision(env1, goodDec)
	if code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Errorf("replay allow: code=%d err=%v", code, err)
	}
	assertSingleLineDecisionJSON(t, body, DecisionDeny)

	// 2. Explicit deny & timeout deny return exit 2 + err == nil on valid cache hit, with reason redacted.
	envDeny := newPending("sess-1", "apr-deny", "run_shell_command", "npm publish")
	body, code, err = a.TranslateDecision(envDeny, proto.ApprovalDecision{
		ApprovalID:      envDeny.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionUserMac,
		Reason:          "nope password=hunter2",
		DecidedAtUnixMs: clock().UnixMilli() + 500,
	})
	if code != ExitBlockDeny || err != nil {
		t.Fatalf("explicit deny: code=%d err=%v", code, err)
	}
	denyResp := assertSingleLineDecisionJSON(t, body, DecisionDeny)
	if strings.Contains(denyResp.Reason, "hunter2") {
		t.Errorf("deny reason leaked secret: %q", denyResp.Reason)
	}
	if bytes.Contains(body, []byte(`"continue":false`)) {
		t.Errorf("tool deny must not kill entire agent loop with continue:false: %s", string(body))
	}

	envTimeout := newPending("sess-1", "apr-to", "run_shell_command", "npm install x")
	body, code, err = a.TranslateDecision(envTimeout, proto.ApprovalDecision{
		ApprovalID:      envTimeout.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionTimeoutDeny,
		DecidedAtUnixMs: clock().UnixMilli() + 500,
	})
	if code != ExitBlockDeny || err != nil {
		t.Fatalf("timeout deny: code=%d err=%v", code, err)
	}
	toResp := assertSingleLineDecisionJSON(t, body, DecisionDeny)
	if !strings.Contains(strings.ToLower(toResp.Reason), "timed out") {
		t.Errorf("timeout deny reason = %q", toResp.Reason)
	}

	// Cache miss on deny also returns exit 2 + ErrMissingApprovalContext.
	_, code, err = a.TranslateDecision(envTimeout, proto.ApprovalDecision{
		ApprovalID:      envTimeout.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().UnixMilli() + 600,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Errorf("cache-miss deny: code=%d err=%v", code, err)
	}

	// 3. Terminal non-approved status cannot allow.
	envTerm := newPending("sess-1", "apr-term", "run_shell_command", "npm install y")
	for _, st := range []proto.ApprovalStatus{proto.ApprovalDenied, proto.ApprovalExpired, proto.ApprovalSuperseded} {
		e := envTerm
		e.Status = st
		if st != proto.ApprovalSuperseded {
			e.DecisionSource = proto.DecisionUserMac
		}
		_, code, err = a.TranslateDecision(e, proto.ApprovalDecision{
			ApprovalID:      e.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: clock().UnixMilli() + 100,
		})
		if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
			t.Errorf("terminal status %q allow: code=%d err=%v", st, code, err)
		}
	}

	// 4. Tier C rejects auto_policy & auto_approved (even if caller downgrades envelope.PolicyTier!).
	envTierC := newPending("sess-1", "apr-tierc", "run_shell_command", "rm -rf /")
	if envTierC.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected tier_c_escalate, got %q", envTierC.PolicyTier)
	}
	_, code, err = a.TranslateDecision(envTierC, proto.ApprovalDecision{
		ApprovalID:      envTierC.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionAutoPolicy,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("Tier C auto_policy: code=%d err=%v", code, err)
	}
	downgraded := envTierC
	downgraded.PolicyTier = proto.PolicyTierBAsk
	_, code, err = a.TranslateDecision(downgraded, proto.ApprovalDecision{
		ApprovalID:      downgraded.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionAutoPolicy,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("Tier C downgraded-envelope auto_policy: code=%d err=%v", code, err)
	}
	autoSt := envTierC
	autoSt.Status = proto.ApprovalAutoApproved
	autoSt.DecisionSource = proto.DecisionAutoPolicy
	_, code, err = a.TranslateDecision(autoSt, proto.ApprovalDecision{
		ApprovalID:      autoSt.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("Tier C ApprovalAutoApproved status: code=%d err=%v", code, err)
	}
	// Explicit human allow on Tier C succeeds.
	body, code, err = a.TranslateDecision(envTierC, proto.ApprovalDecision{
		ApprovalID:      envTierC.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitAllowOrJSON || err != nil {
		t.Fatalf("Tier C human allow failed: code=%d err=%v body=%s", code, err, string(body))
	}

	// 5. Expiry checks: DecidedAtUnixMs >= ExpiresAtUnixMs AND wall-clock now >= ExpiresAtUnixMs
	// AND tampered extended envelope.ExpiresAtUnixMs.
	envExp := newPending("sess-1", "apr-exp", "run_shell_command", "npm install z")
	_, code, err = a.TranslateDecision(envExp, proto.ApprovalDecision{
		ApprovalID:      envExp.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: envExp.ExpiresAtUnixMs, // exact boundary == expired
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("DecidedAt == ExpiresAt: code=%d err=%v", code, err)
	}
	advance(time.Duration(proto.DefaultApprovalTTLMs) * time.Millisecond)
	_, code, err = a.TranslateDecision(envExp, proto.ApprovalDecision{
		ApprovalID:      envExp.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: envExp.ExpiresAtUnixMs - 1,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("wall-clock expired pending envelope: code=%d err=%v", code, err)
	}
	tampered := envExp
	tampered.ExpiresAtUnixMs += 600000
	_, code, err = a.TranslateDecision(tampered, proto.ApprovalDecision{
		ApprovalID:      tampered.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: envExp.ExpiresAtUnixMs - 1,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrInvalidDecision) {
		t.Errorf("tampered extended expiresAt: code=%d err=%v", code, err)
	}
}

func TestReplyCacheBoundsTTLDuplicatesAndRace(t *testing.T) {
	now := time.UnixMilli(1796618700000)
	var mu sync.Mutex
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		mu.Lock()
		now = now.Add(d)
		mu.Unlock()
	}

	a, err := New(WithClock(clock), WithCacheLimits(3, 10*time.Minute), WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatal(err)
	}

	mk := func(sess, id, tool string) (*proto.AgentEvent, error) {
		raw := fmt.Sprintf(`{"session_id":%q,"cwd":"/repo","hook_event_name":"BeforeTool","tool_use_id":%q,"tool_name":%q,"tool_input":{"command":"npm ci"}}`,
			sess, id, tool)
		return a.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
	}

	// Duplicate active (sessionID, approvalID) rejected without overwriting.
	if _, err := mk("sess-a", "dup-1", "run_shell_command"); err != nil {
		t.Fatal(err)
	}
	if _, err := mk("sess-a", "dup-1", "write_file"); !errors.Is(err, ErrInvalidPayload) {
		t.Fatalf("duplicate active id err=%v, want ErrInvalidPayload", err)
	}
	// Same approvalID in a different session succeeds independently.
	if _, err := mk("sess-b", "dup-1", "write_file"); err != nil {
		t.Fatalf("same id different session failed: %v", err)
	}

	// LRU eviction when exceeding maxEntries == 3.
	if _, err := mk("sess-c", "id-3", "run_shell_command"); err != nil {
		t.Fatal(err)
	}
	ev4, err := mk("sess-d", "id-4", "run_shell_command")
	if err != nil {
		t.Fatal(err)
	}
	if a.replyCache.len() != 3 {
		t.Errorf("cache len = %d, want 3", a.replyCache.len())
	}
	// Oldest (sess-a, dup-1) evicted -> fails closed.
	_, code, err := a.TranslateDecision(proto.ApprovalEnvelope{
		ApprovalID:      "dup-1",
		SessionID:       "sess-a",
		AgentKind:       proto.AgentKindGemini,
		ToolName:        "run_shell_command",
		RiskLevel:       proto.RiskHigh,
		PolicyTier:      proto.PolicyTierBAsk,
		Status:          proto.ApprovalPending,
		CreatedAtUnixMs: clock().UnixMilli(),
		ExpiresAtUnixMs: clock().UnixMilli() + proto.DefaultApprovalTTLMs,
	}, proto.ApprovalDecision{
		ApprovalID:      "dup-1",
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitBlockDeny || !errors.Is(err, ErrMissingApprovalContext) {
		t.Errorf("evicted entry: code=%d err=%v", code, err)
	}
	// Newest (sess-d, id-4) still active.
	_, code, err = a.TranslateDecision(*ev4.Approval, proto.ApprovalDecision{
		ApprovalID:      ev4.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().UnixMilli() + 100,
	})
	if code != ExitAllowOrJSON || err != nil {
		t.Errorf("newest entry failed: code=%d err=%v", code, err)
	}

	// TTL expiry clears cache and permits ID reuse.
	advance(11 * time.Minute)
	if a.replyCache.len() != 0 {
		t.Errorf("cache len after TTL = %d, want 0", a.replyCache.len())
	}
	if _, err := mk("sess-b", "dup-1", "run_shell_command"); err != nil {
		t.Fatalf("reuse after TTL expiry failed: %v", err)
	}

	// Race stress test across concurrent goroutines (0 TCP binds).
	raceAdapter, err := New(WithCacheLimits(64, time.Minute), WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for g := 0; g < 16; g++ {
		wg.Add(1)
		go func(gid int) {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				sid := fmt.Sprintf("race-sess-%d", gid)
				cid := fmt.Sprintf("call-%d-%d", gid, i)
				raw := fmt.Sprintf(`{"session_id":%q,"cwd":"/repo","hook_event_name":"BeforeTool","tool_use_id":%q,"tool_name":"run_shell_command","tool_input":{"command":"npm test"}}`, sid, cid)
				ev, err := raceAdapter.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
				if err == nil && ev.Approval != nil {
					_, _, _ = raceAdapter.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
						ApprovalID:      ev.Approval.ApprovalID,
						Allow:           i%2 == 0,
						Source:          proto.DecisionUserMobile,
						DecidedAtUnixMs: ev.Approval.CreatedAtUnixMs + 1,
					})
				}
				if i%5 == 0 {
					s := baseSpec()
					s.SessionID = sid
					if p, pErr := raceAdapter.PrepareSession(s); pErr == nil {
						_ = p.SafeCleanup()
					}
				}
			}
		}(g)
	}
	wg.Wait()
}
