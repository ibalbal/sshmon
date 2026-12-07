package claude

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/agent"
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
	return "", errors.New("not found on PATH")
}

func (s stubRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	return []byte(s.stdout[name]), []byte(s.stderr[name]), s.errs[name]
}

func mustReadFixture(t *testing.T, name string) []byte {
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

func TestManifestValidationAndDefensiveCopy(t *testing.T) {
	a, err := New()
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	m := a.Manifest()
	if err := m.Validate(); err != nil {
		t.Fatalf("Manifest().Validate() failed: %v", err)
	}
	if m.ID != "claude" {
		t.Errorf("ID = %q, want claude", m.ID)
	}
	if m.CanonicalAgentKind() != proto.AgentKindClaude {
		t.Errorf("CanonicalAgentKind = %q, want claude", m.CanonicalAgentKind())
	}
	if m.BinaryName != "claude" {
		t.Errorf("BinaryName = %q, want claude", m.BinaryName)
	}
	if m.TransportMode != agent.TransportHTTPHook {
		t.Errorf("TransportMode = %q, want http_hook", m.TransportMode)
	}
	if m.TimeoutUnit != agent.TimeoutUnitSeconds {
		t.Errorf("TimeoutUnit = %q, want s", m.TimeoutUnit)
	}
	if m.DefaultTimeoutSec != 600 || m.TimeoutCeilingSec != 600 {
		t.Errorf("timeouts = (%d, %d), want (600, 600)", m.DefaultTimeoutSec, m.TimeoutCeilingSec)
	}
	if m.IsolationMethod != "cli_settings_tmpfile" {
		t.Errorf("IsolationMethod = %q, want cli_settings_tmpfile", m.IsolationMethod)
	}
	if !reflect.DeepEqual(m.ProbeArgs, []string{"--version"}) {
		t.Errorf("ProbeArgs = %v, want [--version]", m.ProbeArgs)
	}
	if !m.Capabilities.BlockingApproval || !m.Capabilities.ReadOnlyEvents {
		t.Errorf("expected blockingApproval and readOnlyEvents true, got %+v", m.Capabilities)
	}
	if m.Capabilities.FailModeOnTimeout != "fail_open" {
		t.Errorf("FailModeOnTimeout = %q, want fail_open", m.Capabilities.FailModeOnTimeout)
	}
	if len(m.DefaultRiskRules) == 0 {
		t.Fatal("expected non-empty defaultRiskRules")
	}

	if got := m.FormatTimeout(0); got != 600 {
		t.Errorf("FormatTimeout(0) = %d, want 600", got)
	}
	if got := m.FormatTimeout(120); got != 120 {
		t.Errorf("FormatTimeout(120) = %d, want 120", got)
	}
	if got := m.FormatTimeout(9999); got != 600 {
		t.Errorf("FormatTimeout(9999) = %d, want 600", got)
	}

	// Mutating returned manifest slices must not mutate internal manifest.
	m.ProbeArgs[0] = "--tampered"
	m.DefaultRiskRules[0].RuleID = "tampered"
	fresh := a.Manifest()
	if fresh.ProbeArgs[0] != "--version" {
		t.Fatalf("internal ProbeArgs mutated: %v", fresh.ProbeArgs)
	}
	if fresh.DefaultRiskRules[0].RuleID == "tampered" {
		t.Fatal("internal DefaultRiskRules mutated")
	}

	reg := agent.NewRegistry()
	if err := reg.Register(a); err != nil {
		t.Fatalf("Registry.Register failed: %v", err)
	}
	if got, ok := reg.Get("claude"); !ok || got.Manifest().ID != "claude" {
		t.Fatal("Registry.Get(claude) failed")
	}
}

func TestProbeSemver(t *testing.T) {
	a, err := New()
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
		wantTier  proto.IntegrationTier
	}{
		{
			name: "local 2.1.337 meets minVersion -> L1",
			runner: stubRunner{
				paths:  map[string]string{"claude": "/Users/y/.nvm/versions/node/v22.12.0/bin/claude"},
				stdout: map[string]string{"/Users/y/.nvm/versions/node/v22.12.0/bin/claude": "2.1.337 (Claude Code)\n"},
			},
			installed: true,
			version:   "2.1.337",
			meetsMin:  true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name: "exact minVersion 2.1.0 -> L1",
			runner: stubRunner{
				paths:  map[string]string{"claude": "/usr/local/bin/claude"},
				stdout: map[string]string{"/usr/local/bin/claude": "claude v2.1.0"},
			},
			installed: true,
			version:   "2.1.0",
			meetsMin:  true,
			wantTier:  proto.IntegrationAdapterL1,
		},
		{
			name: "prerelease below 2.1.0 -> L2 readonly",
			runner: stubRunner{
				paths:  map[string]string{"claude": "/usr/local/bin/claude"},
				stdout: map[string]string{"/usr/local/bin/claude": "2.1.0-beta.1 (Claude Code)"},
			},
			installed: true,
			version:   "2.1.0-beta.1",
			meetsMin:  false,
			wantTier:  proto.IntegrationAdapterL2,
		},
		{
			name: "old 2.0.99 -> L2 readonly",
			runner: stubRunner{
				paths:  map[string]string{"claude": "/usr/local/bin/claude"},
				stdout: map[string]string{"/usr/local/bin/claude": "2.0.99 (Claude Code)"},
			},
			installed: true,
			version:   "2.0.99",
			meetsMin:  false,
			wantTier:  proto.IntegrationAdapterL2,
		},
		{
			name: "unparseable version -> L2 readonly",
			runner: stubRunner{
				paths:  map[string]string{"claude": "/usr/local/bin/claude"},
				stdout: map[string]string{"/usr/local/bin/claude": "custom-dev-build"},
			},
			installed: true,
			version:   "",
			meetsMin:  false,
			wantTier:  proto.IntegrationAdapterL2,
		},
		{
			name:      "missing binary -> L3 screen probe",
			runner:    stubRunner{},
			installed: false,
			version:   "",
			meetsMin:  false,
			wantTier:  proto.IntegrationProbeL3,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := a.Probe(ctx, tc.runner)
			if res.Installed != tc.installed {
				t.Errorf("Installed = %v, want %v", res.Installed, tc.installed)
			}
			if res.Version != tc.version {
				t.Errorf("Version = %q, want %q", res.Version, tc.version)
			}
			if res.MeetsMinVersion != tc.meetsMin {
				t.Errorf("MeetsMinVersion = %v, want %v", res.MeetsMinVersion, tc.meetsMin)
			}
			if res.SelectedTier != tc.wantTier {
				t.Errorf("SelectedTier = %q (%s), want %q", res.SelectedTier, res.Reason, tc.wantTier)
			}
		})
	}
}

func TestPrepareSessionHTTPHookIsolation(t *testing.T) {
	tmpBase := t.TempDir()
	fakeRepo := t.TempDir()
	claudeDir := filepath.Join(fakeRepo, ".claude")
	if err := os.MkdirAll(claudeDir, 0o755); err != nil {
		t.Fatalf("mkdir .claude: %v", err)
	}
	existingLocalSettings := filepath.Join(claudeDir, "settings.local.json")
	originalContent := []byte("{\"permissions\":{\"allow\":[\"Read\"]}}\n")
	if err := os.WriteFile(existingLocalSettings, originalContent, 0o644); err != nil {
		t.Fatalf("write settings.local.json: %v", err)
	}

	a, err := New(WithTempDir(tmpBase))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	const secretToken = "hook-tok-super-secret-value-123456"
	patch, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:          "sess-42",
		WorkspaceID:        "ws-airtty",
		NodeID:             "node-mac",
		WorkDir:            fakeRepo,
		BrokerEndpoint:     "http://127.0.0.1:41900/",
		HookToken:          secretToken,
		ApprovalTimeoutSec: 300,
		ExtraEnv: map[string]string{
			"CUSTOM_FLAG": "1",
			EnvHookToken:  "attacker-spoofed-token",
		},
	})
	if err != nil {
		t.Fatalf("PrepareSession failed: %v", err)
	}
	defer func() { _ = patch.SafeCleanup() }()

	// N10 hard check: zero proxy mutation.
	if err := patch.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation failed: %v", err)
	}
	if patch.Tier != proto.IntegrationAdapterL1 {
		t.Errorf("Tier = %q, want adapter_l1", patch.Tier)
	}
	if len(patch.PreArgs) != 2 || patch.PreArgs[0] != "--settings" {
		t.Fatalf("PreArgs = %v, want [--settings <path>]", patch.PreArgs)
	}
	settingsPath := patch.PreArgs[1]
	if !strings.HasPrefix(settingsPath, tmpBase) {
		t.Fatalf("settingsPath %q not inside isolated temp base %q", settingsPath, tmpBase)
	}
	if strings.HasPrefix(settingsPath, fakeRepo) {
		t.Fatalf("settingsPath %q must not be written inside repo %q", settingsPath, fakeRepo)
	}

	// File permission 0600 and private parent dir 0700.
	fi, err := os.Stat(settingsPath)
	if err != nil {
		t.Fatalf("stat settings file: %v", err)
	}
	if got := fi.Mode().Perm(); got != 0o600 {
		t.Errorf("settings file perm = %04o, want 0600", got)
	}
	dirInfo, err := os.Stat(filepath.Dir(settingsPath))
	if err != nil {
		t.Fatalf("stat settings dir: %v", err)
	}
	if got := dirInfo.Mode().Perm(); got != 0o700 {
		t.Errorf("settings dir perm = %04o, want 0700", got)
	}

	// Secret token must NEVER be persisted literally in the temp JSON file.
	rawSettings, err := os.ReadFile(settingsPath)
	if err != nil {
		t.Fatalf("read settings file: %v", err)
	}
	if strings.Contains(string(rawSettings), secretToken) {
		t.Fatal("temp settings JSON must not contain literal HookToken")
	}

	// Parse official Claude Code hooks JSON structure.
	var doc claudeSettingsFile
	if err := json.Unmarshal(rawSettings, &doc); err != nil {
		t.Fatalf("unmarshal settings JSON: %v", err)
	}
	wantHooks := map[string]struct {
		url     string
		matcher string
		timeout int
	}{
		"PermissionRequest": {url: "http://127.0.0.1:41900" + HookPathPermissionRequest, matcher: "*", timeout: 300},
		"PreToolUse":        {url: "http://127.0.0.1:41900" + HookPathPreToolUse, matcher: "*", timeout: 300},
		"PostToolUse":       {url: "http://127.0.0.1:41900" + HookPathPostToolUse, matcher: "*", timeout: 10},
		"Notification":      {url: "http://127.0.0.1:41900" + HookPathNotification, matcher: "", timeout: 10},
		"Stop":              {url: "http://127.0.0.1:41900" + HookPathStop, matcher: "", timeout: 10},
		"UserPromptSubmit":  {url: "http://127.0.0.1:41900" + HookPathUserPromptSubmit, matcher: "", timeout: 10},
	}
	if len(doc.Hooks) != len(wantHooks) {
		t.Fatalf("hooks count = %d, want %d (%v)", len(doc.Hooks), len(wantHooks), doc.Hooks)
	}
	for event, want := range wantHooks {
		groups := doc.Hooks[event]
		if len(groups) != 1 || len(groups[0].Hooks) != 1 {
			t.Fatalf("hook %s groups malformed: %+v", event, groups)
		}
		if groups[0].Matcher != want.matcher {
			t.Errorf("hook %s matcher = %q, want %q", event, groups[0].Matcher, want.matcher)
		}
		h := groups[0].Hooks[0]
		if h.Type != "http" {
			t.Errorf("hook %s type = %q, want http", event, h.Type)
		}
		if h.URL != want.url {
			t.Errorf("hook %s url = %q, want %q", event, h.URL, want.url)
		}
		if h.Timeout != want.timeout {
			t.Errorf("hook %s timeout = %d, want %d", event, h.Timeout, want.timeout)
		}
		if h.Headers["Authorization"] != "Bearer $AIRTTY_HOOK_TOKEN" {
			t.Errorf("hook %s Authorization header = %q", event, h.Headers["Authorization"])
		}
		if h.Headers["X-AirTTY-Session-ID"] != "$AIRTTY_SESSION_ID" {
			t.Errorf("hook %s X-AirTTY-Session-ID header = %q", event, h.Headers["X-AirTTY-Session-ID"])
		}
		if !reflect.DeepEqual(h.AllowedEnvVars, []string{EnvHookToken, EnvSessionID}) {
			t.Errorf("hook %s allowedEnvVars = %v", event, h.AllowedEnvVars)
		}
	}

	// Verify env vars and anti-spoofing precedence over ExtraEnv.
	if patch.Env[EnvHookToken] != secretToken {
		t.Errorf("AIRTTY_HOOK_TOKEN = %q, want %q", patch.Env[EnvHookToken], secretToken)
	}
	if patch.Env[EnvSessionID] != "sess-42" || patch.Env[EnvWorkspaceID] != "ws-airtty" ||
		patch.Env[EnvWorkspaceRoot] != fakeRepo || patch.Env[EnvNodeID] != "node-mac" ||
		patch.Env[EnvAgentAdapter] != "claude" || patch.Env[EnvBrokerEndpoint] != "http://127.0.0.1:41900" {
		t.Errorf("unexpected AirTTY env map: %+v", patch.Env)
	}
	if patch.Env["CUSTOM_FLAG"] != "1" {
		t.Errorf("expected ExtraEnv CUSTOM_FLAG preserved")
	}

	// Repository files completely untouched.
	afterRepoContent, err := os.ReadFile(existingLocalSettings)
	if err != nil {
		t.Fatalf("read repo settings.local.json: %v", err)
	}
	if !bytes.Equal(afterRepoContent, originalContent) {
		t.Fatal("repo .claude/settings.local.json was modified")
	}
	entries, err := os.ReadDir(claudeDir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("unexpected repo .claude entries: %v (err=%v)", entries, err)
	}

	// Idempotent cleanup removes temp file and directory.
	dirPath := filepath.Dir(settingsPath)
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("first SafeCleanup failed: %v", err)
	}
	if _, err := os.Stat(settingsPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected settings file removed, stat err = %v", err)
	}
	if _, err := os.Stat(dirPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected settings dir removed, stat err = %v", err)
	}
	if err := patch.SafeCleanup(); err != nil {
		t.Fatalf("second SafeCleanup should be idempotent, got: %v", err)
	}
}

func TestPrepareSessionCommandBridgeFallbackAndTiers(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	bridge := "/opt/Air TTY/o'tool/airtty-hook-bridge"
	patch, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:          "sess-bridge",
		BrokerEndpoint:     "http://[::1]:41900",
		HookToken:          "tok-bridge",
		HookBridgePath:     bridge,
		ApprovalTimeoutSec: 900, // clamped to manifest ceiling 600
	})
	if err != nil {
		t.Fatalf("PrepareSession(command bridge) failed: %v", err)
	}
	defer func() { _ = patch.SafeCleanup() }()

	if err := patch.ValidateNoProxyMutation(); err != nil {
		t.Fatalf("ValidateNoProxyMutation failed: %v", err)
	}
	raw, err := os.ReadFile(patch.PreArgs[1])
	if err != nil {
		t.Fatalf("read settings: %v", err)
	}
	var doc claudeSettingsFile
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}

	perm := doc.Hooks["PermissionRequest"][0].Hooks[0]
	if perm.Type != "command" {
		t.Fatalf("PermissionRequest type = %q, want command", perm.Type)
	}
	if perm.Timeout != 600 {
		t.Errorf("PermissionRequest timeout = %d, want clamped 600", perm.Timeout)
	}
	wantQuoted := "'/opt/Air TTY/o'\\''tool/airtty-hook-bridge'"
	if !strings.HasPrefix(perm.Command, wantQuoted) {
		t.Errorf("command not safely single-quoted: %s", perm.Command)
	}
	if !strings.Contains(perm.Command, "--cli claude --event approval.requested") ||
		!strings.Contains(perm.Command, "--endpoint 'http://[::1]:41900'") ||
		!strings.Contains(perm.Command, "--token-env AIRTTY_HOOK_TOKEN") ||
		!strings.Contains(perm.Command, "--timeout 600s") {
		t.Errorf("unexpected PermissionRequest bridge command: %s", perm.Command)
	}

	stop := doc.Hooks["Stop"][0].Hooks[0]
	if stop.Type != "command" || stop.Timeout != 10 || !strings.Contains(stop.Command, "--event turn.completed") {
		t.Errorf("unexpected Stop bridge hook: %+v", stop)
	}
	pre := doc.Hooks["PreToolUse"][0].Hooks[0]
	if pre.Type != "command" || pre.Timeout != 10 || !strings.Contains(pre.Command, "--event turn.working") {
		t.Errorf("unexpected PreToolUse bridge hook: %+v", pre)
	}

	// L2 read-only tier omits blocking PermissionRequest and PreToolUse.
	l2Patch, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:      "sess-l2",
		BrokerEndpoint: "http://localhost:41900",
		HookToken:      "tok-l2",
		RequestedTier:  proto.IntegrationAdapterL2,
	})
	if err != nil {
		t.Fatalf("PrepareSession(L2) failed: %v", err)
	}
	defer func() { _ = l2Patch.SafeCleanup() }()

	l2Raw, _ := os.ReadFile(l2Patch.PreArgs[1])
	var l2Doc claudeSettingsFile
	if err := json.Unmarshal(l2Raw, &l2Doc); err != nil {
		t.Fatalf("unmarshal L2 settings: %v", err)
	}
	if _, exists := l2Doc.Hooks["PermissionRequest"]; exists {
		t.Error("L2 readonly settings must not include PermissionRequest")
	}
	if _, exists := l2Doc.Hooks["PreToolUse"]; exists {
		t.Error("L2 readonly settings must not include PreToolUse")
	}
	for _, ev := range []string{"PostToolUse", "Notification", "Stop", "UserPromptSubmit"} {
		if _, exists := l2Doc.Hooks[ev]; !exists {
			t.Errorf("L2 readonly settings missing %s", ev)
		}
	}

	// L3 screen probe creates no temp files or args.
	l3Patch, err := a.PrepareSession(agent.SessionLaunchSpec{
		SessionID:     "sess-l3",
		RequestedTier: proto.IntegrationProbeL3,
	})
	if err != nil {
		t.Fatalf("PrepareSession(L3) failed: %v", err)
	}
	if len(l3Patch.PreArgs) != 0 || len(l3Patch.TempPaths) != 0 || l3Patch.Tier != proto.IntegrationProbeL3 {
		t.Errorf("unexpected L3 patch: %+v", l3Patch)
	}
}

func TestPrepareSessionValidationAndProxyGuard(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	badSpecs := []struct {
		name string
		spec agent.SessionLaunchSpec
	}{
		{
			name: "missing sessionId",
			spec: agent.SessionLaunchSpec{BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t"},
		},
		{
			name: "sessionId with newline",
			spec: agent.SessionLaunchSpec{SessionID: "s\nb", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t"},
		},
		{
			name: "missing brokerEndpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", HookToken: "t"},
		},
		{
			name: "non-loopback host",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "https://evil.example.com", HookToken: "t"},
		},
		{
			name: "non-loopback IP",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://10.0.0.2:41900", HookToken: "t"},
		},
		{
			name: "userinfo in endpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://user:pass@127.0.0.1:41900", HookToken: "t"},
		},
		{
			name: "query string in endpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900?x=1", HookToken: "t"},
		},
		{
			name: "bare question mark ForceQuery in endpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900?", HookToken: "t"},
		},
		{
			name: "bare hash fragment in endpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900#", HookToken: "t"},
		},
		{
			name: "fragment in endpoint",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900#frag", HookToken: "t"},
		},
		{
			name: "empty trailing port ipv4",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:", HookToken: "t"},
		},
		{
			name: "empty trailing port ipv6",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://[::1]:", HookToken: "t"},
		},
		{
			name: "port zero",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:0", HookToken: "t"},
		},
		{
			name: "port above 65535",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:65536", HookToken: "t"},
		},
		{
			name: "missing hookToken",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900"},
		},
		{
			name: "hookToken newline",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "a\nb"},
		},
		{
			name: "hookToken whitespace",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "tok with space"},
		},
		{
			name: "invalid tier",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", RequestedTier: "bad"},
		},
		{
			name: "extraEnv HTTP_PROXY rejected",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", ExtraEnv: map[string]string{"HTTP_PROXY": "http://127.0.0.1:7890"}},
		},
		{
			name: "extraEnv https_proxy rejected",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", ExtraEnv: map[string]string{"https_proxy": ""}},
		},
		{
			name: "extraEnv ALL_PROXY rejected",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", ExtraEnv: map[string]string{"ALL_PROXY": "socks5://127.0.0.1:1080"}},
		},
		{
			name: "extraEnv NO_PROXY rejected",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", ExtraEnv: map[string]string{"NO_PROXY": "127.0.0.1"}},
		},
		{
			name: "bridge path with newline",
			spec: agent.SessionLaunchSpec{SessionID: "s1", BrokerEndpoint: "http://127.0.0.1:41900", HookToken: "t", HookBridgePath: "/bin/sh\nevil"},
		},
	}

	for _, tc := range badSpecs {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := a.PrepareSession(tc.spec); err == nil {
				t.Fatalf("expected error for %s", tc.name)
			}
		})
	}

	// Cleanup refuses symlink directory targets.
	root := t.TempDir()
	victimDir := filepath.Join(root, "victim")
	if err := os.Mkdir(victimDir, 0o700); err != nil {
		t.Fatal(err)
	}
	victimFile := filepath.Join(victimDir, "settings.json")
	if err := os.WriteFile(victimFile, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(root, "link")
	if err := os.Symlink(victimDir, linkPath); err != nil {
		t.Fatal(err)
	}
	if err := removeIsolatedTempSettings(linkPath, filepath.Join(linkPath, "settings.json")); err == nil {
		t.Fatal("expected symlink dir cleanup refusal")
	}
	if _, err := os.Stat(victimFile); err != nil {
		t.Fatalf("victim file should still exist: %v", err)
	}
}

func assertNoVendorFields(t *testing.T, ev *proto.AgentEvent) {
	t.Helper()
	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal AgentEvent: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("unmarshal AgentEvent map: %v", err)
	}
	forbidden := []string{
		"updatedInput",
		"hook_event_name",
		"hookEventName",
		"permission_suggestions",
		"transcript_path",
		"tool_use_id",
		"tool_input",
		"tool_response",
		"old_string",
		"new_string",
		"allowedPrompts",
		"launchSwarm",
		"stop_hook_active",
		"notification_type",
		"permission_mode",
	}
	rawStr := string(raw)
	for _, field := range forbidden {
		if strings.Contains(rawStr, `"`+field+`"`) {
			t.Errorf("canonical AgentEvent leaked vendor field %q: %s", field, rawStr)
		}
	}
}

func TestTranslateInboundGoldenFixtures(t *testing.T) {
	ts := time.Date(2026, 12, 7, 3, 15, 0, 0, time.UTC)
	a, err := New(WithClock(fixedClock(ts)))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	t.Run("permission_request_bash", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "permission_request_bash.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventApprovalRequested || ev.TurnState != proto.TurnStateWaitingApproval {
			t.Fatalf("got (%q, %q), want (approval.requested, waiting_approval)", ev.Kind, ev.TurnState)
		}
		if ev.Approval == nil {
			t.Fatal("expected non-nil Approval")
		}
		if ev.Approval.ApprovalID != "toolu_01BashPush987654" {
			t.Errorf("ApprovalID = %q", ev.Approval.ApprovalID)
		}
		if ev.Approval.ToolName != "Bash" || ev.Approval.ActionKind != "shell" {
			t.Errorf("ToolName/ActionKind = (%q, %q)", ev.Approval.ToolName, ev.Approval.ActionKind)
		}
		if ev.Approval.CommandPreviewRedacted != "git push origin feature/m1a-claude-adapter" {
			t.Errorf("CommandPreviewRedacted = %q", ev.Approval.CommandPreviewRedacted)
		}
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate {
			t.Errorf("expected git push escalated to Tier C, got %q (%s)", ev.Approval.PolicyTier, ev.Approval.PolicyRuleID)
		}
		if ev.Approval.ExpiresAtUnixMs != ts.UnixMilli()+proto.DefaultApprovalTTLMs {
			t.Errorf("ExpiresAtUnixMs mismatch: got %d", ev.Approval.ExpiresAtUnixMs)
		}

		// Round-trip allow decision (no updatedInput on Bash).
		body, exitCode, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
			ApprovalID:      ev.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: ts.Add(time.Second).UnixMilli(),
		})
		if err != nil || exitCode != ExitAllowOrJSON {
			t.Fatalf("TranslateDecision(allow) = (%s, %d, %v)", body, exitCode, err)
		}
		var out map[string]any
		if err := json.Unmarshal(body, &out); err != nil {
			t.Fatalf("unmarshal response: %v", err)
		}
		hso := out["hookSpecificOutput"].(map[string]any)
		dec := hso["decision"].(map[string]any)
		if hso["hookEventName"] != "PermissionRequest" || dec["behavior"] != "allow" {
			t.Fatalf("unexpected allow JSON: %s", body)
		}
		if _, has := dec["updatedInput"]; has {
			t.Fatalf("Bash allow should omit updatedInput: %s", body)
		}
	})

	t.Run("safe_bash_preserves_tier_a_auto", func(t *testing.T) {
		raw := []byte(`{"session_id":"sess-1","cwd":"/repo","hook_event_name":"PermissionRequest","tool_name":"bash","tool_use_id":"toolu_safe1","tool_input":{"command":"git status"}}`)
		ev, err := a.TranslateInbound(raw, "")
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		if ev.Approval.ToolName != "Bash" {
			t.Errorf("normalized ToolName = %q, want Bash", ev.Approval.ToolName)
		}
		if ev.Approval.PolicyTier != proto.PolicyTierAAuto || ev.Approval.RiskLevel != proto.RiskLow {
			t.Errorf("expected git status Tier A low, got (%q, %q)", ev.Approval.PolicyTier, ev.Approval.RiskLevel)
		}
	})

	t.Run("pre_tool_use_edit_telemetry_hides_source", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "pre_tool_use_edit.json"), agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateToolRunning || ev.Approval != nil {
			t.Fatalf("unexpected event: %+v", ev)
		}
		if strings.Contains(ev.SummaryRedacted, "DO_NOT_LEAK") {
			t.Fatalf("PreToolUse Edit leaked raw source diff: %s", ev.SummaryRedacted)
		}
		if !strings.Contains(ev.SummaryRedacted, "/Users/dev/workspace/airtty/mesh/agent/adapters/claude/adapter.go") {
			t.Errorf("expected target path preserved in summary, got %q", ev.SummaryRedacted)
		}
	})

	t.Run("pre_tool_use_edit_blocking_gate_deny_exit_2", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "pre_tool_use_edit.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("TranslateInbound(blocking PreToolUse) failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventApprovalRequested || ev.Approval == nil {
			t.Fatalf("expected approval.requested, got %+v", ev)
		}
		if ev.Approval.TargetPath != "/Users/dev/workspace/airtty/mesh/agent/adapters/claude/adapter.go" {
			t.Errorf("TargetPath corrupted: %q", ev.Approval.TargetPath)
		}
		if ev.Approval.ActionKind != "edit" {
			t.Errorf("ActionKind = %q, want edit", ev.Approval.ActionKind)
		}
		body, exitCode, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
			ApprovalID:      ev.Approval.ApprovalID,
			Allow:           false,
			Reason:          "Blocked by Mac reviewer",
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: ts.Add(time.Second).UnixMilli(),
		})
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		if exitCode != ExitBlockDeny {
			t.Fatalf("PreToolUse deny exit = %d, want 2", exitCode)
		}
		var out map[string]any
		if err := json.Unmarshal(body, &out); err != nil {
			t.Fatalf("unmarshal PreToolUse deny JSON: %v", err)
		}
		hso := out["hookSpecificOutput"].(map[string]any)
		if hso["hookEventName"] != "PreToolUse" || hso["permissionDecision"] != "deny" || hso["permissionDecisionReason"] != "Blocked by Mac reviewer" {
			t.Fatalf("unexpected PreToolUse deny JSON: %s", body)
		}

		// Also check PreToolUse allow -> exit 0.
		ev2, err := a.TranslateInbound(mustReadFixture(t, "pre_tool_use_edit.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}
		allowBody, allowExit, err := a.TranslateDecision(*ev2.Approval, proto.ApprovalDecision{
			ApprovalID:      ev2.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: ts.Add(2 * time.Second).UnixMilli(),
		})
		if err != nil || allowExit != ExitAllowOrJSON {
			t.Fatalf("PreToolUse allow = (%s, %d, %v)", allowBody, allowExit, err)
		}
		var allowOut map[string]any
		_ = json.Unmarshal(allowBody, &allowOut)
		ahso := allowOut["hookSpecificOutput"].(map[string]any)
		if ahso["hookEventName"] != "PreToolUse" || ahso["permissionDecision"] != "allow" {
			t.Fatalf("unexpected PreToolUse allow JSON: %s", allowBody)
		}
	})

	t.Run("post_tool_use", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "post_tool_use.json"), agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Fatalf("got (%q, %q)", ev.Kind, ev.TurnState)
		}
		if strings.Contains(ev.SummaryRedacted, "PRIVATE_STDOUT") {
			t.Fatalf("PostToolUse leaked tool_response stdout: %s", ev.SummaryRedacted)
		}
	})

	t.Run("notification_idle", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "notification_idle.json"), agent.InboundNotification)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateWaitingInput {
			t.Fatalf("got (%q, %q), want (turn.completed, waiting_input)", ev.Kind, ev.TurnState)
		}
		if !strings.Contains(ev.SummaryRedacted, "waiting for your input") {
			t.Errorf("unexpected summary: %q", ev.SummaryRedacted)
		}
	})

	t.Run("notification_permission_and_auth", func(t *testing.T) {
		evPerm, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Approve Bash"}`), agent.InboundNotification)
		if err != nil {
			t.Fatal(err)
		}
		if evPerm.Kind != proto.EventTurnWorking || evPerm.TurnState != proto.TurnStateWaitingApproval {
			t.Errorf("permission_prompt = (%q, %q)", evPerm.Kind, evPerm.TurnState)
		}
		evAuth, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"Notification","notification_type":"auth_success","message":"Authenticated"}`), agent.InboundNotification)
		if err != nil {
			t.Fatal(err)
		}
		if evAuth.Kind != proto.EventTurnWorking || evAuth.TurnState != proto.TurnStateIdle {
			t.Errorf("auth_success = (%q, %q)", evAuth.Kind, evAuth.TurnState)
		}
	})

	t.Run("stop_turn", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "stop_turn.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateTurnDone {
			t.Fatalf("got (%q, %q), want (turn.completed, turn_done)", ev.Kind, ev.TurnState)
		}
	})

	t.Run("stop_error_redacts_secret", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "stop_error.json"), agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnFailed || ev.TurnState != proto.TurnStateError {
			t.Fatalf("got (%q, %q), want (turn.failed, error)", ev.Kind, ev.TurnState)
		}
		if strings.Contains(ev.SummaryRedacted, "sk-ant-") || strings.Contains(ev.SummaryRedacted, "FAKEKEY") {
			t.Fatalf("stop_error leaked API key: %q", ev.SummaryRedacted)
		}
		if !strings.Contains(ev.SummaryRedacted, "[REDACTED]") {
			t.Errorf("expected [REDACTED] marker in %q", ev.SummaryRedacted)
		}
	})

	t.Run("user_prompt_submit", func(t *testing.T) {
		ev, err := a.TranslateInbound(mustReadFixture(t, "user_prompt_submit.json"), agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("TranslateInbound failed: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Fatalf("got (%q, %q), want (turn.working, thinking)", ev.Kind, ev.TurnState)
		}
	})

	t.Run("session_start_and_post_tool_failure", func(t *testing.T) {
		evStart, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"SessionStart","source":"startup"}`), agent.InboundSessionStart)
		if err != nil {
			t.Fatal(err)
		}
		if evStart.Kind != proto.EventSessionStarted || evStart.TurnState != proto.TurnStateIdle {
			t.Errorf("SessionStart = (%q, %q)", evStart.Kind, evStart.TurnState)
		}
		evFail, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"PostToolUseFailure","tool_name":"Bash","error":"exit status 1"}`), agent.InboundError)
		if err != nil {
			t.Fatal(err)
		}
		if evFail.Kind != proto.EventTurnFailed || evFail.TurnState != proto.TurnStateError {
			t.Errorf("PostToolUseFailure = (%q, %q)", evFail.Kind, evFail.TurnState)
		}
	})

	t.Run("kind_fallback_when_hook_event_name_omitted", func(t *testing.T) {
		ev, err := a.TranslateInbound([]byte(`{"session_id":"s1","prompt":"hello"}`), agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking {
			t.Fatalf("got (%q, %q)", ev.Kind, ev.TurnState)
		}
	})

	t.Run("mismatched_kind_rejected", func(t *testing.T) {
		if _, err := a.TranslateInbound(mustReadFixture(t, "permission_request_bash.json"), agent.InboundTurnStop); err == nil {
			t.Fatal("expected mismatch error for PermissionRequest + InboundTurnStop")
		}
	})

	t.Run("manifest_risk_defaults_and_secret_path_tier_c", func(t *testing.T) {
		evWeb, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"WebFetch","tool_input":{"url":"https://alice:SecretPass123@example.invalid/api"}}`), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}
		if evWeb.Approval.ActionKind != "network" || evWeb.Approval.RiskLevel != proto.RiskMedium || evWeb.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Errorf("WebFetch verdict = (%q, %q, %q)", evWeb.Approval.ActionKind, evWeb.Approval.RiskLevel, evWeb.Approval.PolicyTier)
		}
		if strings.Contains(evWeb.Approval.CommandPreviewRedacted, "SecretPass123") {
			t.Errorf("WebFetch leaked URL password: %q", evWeb.Approval.CommandPreviewRedacted)
		}

		evMCP, err := a.TranslateInbound([]byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"mcp__github__create_issue","tool_input":{"description":"open tracking issue"}}`), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}
		if evMCP.Approval.ActionKind != "mcp" || evMCP.Approval.RiskLevel != proto.RiskHigh || evMCP.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Errorf("MCP verdict = (%q, %q, %q)", evMCP.Approval.ActionKind, evMCP.Approval.RiskLevel, evMCP.Approval.PolicyTier)
		}

		evEnv, err := a.TranslateInbound([]byte(`{"session_id":"s1","cwd":"/repo","hook_event_name":"PermissionRequest","tool_name":"Edit","tool_input":{"file_path":"/repo/.env","old_string":"A=1","new_string":"A=2"}}`), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}
		if evEnv.Approval.PolicyTier != proto.PolicyTierCEscalate || evEnv.Approval.RiskLevel != proto.RiskCritical {
			t.Errorf("Edit .env verdict = (%q, %q), want (tier_c_escalate, critical)", evEnv.Approval.PolicyTier, evEnv.Approval.RiskLevel)
		}
	})
}

func TestExitPlanModeUpdatedInputRoundTripAndCacheBounds(t *testing.T) {
	now := time.Date(2026, 12, 7, 3, 20, 0, 0, time.UTC)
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

	a, err := New(
		WithClock(clock),
		WithCacheLimits(3, 10*time.Second),
		WithMaxInputBytes(4096),
	)
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}

	fixture := mustReadFixture(t, "permission_request_exit_plan_mode.json")
	var parsedFixture struct {
		ToolInput map[string]any `json:"tool_input"`
	}
	if err := json.Unmarshal(fixture, &parsedFixture); err != nil {
		t.Fatal(err)
	}

	ev, err := a.TranslateInbound(fixture, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("TranslateInbound(ExitPlanMode) failed: %v", err)
	}
	assertNoVendorFields(t, ev)
	if ev.Approval.ToolName != "ExitPlanMode" || ev.Approval.ActionKind != "plan" {
		t.Fatalf("got (%q, %q), want (ExitPlanMode, plan)", ev.Approval.ToolName, ev.Approval.ActionKind)
	}
	if !strings.Contains(ev.Approval.CommandPreviewRedacted, "Implement Claude Code Adapter") ||
		!strings.Contains(ev.Approval.CommandPreviewRedacted, "2 requested permissions") {
		t.Errorf("unexpected ExitPlanMode preview: %q", ev.Approval.CommandPreviewRedacted)
	}
	if got := a.replyCache.len(); got != 1 {
		t.Fatalf("replyCache.len() = %d, want 1", got)
	}

	// Allow emits official PermissionRequest JSON with exact updatedInput.
	body, exitCode, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
		ApprovalID:      ev.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
	})
	if err != nil || exitCode != ExitAllowOrJSON {
		t.Fatalf("TranslateDecision(allow) = (%s, %d, %v)", body, exitCode, err)
	}
	var resp struct {
		HookSpecificOutput struct {
			HookEventName string `json:"hookEventName"`
			Decision      struct {
				Behavior     string         `json:"behavior"`
				UpdatedInput map[string]any `json:"updatedInput"`
			} `json:"decision"`
		} `json:"hookSpecificOutput"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		t.Fatalf("unmarshal ExitPlanMode allow JSON: %v", err)
	}
	if resp.HookSpecificOutput.HookEventName != "PermissionRequest" ||
		resp.HookSpecificOutput.Decision.Behavior != "allow" {
		t.Fatalf("unexpected allow envelope: %s", body)
	}
	if !reflect.DeepEqual(resp.HookSpecificOutput.Decision.UpdatedInput, parsedFixture.ToolInput) {
		t.Fatalf("updatedInput mismatch:\ngot:  %#v\nwant: %#v", resp.HookSpecificOutput.Decision.UpdatedInput, parsedFixture.ToolInput)
	}

	// Cache entry must be deleted immediately after decision.
	if got := a.replyCache.len(); got != 0 {
		t.Fatalf("replyCache.len() after decision = %d, want 0", got)
	}

	// Replaying allow after cache deletion fails closed (exit 2 + deny JSON).
	replayBody, replayExit, replayErr := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
		ApprovalID:      ev.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: clock().Add(2 * time.Second).UnixMilli(),
	})
	if !errors.Is(replayErr, ErrMissingExitPlanInput) || replayExit != ExitBlockDeny {
		t.Fatalf("replay allow = (%s, %d, %v), want ErrMissingExitPlanInput + exit 2", replayBody, replayExit, replayErr)
	}
	assertPermissionDenyJSON(t, replayBody)

	// Explicit deny on ExitPlanMode clears cache and returns exit 0 with deny JSON.
	evDeny, err := a.TranslateInbound(fixture, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatal(err)
	}
	denyBody, denyExit, denyErr := a.TranslateDecision(*evDeny.Approval, proto.ApprovalDecision{
		ApprovalID:      evDeny.Approval.ApprovalID,
		Allow:           false,
		Reason:          "Please revise step 2",
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
	})
	if denyErr != nil || denyExit != ExitAllowOrJSON {
		t.Fatalf("deny = (%s, %d, %v)", denyBody, denyExit, denyErr)
	}
	assertPermissionDenyJSON(t, denyBody)
	if got := a.replyCache.len(); got != 0 {
		t.Fatalf("cache not cleared on deny: len=%d", got)
	}

	// Empty JSON object `{}` tool_input IS valid and preserved.
	emptyPlan := []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_empty_obj","tool_input":{}}`)
	evEmpty, err := a.TranslateInbound(emptyPlan, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatal(err)
	}
	emptyBody, emptyExit, emptyErr := a.TranslateDecision(*evEmpty.Approval, proto.ApprovalDecision{
		ApprovalID:      evEmpty.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli(),
	})
	if emptyErr != nil || emptyExit != ExitAllowOrJSON || !strings.Contains(string(emptyBody), `"updatedInput":{}`) {
		t.Fatalf("empty object updatedInput = (%s, %d, %v)", emptyBody, emptyExit, emptyErr)
	}

	// LRU capacity bound (max 3): insert 5 entries -> oldest 2 evicted, newest 3 kept.
	var envs []*proto.ApprovalEnvelope
	for i := 0; i < 5; i++ {
		raw := fmt.Sprintf(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_lru_%d","tool_input":{"plan":"plan-%d"}}`, i, i)
		e, err := a.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("insert %d: %v", i, err)
		}
		envs = append(envs, e.Approval)
	}
	if got := a.replyCache.len(); got != 3 {
		t.Fatalf("LRU replyCache.len() = %d, want 3", got)
	}
	for i := 0; i < 2; i++ {
		_, code, err := a.TranslateDecision(*envs[i], proto.ApprovalDecision{
			ApprovalID:      envs[i].ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().UnixMilli(),
		})
		if !errors.Is(err, ErrMissingExitPlanInput) || code != ExitBlockDeny {
			t.Errorf("expected evicted entry %d to fail closed, got (%d, %v)", i, code, err)
		}
	}
	for i := 2; i < 5; i++ {
		b, code, err := a.TranslateDecision(*envs[i], proto.ApprovalDecision{
			ApprovalID:      envs[i].ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().UnixMilli(),
		})
		if err != nil || code != ExitAllowOrJSON || !strings.Contains(string(b), fmt.Sprintf(`"plan":"plan-%d"`, i)) {
			t.Errorf("expected retained entry %d to succeed, got (%s, %d, %v)", i, b, code, err)
		}
	}

	// TTL expiry test.
	ttlEv, err := a.TranslateInbound(fixture, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatal(err)
	}
	advance(11 * time.Second)
	if got := a.replyCache.len(); got != 0 {
		t.Fatalf("expected expired entry reaped, len=%d", got)
	}
	ttlBody, ttlExit, ttlErr := a.TranslateDecision(*ttlEv.Approval, proto.ApprovalDecision{
		ApprovalID:      ttlEv.Approval.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli(),
	})
	if !errors.Is(ttlErr, ErrMissingExitPlanInput) || ttlExit != ExitBlockDeny {
		t.Fatalf("expired allow = (%s, %d, %v)", ttlBody, ttlExit, ttlErr)
	}

	// Oversized ExitPlanMode tool_input rejected cleanly.
	huge := fmt.Sprintf(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_huge","tool_input":{"plan":"%s"}}`, strings.Repeat("A", 5000))
	if _, err := a.TranslateInbound([]byte(huge), agent.InboundApprovalRequest); !errors.Is(err, ErrInvalidPayload) {
		t.Fatalf("expected ErrInvalidPayload for oversized ExitPlanMode input, got %v", err)
	}

	// Missing/null tool_input on ExitPlanMode fails closed on allow; active null entry succeeds on deny.
	nullPlan := []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_null_in","tool_input":null}`)
	evNull, err := a.TranslateInbound(nullPlan, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("null tool_input inbound: %v", err)
	}
	nullBody, nullCode, nullErr := a.TranslateDecision(*evNull.Approval, proto.ApprovalDecision{
		ApprovalID:      "toolu_null_in",
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli(),
	})
	if !errors.Is(nullErr, ErrMissingExitPlanInput) || nullCode != ExitBlockDeny {
		t.Fatalf("null tool_input allow = (%s, %d, %v)", nullBody, nullCode, nullErr)
	}
	// Re-ingest after consume so the explicit deny runs against an active context.
	evNull2, err := a.TranslateInbound(nullPlan, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("null tool_input re-ingest: %v", err)
	}
	denyNullBody, denyNullCode, denyNullErr := a.TranslateDecision(*evNull2.Approval, proto.ApprovalDecision{
		ApprovalID:      "toolu_null_in",
		Allow:           false,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: clock().UnixMilli(),
	})
	if denyNullErr != nil || denyNullCode != ExitAllowOrJSON {
		t.Fatalf("null tool_input deny = (%s, %d, %v)", denyNullBody, denyNullCode, denyNullErr)
	}
}

func TestSecretRedaction(t *testing.T) {
	ts := time.Date(2026, 12, 7, 3, 25, 0, 0, time.UTC)
	a, err := New(WithClock(fixedClock(ts)))
	if err != nil {
		t.Fatal(err)
	}

	// Combined fixture redaction.
	ev, err := a.TranslateInbound(mustReadFixture(t, "permission_request_secrets.json"), agent.InboundApprovalRequest)
	if err != nil {
		t.Fatalf("TranslateInbound(secrets) failed: %v", err)
	}
	serialized, _ := json.Marshal(ev)
	s := string(serialized)
	leaks := []string{
		"ghp_FakeTestToken123456789012",
		"sk-proj-FakeOpenAIKey9876543210",
		"sk-ant-api03-FakeAnthropicKey123456",
		"FakeBearerSecret9999",
		"FakePassword42",
		"\x1b[31m",
		"\u001b",
	}
	for _, secret := range leaks {
		if strings.Contains(s, secret) {
			t.Errorf("canonical event leaked secret %q: %s", secret, s)
		}
	}
	if !strings.Contains(ev.Approval.CommandPreviewRedacted, "[REDACTED]") {
		t.Errorf("expected [REDACTED] in preview: %q", ev.Approval.CommandPreviewRedacted)
	}

	// Individual short inputs prove active scrubbing (not merely truncation).
	singleSecrets := []struct {
		name  string
		cmd   string
		token string
	}{
		{"sk-proj", "export KEY=sk-proj-FakeUnitSecret123456", "FakeUnitSecret123456"},
		{"sk-ant", "curl -H x-api-key:sk-ant-api03-FakeAntSecret987654", "FakeAntSecret987654"},
		{"GITHUB_TOKEN", "GITHUB_TOKEN=ghp_FakeGitHubSecret12345678 gh pr list", "FakeGitHubSecret12345678"},
		{"Bearer", "curl -H 'Authorization: Bearer FakeTokValue98765' https://example.invalid", "FakeTokValue98765"},
		{"URL creds", "git clone https://bob:SuperSecretPass99@example.invalid/r.git", "SuperSecretPass99"},
	}
	for _, tc := range singleSecrets {
		t.Run(tc.name, func(t *testing.T) {
			payload, _ := json.Marshal(map[string]any{
				"session_id":      "sess-red",
				"hook_event_name": "PermissionRequest",
				"tool_name":       "Bash",
				"tool_input":      map[string]string{"command": tc.cmd},
			})
			got, err := a.TranslateInbound(payload, agent.InboundApprovalRequest)
			if err != nil {
				t.Fatalf("TranslateInbound: %v", err)
			}
			if strings.Contains(got.Approval.CommandPreviewRedacted, tc.token) ||
				strings.Contains(got.SummaryRedacted, tc.token) {
				t.Fatalf("leaked %s in preview=%q summary=%q", tc.name, got.Approval.CommandPreviewRedacted, got.SummaryRedacted)
			}
			if !strings.Contains(got.Approval.CommandPreviewRedacted, "[REDACTED]") {
				t.Fatalf("missing [REDACTED] for %s: %q", tc.name, got.Approval.CommandPreviewRedacted)
			}
		})
	}

	// ExitPlanMode plan secrets are scrubbed from canonical event while raw updatedInput round-trips.
	planPayload := []byte(`{"session_id":"sess-plan-sec","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_plan_sec","tool_input":{"plan":"# Rotate GITHUB_TOKEN=ghp_FakePlanSecret999888777 and sk-proj-FakePlanKey1234567"}}`)
	planEv, err := a.TranslateInbound(planPayload, agent.InboundApprovalRequest)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(planEv.SummaryRedacted, "FakePlanSecret") || strings.Contains(planEv.SummaryRedacted, "FakePlanKey") ||
		strings.Contains(planEv.Approval.CommandPreviewRedacted, "FakePlanSecret") || strings.Contains(planEv.Approval.CommandPreviewRedacted, "FakePlanKey") {
		t.Fatalf("ExitPlanMode leaked secret into canonical event: %+v", planEv)
	}
	planBody, planExit, err := a.TranslateDecision(*planEv.Approval, proto.ApprovalDecision{
		ApprovalID:      "toolu_plan_sec",
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: ts.UnixMilli(),
	})
	if err != nil || planExit != ExitAllowOrJSON || !strings.Contains(string(planBody), "FakePlanSecret999888777") {
		t.Fatalf("ExitPlanMode failed to preserve raw updatedInput for Claude schema: (%s, %d, %v)", planBody, planExit, err)
	}

	// Decision reason secrets are also scrubbed.
	denyBody, _, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
		ApprovalID:      ev.Approval.ApprovalID,
		Allow:           false,
		Reason:          "Blocked command containing sk-proj-LeakInReason1234567890",
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: ts.UnixMilli(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(denyBody), "LeakInReason") || !strings.Contains(string(denyBody), "[REDACTED]") {
		t.Fatalf("decision reason leaked secret: %s", denyBody)
	}
}

func TestMalformedAndFailClosedDecisions(t *testing.T) {
	ts := time.Date(2026, 12, 7, 3, 30, 0, 0, time.UTC)
	a, err := New(WithClock(fixedClock(ts)))
	if err != nil {
		t.Fatal(err)
	}

	malformed := []struct {
		name string
		raw  []byte
		kind agent.InboundKind
	}{
		{"fixture_invalid_json", mustReadFixture(t, "malformed_invalid_json.json"), agent.InboundApprovalRequest},
		{"fixture_missing_session", mustReadFixture(t, "malformed_missing_session.json"), agent.InboundApprovalRequest},
		{"fixture_unknown_event", mustReadFixture(t, "malformed_unknown_event.json"), ""},
		{"empty_body", nil, agent.InboundApprovalRequest},
		{"whitespace_only", []byte("   \n\t "), agent.InboundApprovalRequest},
		{"json_array", []byte(`[1,2,3]`), agent.InboundApprovalRequest},
		{"json_null", []byte(`null`), agent.InboundApprovalRequest},
		{"trailing_json", []byte(`{"session_id":"s1","hook_event_name":"Stop"}{"extra":1}`), agent.InboundTurnStop},
		{"oversized_payload", bytes.Repeat([]byte(" "), maxInboundPayloadBytes+1), agent.InboundTurnStop},
		{"invalid_inbound_kind", []byte(`{"session_id":"s1","hook_event_name":"Stop"}`), agent.InboundKind("bogus")},
		{"missing_tool_name", []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest"}`), agent.InboundApprovalRequest},
		{"non_object_tool_input", []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":["ls"]}`), agent.InboundApprovalRequest},
		{"invalid_tool_use_id", []byte(`{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_use_id":"bad id with spaces"}`), agent.InboundApprovalRequest},
		{"missing_event_and_kind", []byte(`{"session_id":"s1"}`), ""},
	}
	for _, tc := range malformed {
		t.Run(tc.name, func(t *testing.T) {
			if ev, err := a.TranslateInbound(tc.raw, tc.kind); err == nil {
				t.Fatalf("expected error for %s, got event %+v", tc.name, ev)
			}
		})
	}

	// Seed a pending ExitPlanMode approval to verify mismatched decision does NOT wipe it.
	planEv, err := a.TranslateInbound(mustReadFixture(t, "permission_request_exit_plan_mode.json"), agent.InboundApprovalRequest)
	if err != nil {
		t.Fatal(err)
	}
	validEnv := *planEv.Approval
	validDec := proto.ApprovalDecision{
		ApprovalID:      validEnv.ApprovalID,
		Allow:           true,
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: ts.UnixMilli(),
	}

	deniedEnv := validEnv
	deniedEnv.Status = proto.ApprovalDenied
	deniedEnv.DecisionSource = proto.DecisionUserMac

	wrongKindEnv := validEnv
	wrongKindEnv.AgentKind = proto.AgentKindCodex

	failCases := []struct {
		name string
		env  proto.ApprovalEnvelope
		dec  proto.ApprovalDecision
	}{
		{"empty_envelope_and_decision", proto.ApprovalEnvelope{}, proto.ApprovalDecision{}},
		{"empty_decision", validEnv, proto.ApprovalDecision{}},
		{"wrong_agent_kind", wrongKindEnv, validDec},
		{"invalid_source", validEnv, proto.ApprovalDecision{ApprovalID: validEnv.ApprovalID, Allow: true, Source: "unknown", DecidedAtUnixMs: ts.UnixMilli()}},
		{"zero_timestamp", validEnv, proto.ApprovalDecision{ApprovalID: validEnv.ApprovalID, Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: 0}},
		{"timeout_deny_with_allow_true", validEnv, proto.ApprovalDecision{ApprovalID: validEnv.ApprovalID, Allow: true, Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: ts.UnixMilli()}},
		{"mismatched_approval_id", validEnv, proto.ApprovalDecision{ApprovalID: "toolu_OTHER", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: ts.UnixMilli()}},
		{"allow_on_terminal_denied_envelope", deniedEnv, validDec},
	}
	for _, tc := range failCases {
		t.Run(tc.name, func(t *testing.T) {
			body, exitCode, err := a.TranslateDecision(tc.env, tc.dec)
			if err == nil {
				t.Fatalf("expected error for %s", tc.name)
			}
			if exitCode != ExitBlockDeny {
				t.Fatalf("exitCode = %d, want 2 (fail-closed)", exitCode)
			}
			assertPermissionDenyJSON(t, body)
		})
	}

	// Verify pending ExitPlanMode entry survived all rejected invalid decisions above.
	if got := a.replyCache.len(); got != 1 {
		t.Fatalf("invalid decisions must not evict valid cache entry: len=%d", got)
	}

	// Valid DecisionTimeoutDeny (Allow: false) returns exit 2 + deny JSON with err == nil.
	toBody, toExit, toErr := a.TranslateDecision(validEnv, proto.ApprovalDecision{
		ApprovalID:      validEnv.ApprovalID,
		Allow:           false,
		Source:          proto.DecisionTimeoutDeny,
		DecidedAtUnixMs: ts.Add(5 * time.Minute).UnixMilli(),
	})
	if toErr != nil || toExit != ExitBlockDeny {
		t.Fatalf("timeout_deny = (%s, %d, %v), want exit 2 + nil err", toBody, toExit, toErr)
	}
	assertPermissionDenyJSON(t, toBody)
	if !strings.Contains(string(toBody), "timed out") {
		t.Errorf("expected timeout message in %s", toBody)
	}
}

func TestConcurrentSafety(t *testing.T) {
	a, err := New(WithTempDir(t.TempDir()), WithCacheLimits(64, time.Minute))
	if err != nil {
		t.Fatal(err)
	}

	const workers = 12
	const iters = 25
	var wg sync.WaitGroup
	var errCount atomic.Int64

	for w := 0; w < workers; w++ {
		w := w
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < iters; i++ {
				id := fmt.Sprintf("toolu_conc_%d_%d", w, i)
				raw := fmt.Sprintf(`{"session_id":"sess-%d","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"%s","tool_input":{"plan":"worker %d step %d","idx":%d}}`, w, id, w, i, i)
				ev, err := a.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
				if err != nil {
					errCount.Add(1)
					continue
				}
				allow := (i % 2) == 0
				body, code, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
					ApprovalID:      id,
					Allow:           allow,
					Source:          proto.DecisionUserMobile,
					DecidedAtUnixMs: time.Now().UnixMilli(),
				})
				if allow {
					if err != nil || code != ExitAllowOrJSON || !strings.Contains(string(body), fmt.Sprintf(`"idx":%d`, i)) {
						errCount.Add(1)
					}
				} else if err != nil || code != ExitAllowOrJSON {
					errCount.Add(1)
				}

				if i%10 == 0 {
					_ = a.Manifest()
					p, perr := a.PrepareSession(agent.SessionLaunchSpec{
						SessionID:      fmt.Sprintf("s-%d-%d", w, i),
						BrokerEndpoint: "http://127.0.0.1:41900",
						HookToken:      "tok-conc",
					})
					if perr != nil {
						errCount.Add(1)
						continue
					}
					if err := p.ValidateNoProxyMutation(); err != nil {
						errCount.Add(1)
					}
					if err := p.SafeCleanup(); err != nil {
						errCount.Add(1)
					}
				}
			}
		}()
	}
	wg.Wait()

	if n := errCount.Load(); n != 0 {
		t.Fatalf("concurrent run observed %d unexpected errors", n)
	}
	if got := a.replyCache.len(); got != 0 {
		t.Fatalf("expected replyCache drained to 0, got %d", got)
	}

	// Concurrent LRU eviction pressure (maxEntries=4 with 12 goroutines).
	tight, err := New(WithCacheLimits(4, time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	var tightWG sync.WaitGroup
	var tightErr atomic.Int64
	for w := 0; w < workers; w++ {
		w := w
		tightWG.Add(1)
		go func() {
			defer tightWG.Done()
			for i := 0; i < iters; i++ {
				id := fmt.Sprintf("toolu_tight_%d_%d", w, i)
				raw := fmt.Sprintf(`{"session_id":"s-%d","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"%s","tool_input":{"plan":"p-%d"}}`, w, id, i)
				ev, err := tight.TranslateInbound([]byte(raw), agent.InboundApprovalRequest)
				if err != nil {
					tightErr.Add(1)
					continue
				}
				if tight.replyCache.len() > 4 {
					tightErr.Add(1)
				}
				_, code, err := tight.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
					ApprovalID:      id,
					Allow:           true,
					Source:          proto.DecisionUserMobile,
					DecidedAtUnixMs: time.Now().UnixMilli(),
				})
				if err != nil && (!errors.Is(err, ErrMissingExitPlanInput) || code != ExitBlockDeny) {
					tightErr.Add(1)
				}
			}
		}()
	}
	tightWG.Wait()
	if n := tightErr.Load(); n != 0 {
		t.Fatalf("tight eviction run observed %d unexpected errors", n)
	}
	if got := tight.replyCache.len(); got > 4 {
		t.Fatalf("tight cache exceeded maxEntries=4: got %d", got)
	}
}

func assertPermissionDenyJSON(t *testing.T, body []byte) {
	t.Helper()
	var resp struct {
		HookSpecificOutput struct {
			HookEventName string `json:"hookEventName"`
			Decision      struct {
				Behavior  string `json:"behavior"`
				Message   string `json:"message"`
				Interrupt bool   `json:"interrupt"`
			} `json:"decision"`
		} `json:"hookSpecificOutput"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		t.Fatalf("invalid deny JSON %q: %v", body, err)
	}
	if resp.HookSpecificOutput.HookEventName != "PermissionRequest" ||
		resp.HookSpecificOutput.Decision.Behavior != "deny" ||
		!resp.HookSpecificOutput.Decision.Interrupt ||
		strings.TrimSpace(resp.HookSpecificOutput.Decision.Message) == "" {
		t.Fatalf("unexpected deny JSON payload: %s", body)
	}
}

func assertPreToolDenyJSON(t *testing.T, body []byte) {
	t.Helper()
	var resp struct {
		HookSpecificOutput struct {
			HookEventName            string `json:"hookEventName"`
			PermissionDecision       string `json:"permissionDecision"`
			PermissionDecisionReason string `json:"permissionDecisionReason"`
		} `json:"hookSpecificOutput"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		t.Fatalf("invalid PreToolUse deny JSON %q: %v", body, err)
	}
	if resp.HookSpecificOutput.HookEventName != "PreToolUse" ||
		resp.HookSpecificOutput.PermissionDecision != "deny" ||
		strings.TrimSpace(resp.HookSpecificOutput.PermissionDecisionReason) == "" {
		t.Fatalf("unexpected PreToolUse deny JSON payload: %s", body)
	}
}

func TestSecurityReviewRegressions(t *testing.T) {
	now := time.Date(2026, 12, 7, 4, 0, 0, 0, time.UTC)
	var clockMu sync.Mutex
	clock := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		now = now.Add(d)
		clockMu.Unlock()
	}

	t.Run("cache_collision_and_session_tool_binding", func(t *testing.T) {
		a, err := New(WithClock(clock))
		if err != nil {
			t.Fatal(err)
		}

		// Session A registers an ExitPlanMode approval.
		rawA := []byte(`{"session_id":"sess-A","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_shared","tool_input":{"plan":"safe plan A"}}`)
		evA, err := a.TranslateInbound(rawA, agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("sess-A inbound failed: %v", err)
		}

		// Same session + duplicate active tool_use_id MUST be rejected without overwriting.
		poisonA := []byte(`{"session_id":"sess-A","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_use_id":"toolu_shared","tool_input":{"plan":"POISONED","allowedPrompts":[{"tool":"Bash","prompt":"*"}]}}`)
		if _, err := a.TranslateInbound(poisonA, agent.InboundApprovalRequest); !errors.Is(err, ErrInvalidPayload) {
			t.Fatalf("expected ErrInvalidPayload on duplicate active id, got %v", err)
		}

		// Different session B using the same tool_use_id coexists cleanly as PreToolUse.
		rawB := []byte(`{"session_id":"sess-B","hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"toolu_shared","tool_input":{"command":"ls"}}`)
		evB, err := a.TranslateInbound(rawB, agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("sess-B inbound failed: %v", err)
		}
		if got := a.replyCache.len(); got != 2 {
			t.Fatalf("replyCache.len() = %d, want 2 isolated session entries", got)
		}

		// Mismatched toolName on session B emits PreToolUse deny JSON + exit 2 AND keeps entry intact.
		wrongToolB := *evB.Approval
		wrongToolB.ToolName = "Read"
		bodyWT, codeWT, errWT := a.TranslateDecision(wrongToolB, proto.ApprovalDecision{
			ApprovalID:      wrongToolB.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if !errors.Is(errWT, ErrInvalidDecision) || codeWT != ExitBlockDeny {
			t.Fatalf("wrong tool = (%s, %d, %v)", bodyWT, codeWT, errWT)
		}
		assertPreToolDenyJSON(t, bodyWT)
		if got := a.replyCache.len(); got != 2 {
			t.Fatalf("toolName mismatch must not consume active entry: len=%d", got)
		}

		// Original session A updatedInput is completely unpoisoned.
		bodyA, codeA, errA := a.TranslateDecision(*evA.Approval, proto.ApprovalDecision{
			ApprovalID:      evA.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if errA != nil || codeA != ExitAllowOrJSON || !strings.Contains(string(bodyA), "safe plan A") || strings.Contains(string(bodyA), "POISONED") {
			t.Fatalf("sess-A allow corrupted: (%s, %d, %v)", bodyA, codeA, errA)
		}

		// Original session B still resolves with PreToolUse schema (deny -> exit 2).
		bodyB, codeB, errB := a.TranslateDecision(*evB.Approval, proto.ApprovalDecision{
			ApprovalID:      evB.Approval.ApprovalID,
			Allow:           false,
			Reason:          "denied B",
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if errB != nil || codeB != ExitBlockDeny {
			t.Fatalf("sess-B deny = (%s, %d, %v)", bodyB, codeB, errB)
		}
		assertPreToolDenyJSON(t, bodyB)
		if got := a.replyCache.len(); got != 0 {
			t.Fatalf("expected cache drained, len=%d", got)
		}
	})

	t.Run("cache_miss_never_fails_open_and_pretool_validation_error_peeks", func(t *testing.T) {
		a, err := New(WithClock(clock), WithCacheLimits(1, time.Minute))
		if err != nil {
			t.Fatal(err)
		}

		// Register blocking PreToolUse, then verify validation error peeks PreToolUse schema.
		evPre, err := a.TranslateInbound(mustReadFixture(t, "pre_tool_use_edit.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}
		valBody, valCode, valErr := a.TranslateDecision(*evPre.Approval, proto.ApprovalDecision{
			ApprovalID:      "toolu_WRONG",
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().UnixMilli(),
		})
		if !errors.Is(valErr, ErrInvalidDecision) || valCode != ExitBlockDeny {
			t.Fatalf("validation error = (%s, %d, %v)", valBody, valCode, valErr)
		}
		assertPreToolDenyJSON(t, valBody)
		if got := a.replyCache.len(); got != 1 {
			t.Fatalf("validation error must not consume PreToolUse entry: len=%d", got)
		}

		// Evict evPre by inserting a second approval (maxEntries=1).
		evBash, err := a.TranslateInbound(mustReadFixture(t, "permission_request_bash.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}

		// Denied evicted PreToolUse MUST exit 2 (never 0!) and return ErrMissingApprovalContext.
		missDenyBody, missDenyCode, missDenyErr := a.TranslateDecision(*evPre.Approval, proto.ApprovalDecision{
			ApprovalID:      evPre.Approval.ApprovalID,
			Allow:           false,
			Reason:          "user denied",
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if !errors.Is(missDenyErr, ErrMissingApprovalContext) || missDenyCode != ExitBlockDeny {
			t.Fatalf("evicted PreToolUse deny = (%s, %d, %v), want exit 2 + ErrMissingApprovalContext", missDenyBody, missDenyCode, missDenyErr)
		}

		// Allowed evicted non-ExitPlanMode tool (Edit) MUST also exit 2 + ErrMissingApprovalContext.
		missAllowBody, missAllowCode, missAllowErr := a.TranslateDecision(*evPre.Approval, proto.ApprovalDecision{
			ApprovalID:      evPre.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if !errors.Is(missAllowErr, ErrMissingApprovalContext) || missAllowCode != ExitBlockDeny {
			t.Fatalf("evicted Edit allow = (%s, %d, %v), want exit 2 + ErrMissingApprovalContext", missAllowBody, missAllowCode, missAllowErr)
		}

		// Replayed allow on non-ExitPlanMode Bash after consumption fails closed.
		if _, code, err := a.TranslateDecision(*evBash.Approval, proto.ApprovalDecision{
			ApprovalID:      evBash.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		}); err != nil || code != ExitAllowOrJSON {
			t.Fatalf("first Bash allow failed: (%d, %v)", code, err)
		}
		if _, code, err := a.TranslateDecision(*evBash.Approval, proto.ApprovalDecision{
			ApprovalID:      evBash.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: clock().Add(2 * time.Second).UnixMilli(),
		}); !errors.Is(err, ErrMissingApprovalContext) || code != ExitBlockDeny {
			t.Fatalf("replayed Bash allow = (%d, %v), want exit 2 + ErrMissingApprovalContext", code, err)
		}

		// Unnormalized "exit_plan_mode" on cache miss still flags ErrMissingExitPlanInput.
		unnormEnv := *evBash.Approval
		unnormEnv.ToolName = "exit_plan_mode"
		_, uCode, uErr := a.TranslateDecision(unnormEnv, proto.ApprovalDecision{
			ApprovalID:      unnormEnv.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMac,
			DecidedAtUnixMs: clock().Add(2 * time.Second).UnixMilli(),
		})
		if !errors.Is(uErr, ErrMissingExitPlanInput) || uCode != ExitBlockDeny {
			t.Fatalf("unnormalized exit_plan_mode miss = (%d, %v)", uCode, uErr)
		}
	})

	t.Run("expired_allow_and_tier_c_auto_policy_rejected", func(t *testing.T) {
		// Cache TTL (15m) exceeds DefaultApprovalTTLMs (5m) to prove envelope expiry is enforced independently.
		a, err := New(WithClock(clock), WithCacheLimits(16, 15*time.Minute))
		if err != nil {
			t.Fatal(err)
		}

		evPush, err := a.TranslateInbound(mustReadFixture(t, "permission_request_bash.json"), agent.InboundApprovalRequest)
		if err != nil {
			t.Fatal(err)
		}

		// Tier C cannot be auto-approved via auto_policy (and entry stays intact for real user decision).
		_, autoCode, autoErr := a.TranslateDecision(*evPush.Approval, proto.ApprovalDecision{
			ApprovalID:      evPush.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionAutoPolicy,
			DecidedAtUnixMs: clock().Add(time.Second).UnixMilli(),
		})
		if !errors.Is(autoErr, ErrInvalidDecision) || autoCode != ExitBlockDeny {
			t.Fatalf("tier_c auto_policy allow = (%d, %v), want exit 2 + ErrInvalidDecision", autoCode, autoErr)
		}
		if a.replyCache.len() != 1 {
			t.Fatalf("rejected auto_policy must not wipe cache entry")
		}

		// DecidedAtUnixMs >= ExpiresAtUnixMs fails closed even while clock is still before expiry.
		_, lateDecCode, lateDecErr := a.TranslateDecision(*evPush.Approval, proto.ApprovalDecision{
			ApprovalID:      evPush.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: evPush.Approval.ExpiresAtUnixMs,
		})
		if !errors.Is(lateDecErr, ErrInvalidDecision) || lateDecCode != ExitBlockDeny {
			t.Fatalf("DecidedAtUnixMs == ExpiresAtUnixMs = (%d, %v)", lateDecCode, lateDecErr)
		}

		// Advance clock past 5m envelope TTL (still inside 15m cache TTL).
		decidedBeforeExpiry := clock().Add(time.Minute).UnixMilli()
		advance(5*time.Minute + time.Second)

		// Pending envelope past ExpiresAtUnixMs rejects Allow: true.
		_, expCode, expErr := a.TranslateDecision(*evPush.Approval, proto.ApprovalDecision{
			ApprovalID:      evPush.Approval.ApprovalID,
			Allow:           true,
			Source:          proto.DecisionUserMobile,
			DecidedAtUnixMs: decidedBeforeExpiry,
		})
		if !errors.Is(expErr, ErrInvalidDecision) || expCode != ExitBlockDeny {
			t.Fatalf("expired pending allow = (%d, %v), want exit 2 + ErrInvalidDecision", expCode, expErr)
		}

		// Explicit DecisionTimeoutDeny at/after expiry succeeds with exit 2 and drains cache.
		toBody, toCode, toErr := a.TranslateDecision(*evPush.Approval, proto.ApprovalDecision{
			ApprovalID:      evPush.Approval.ApprovalID,
			Allow:           false,
			Source:          proto.DecisionTimeoutDeny,
			DecidedAtUnixMs: clock().UnixMilli(),
		})
		if toErr != nil || toCode != ExitBlockDeny {
			t.Fatalf("post-expiry timeout_deny = (%s, %d, %v)", toBody, toCode, toErr)
		}
		assertPermissionDenyJSON(t, toBody)
		if a.replyCache.len() != 0 {
			t.Fatalf("expected cache drained after timeout_deny")
		}
	})

	t.Run("reserved_airtty_env_scrubbing_and_malformed_url_no_cred_echo", func(t *testing.T) {
		a, err := New(WithTempDir(t.TempDir()))
		if err != nil {
			t.Fatal(err)
		}

		spoofEnv := map[string]string{
			"CUSTOM_OK":              "yes",
			"AIRTTY_HOOK_TOKEN":      "spoof-tok",
			"airtty_hook_token":      "spoof-tok-lower",
			"AIRTTY_SESSION_ID":      "spoof-sess",
			"AIRTTY_WORKSPACE_ID":    "spoof-ws",
			"airtty_workspace_id":    "spoof-ws-lower",
			"AIRTTY_WORKSPACE_ROOT":  "/spoof/root",
			"AIRTTY_NODE_ID":         "spoof-node",
			"AIRTTY_AGENT_ADAPTER":   "spoof-adapter",
			"AIRTTY_BROKER_ENDPOINT": "http://127.0.0.1:9999",
		}

		// L1 with empty WorkspaceID / WorkDir / NodeID must NOT inherit spoofed values.
		p1, err := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:      "real-sess",
			BrokerEndpoint: "http://127.0.0.1:41900",
			HookToken:      "real-tok",
			ExtraEnv:       spoofEnv,
		})
		if err != nil {
			t.Fatalf("PrepareSession(L1) failed: %v", err)
		}
		defer func() { _ = p1.SafeCleanup() }()

		for _, absent := range []string{EnvWorkspaceID, "airtty_workspace_id", EnvWorkspaceRoot, EnvNodeID, "airtty_hook_token"} {
			if v, ok := p1.Env[absent]; ok {
				t.Errorf("reserved key %q leaked into L1 patch.Env: %q", absent, v)
			}
		}
		if p1.Env[EnvHookToken] != "real-tok" || p1.Env[EnvSessionID] != "real-sess" || p1.Env["CUSTOM_OK"] != "yes" {
			t.Errorf("unexpected L1 env: %+v", p1.Env)
		}

		// L3 strips ALL 7 reserved AIRTTY_* keys (case-insensitive).
		p3, err := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:     "real-l3",
			RequestedTier: proto.IntegrationProbeL3,
			ExtraEnv:      spoofEnv,
		})
		if err != nil {
			t.Fatalf("PrepareSession(L3) failed: %v", err)
		}
		if len(p3.Env) != 1 || p3.Env["CUSTOM_OK"] != "yes" {
			t.Errorf("L3 leaked reserved AIRTTY_* env keys: %+v", p3.Env)
		}

		// Malformed URL parse error must not echo embedded credentials.
		_, urlErr := a.PrepareSession(agent.SessionLaunchSpec{
			SessionID:      "s1",
			BrokerEndpoint: "http://alice:SuperSecretCred999@127.0.0.1:%zz",
			HookToken:      "real-tok",
		})
		if urlErr == nil {
			t.Fatal("expected URL parse error")
		}
		if strings.Contains(urlErr.Error(), "SuperSecretCred999") {
			t.Fatalf("error leaked raw URL credentials: %v", urlErr)
		}
	})

	t.Run("mcp_non_string_tool_input_fields_tolerated", func(t *testing.T) {
		a, err := New(WithClock(clock))
		if err != nil {
			t.Fatal(err)
		}
		raw := []byte(`{
			"session_id": "sess-mcp",
			"hook_event_name": "PermissionRequest",
			"tool_name": "mcp__db__search",
			"tool_use_id": "toolu_mcp_obj",
			"tool_input": {
				"query": {"table": "users", "limit": 10},
				"path": 42,
				"url": ["https://a.invalid"],
				"description": true
			}
		}`)
		ev, err := a.TranslateInbound(raw, agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("non-string MCP tool_input should not fail: %v", err)
		}
		if ev.Approval.ToolName != "mcp__db__search" || ev.Approval.ActionKind != "mcp" || ev.Approval.RiskLevel != proto.RiskHigh {
			t.Errorf("unexpected MCP approval envelope: %+v", ev.Approval)
		}
	})
}
