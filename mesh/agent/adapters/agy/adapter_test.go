package agy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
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
	return "", errors.New("executable not found")
}

func (s stubRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	return []byte(s.stdout[name]), []byte(s.stderr[name]), s.errs[name]
}

func mustReadFixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	return b
}

func fixedClock() func() time.Time {
	ts := time.UnixMilli(1765076400000).UTC()
	return func() time.Time { return ts }
}

func baseSpec(workDir string) agent.SessionLaunchSpec {
	return agent.SessionLaunchSpec{
		SessionID:      "sess-agy-001",
		WorkspaceID:    "ws-airtty",
		NodeID:         "node-mac-1",
		WorkDir:        workDir,
		BrokerEndpoint: "http://127.0.0.1:41900",
		HookToken:      "tok-super-secret-do-not-write-to-disk",
		HookBridgePath: "/usr/local/bin/airtty-hook-bridge",
	}
}

func initNormalGitDir(t *testing.T, repoDir string, excludeContent *string, excludePerm os.FileMode) string {
	t.Helper()
	gitDir := filepath.Join(repoDir, ".git")
	if err := os.MkdirAll(filepath.Join(gitDir, "objects"), 0o755); err != nil {
		t.Fatalf("mkdir .git/objects: %v", err)
	}
	if err := os.WriteFile(filepath.Join(gitDir, "HEAD"), []byte("ref: refs/heads/main\n"), 0o644); err != nil {
		t.Fatalf("write HEAD: %v", err)
	}
	infoDir := filepath.Join(gitDir, "info")
	excludePath := filepath.Join(infoDir, "exclude")
	if excludeContent != nil {
		if err := os.MkdirAll(infoDir, 0o755); err != nil {
			t.Fatalf("mkdir .git/info: %v", err)
		}
		if excludePerm == 0 {
			excludePerm = 0o644
		}
		if err := os.WriteFile(excludePath, []byte(*excludeContent), excludePerm); err != nil {
			t.Fatalf("write exclude: %v", err)
		}
	}
	return excludePath
}

func TestManifestContract(t *testing.T) {
	a, err := New(WithClock(fixedClock()))
	if err != nil {
		t.Fatalf("New() failed: %v", err)
	}
	m := a.Manifest()
	if err := m.Validate(); err != nil {
		t.Fatalf("manifest invalid: %v", err)
	}
	if m.ID != "agy" {
		t.Errorf("id = %q, want agy", m.ID)
	}
	if m.CanonicalAgentKind() != proto.AgentKindAgy {
		t.Errorf("agentKind = %q, want agy", m.CanonicalAgentKind())
	}
	if m.BinaryName != "agy" {
		t.Errorf("binaryName = %q, want agy", m.BinaryName)
	}
	if m.TransportMode != agent.TransportCommandShim {
		t.Errorf("transportMode = %q, want command_shim", m.TransportMode)
	}
	if m.TimeoutUnit != agent.TimeoutUnitSeconds {
		t.Errorf("timeoutUnit = %q, want s", m.TimeoutUnit)
	}
	if m.DefaultTimeoutSec != 30 {
		t.Errorf("defaultTimeoutSec = %d, want 30", m.DefaultTimeoutSec)
	}
	if m.TimeoutCeilingSec != 600 {
		t.Errorf("timeoutCeilingSec = %d, want 600", m.TimeoutCeilingSec)
	}
	if m.IsolationMethod != "project_plugin_git_exclude" {
		t.Errorf("isolationMethod = %q, want project_plugin_git_exclude", m.IsolationMethod)
	}
	if !reflect.DeepEqual(m.ProbeArgs, []string{"--version"}) {
		t.Errorf("probeArgs = %v, want [--version]", m.ProbeArgs)
	}
	if !m.Capabilities.BlockingApproval || !m.Capabilities.ReadOnlyEvents || m.Capabilities.FailModeOnTimeout != "fail_closed" {
		t.Errorf("unexpected capabilities: %+v", m.Capabilities)
	}
	if len(m.DefaultRiskRules) == 0 {
		t.Fatal("expected non-empty defaultRiskRules")
	}

	// Defensive copy check.
	m.ProbeArgs[0] = "--mutated"
	m.DefaultRiskRules[0].RuleID = "mutated"
	fresh := a.Manifest()
	if fresh.ProbeArgs[0] != "--version" || fresh.DefaultRiskRules[0].RuleID == "mutated" {
		t.Fatal("Manifest() did not return a defensive copy")
	}

	// Version regex checks across realistic outputs (local agy 1.5.25 prints "1.5.25").
	for raw, want := range map[string]string{
		"1.5.25":                         "1.5.25",
		"v1.5.25\n":                      "1.5.25",
		"agy 1.5.25":                     "1.5.25",
		"agy v1.6.0-rc.1 (darwin/arm64)": "1.6.0-rc.1",
		"Antigravity CLI 1.5.25":         "1.5.25",
	} {
		got, err := fresh.ExtractVersion(raw)
		if err != nil || got != want {
			t.Errorf("ExtractVersion(%q) = (%q, %v), want (%q, nil)", raw, got, err, want)
		}
	}
	if _, err := fresh.ExtractVersion("no version here"); err == nil {
		t.Error("expected ExtractVersion error for non-version output")
	}

	// Registry integration.
	reg := agent.NewRegistry()
	if err := reg.Register(a); err != nil {
		t.Fatalf("registry.Register failed: %v", err)
	}
	if got, ok := reg.FindByBinary("agy"); !ok || got.Manifest().ID != "agy" {
		t.Fatalf("FindByBinary(agy) failed: ok=%v", ok)
	}
	if list := reg.FindByAgentKind(proto.AgentKindAgy); len(list) != 1 {
		t.Fatalf("FindByAgentKind(agy) len = %d, want 1", len(list))
	}
}

func TestProbeAndFallbackTiers(t *testing.T) {
	a := MustNew()
	ctx := context.Background()

	// Meets minVersion (local agy 1.5.25 exact format).
	okRunner := stubRunner{
		paths:  map[string]string{"agy": "/Users/y/.local/bin/agy"},
		stdout: map[string]string{"/Users/y/.local/bin/agy": "1.5.25\n"},
	}
	res := a.Probe(ctx, okRunner)
	if !res.Installed || !res.MeetsMinVersion || res.Version != "1.5.25" || res.SelectedTier != proto.IntegrationAdapterL1 {
		t.Fatalf("unexpected probe result for 1.5.25: %+v", res)
	}

	// Below minVersion -> degrades to L2 readonly events.
	oldRunner := stubRunner{
		paths:  map[string]string{"agy": "/usr/local/bin/agy"},
		stdout: map[string]string{"/usr/local/bin/agy": "agy 1.4.9"},
	}
	res = a.Probe(ctx, oldRunner)
	if !res.Installed || res.MeetsMinVersion || res.L1Available || !res.L2Available || res.SelectedTier != proto.IntegrationAdapterL2 {
		t.Fatalf("unexpected probe result for 1.4.9: %+v", res)
	}

	// Unparseable version -> degrades to L2 readonly events.
	badVerRunner := stubRunner{
		paths:  map[string]string{"agy": "/usr/local/bin/agy"},
		stdout: map[string]string{"/usr/local/bin/agy": "dev-snapshot"},
	}
	res = a.Probe(ctx, badVerRunner)
	if res.SelectedTier != proto.IntegrationAdapterL2 {
		t.Fatalf("unparseable version tier = %q, want adapter_l2", res.SelectedTier)
	}

	// Missing binary -> L3 screen probe.
	res = a.Probe(ctx, stubRunner{})
	if res.Installed || res.SelectedTier != proto.IntegrationProbeL3 {
		t.Fatalf("missing binary result = %+v, want probe_l3", res)
	}

	// Registry circuit breaker L1 -> L2 -> L1 recovery.
	reg := agent.NewRegistry()
	reg.SetL1FailureThreshold(2)
	if err := reg.Register(a); err != nil {
		t.Fatalf("register: %v", err)
	}
	reg.RecordL1Failure("agy", "timeout")
	reg.RecordL1Failure("agy", "schema drift")
	sel := reg.SelectTier(ctx, "agy", okRunner, agent.DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL2 {
		t.Fatalf("degraded tier = %q, want adapter_l2", sel.Tier)
	}
	reg.RecordL1Success("agy")
	sel = reg.SelectTier(ctx, "agy", okRunner, agent.DefaultFallbackOptions())
	if sel.Tier != proto.IntegrationAdapterL1 {
		t.Fatalf("recovered tier = %q, want adapter_l1", sel.Tier)
	}
}

func TestPrepareSessionGoldenNormalRepoAndCleanup(t *testing.T) {
	a := MustNew()
	expectedPlugin := mustReadFixture(t, "expected_plugin.json")
	expectedHooks := mustReadFixture(t, "expected_hooks.json")

	cases := []struct {
		name           string
		initialExclude *string
		excludePerm    os.FileMode
	}{
		{
			name:           "trailing_lf",
			initialExclude: strPtr("# user rules\n*.log\nbuild/\n"),
			excludePerm:    0o644,
		},
		{
			name:           "no_trailing_newline",
			initialExclude: strPtr("*.tmp"),
			excludePerm:    0o640,
		},
		{
			name:           "crlf_preserved",
			initialExclude: strPtr("# win\r\n*.bak\r\n"),
			excludePerm:    0o644,
		},
		{
			name:           "missing_info_dir",
			initialExclude: nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			repo := t.TempDir()
			excludePath := initNormalGitDir(t, repo, tc.initialExclude, tc.excludePerm)

			gitignorePath := filepath.Join(repo, ".gitignore")
			gitignoreOrig := []byte("node_modules/\n.env\n")
			if err := os.WriteFile(gitignorePath, gitignoreOrig, 0o644); err != nil {
				t.Fatalf("write .gitignore: %v", err)
			}

			spec := baseSpec(repo)
			patch, err := a.PrepareSession(spec)
			if err != nil {
				t.Fatalf("PrepareSession failed: %v", err)
			}
			if patch.Tier != proto.IntegrationAdapterL1 {
				t.Fatalf("tier = %q, want adapter_l1", patch.Tier)
			}
			if err := patch.ValidateNoProxyMutation(); err != nil {
				t.Fatalf("ValidateNoProxyMutation failed: %v", err)
			}
			if len(patch.PreArgs) != 0 || len(patch.PostArgs) != 0 {
				t.Fatalf("expected no CLI arg mutations, got pre=%v post=%v", patch.PreArgs, patch.PostArgs)
			}

			// Env contains bearer token & metadata, never proxy vars.
			if patch.Env[HookTokenEnvVar] != spec.HookToken {
				t.Fatalf("missing hook token in patch.Env")
			}
			if patch.Env["AIRTTY_SESSION_ID"] != spec.SessionID {
				t.Fatalf("AIRTTY_SESSION_ID = %q, want %q", patch.Env["AIRTTY_SESSION_ID"], spec.SessionID)
			}

			// Verify plugin.json and hooks.json sit directly in .agents/plugins/airtty/
			// (NOT hooks/hooks.json) and match golden fixtures byte-for-byte.
			pluginDir := filepath.Join(repo, ".agents", "plugins", "airtty")
			pluginJSONPath := filepath.Join(pluginDir, "plugin.json")
			hooksJSONPath := filepath.Join(pluginDir, "hooks.json")

			if _, err := os.Stat(filepath.Join(pluginDir, "hooks", "hooks.json")); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("hooks.json must live directly at plugin root, not hooks/hooks.json")
			}

			gotPlugin, err := os.ReadFile(pluginJSONPath)
			if err != nil {
				t.Fatalf("read plugin.json: %v", err)
			}
			if !bytes.Equal(gotPlugin, expectedPlugin) {
				t.Fatalf("plugin.json mismatch:\ngot:\n%s\nwant:\n%s", gotPlugin, expectedPlugin)
			}

			gotHooks, err := os.ReadFile(hooksJSONPath)
			if err != nil {
				t.Fatalf("read hooks.json: %v", err)
			}
			if !bytes.Equal(gotHooks, expectedHooks) {
				t.Fatalf("hooks.json mismatch:\ngot:\n%s\nwant:\n%s", gotHooks, expectedHooks)
			}

			// Verify bearer token NEVER written to disk.
			if bytes.Contains(gotHooks, []byte(spec.HookToken)) || bytes.Contains(gotPlugin, []byte(spec.HookToken)) {
				t.Fatal("secret hook token leaked into on-disk plugin config")
			}

			// Verify top-level hooks.json is a named hook map (NOT {"hooks": ...}).
			var top map[string]json.RawMessage
			if err := json.Unmarshal(gotHooks, &top); err != nil {
				t.Fatalf("unmarshal hooks.json: %v", err)
			}
			if _, hasWrapper := top["hooks"]; hasWrapper {
				t.Fatal("hooks.json must NOT use top-level 'hooks' wrapper")
			}
			if _, hasNamed := top[HookEntryName]; !hasNamed {
				t.Fatalf("hooks.json missing top-level named hook key %q", HookEntryName)
			}

			// Verify safe 0600 file perms and 0700 dir perms.
			for _, f := range []string{pluginJSONPath, hooksJSONPath} {
				fi, err := os.Stat(f)
				if err != nil {
					t.Fatalf("stat %s: %v", f, err)
				}
				if fi.Mode().Perm() != 0o600 {
					t.Errorf("%s mode = %o, want 0600", f, fi.Mode().Perm())
				}
			}
			for _, d := range []string{
				filepath.Join(repo, ".agents"),
				filepath.Join(repo, ".agents", "plugins"),
				pluginDir,
			} {
				fi, err := os.Stat(d)
				if err != nil {
					t.Fatalf("stat %s: %v", d, err)
				}
				if fi.Mode().Perm() != 0o700 {
					t.Errorf("%s mode = %o, want 0700", d, fi.Mode().Perm())
				}
			}

			// Verify .git/info/exclude contains our marker block exactly once and
			// second PrepareSession is idempotent (does not duplicate marker block).
			exData, err := os.ReadFile(excludePath)
			if err != nil {
				t.Fatalf("read exclude: %v", err)
			}
			if cnt := strings.Count(string(exData), excludeEntry); cnt != 1 {
				t.Fatalf("exclude contains %d occurrences of %q, want 1:\n%s", cnt, excludeEntry, exData)
			}
			patch2, err := a.PrepareSession(spec)
			if err != nil {
				t.Fatalf("second PrepareSession failed: %v", err)
			}
			exData2, err := os.ReadFile(excludePath)
			if err != nil {
				t.Fatalf("read exclude after second prepare: %v", err)
			}
			if !bytes.Equal(exData, exData2) {
				t.Fatalf("second PrepareSession mutated exclude:\nbefore:\n%s\nafter:\n%s", exData, exData2)
			}

			// .gitignore untouched.
			gotGitignore, err := os.ReadFile(gitignorePath)
			if err != nil || !bytes.Equal(gotGitignore, gitignoreOrig) {
				t.Fatalf(".gitignore was modified: %q", gotGitignore)
			}

			// Refcounted cleanup: exiting patch keeps plugin & exclude active while
			// patch2 is still live; calling patch.SafeCleanup() twice must NOT
			// double-decrement the refcount.
			if err := patch.SafeCleanup(); err != nil {
				t.Fatalf("Cleanup failed: %v", err)
			}
			if err := patch.SafeCleanup(); err != nil {
				t.Fatalf("second Cleanup failed: %v", err)
			}
			if _, err := os.Stat(hooksJSONPath); err != nil {
				t.Fatalf("hooks.json removed prematurely while patch2 is still active: %v", err)
			}
			if stillEx, err := os.ReadFile(excludePath); err != nil || !strings.Contains(string(stillEx), excludeEntry) {
				t.Fatalf("exclude entry removed prematurely while patch2 is still active: err=%v data=%q", err, stillEx)
			}
			// Final active session exits -> removes plugin dirs & restores exclude byte-for-byte.
			if err := patch2.SafeCleanup(); err != nil {
				t.Fatalf("patch2 Cleanup failed: %v", err)
			}

			for _, d := range []string{pluginDir, filepath.Join(repo, ".agents", "plugins"), filepath.Join(repo, ".agents")} {
				if _, err := os.Lstat(d); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("expected created empty dir %s to be removed, stat err=%v", d, err)
				}
			}

			if tc.initialExclude == nil {
				if _, err := os.Lstat(excludePath); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("expected newly created exclude file to be removed, err=%v", err)
				}
				if _, err := os.Lstat(filepath.Dir(excludePath)); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("expected newly created .git/info dir to be removed, err=%v", err)
				}
			} else {
				restored, err := os.ReadFile(excludePath)
				if err != nil {
					t.Fatalf("read restored exclude: %v", err)
				}
				if string(restored) != *tc.initialExclude {
					t.Fatalf("exclude not restored byte-for-byte:\ngot:  %q\nwant: %q", string(restored), *tc.initialExclude)
				}
				fi, err := os.Stat(excludePath)
				if err != nil {
					t.Fatalf("stat restored exclude: %v", err)
				}
				if fi.Mode().Perm() != tc.excludePerm {
					t.Errorf("exclude perm = %o, want %o", fi.Mode().Perm(), tc.excludePerm)
				}
			}
		})
	}
}

func TestPrepareSessionPreservesUserCustomizationsAndExcludeEntries(t *testing.T) {
	a := MustNew()

	t.Run("preserves_user_hooks_and_plugins", func(t *testing.T) {
		repo := t.TempDir()
		initNormalGitDir(t, repo, strPtr("*.pyc\n"), 0o644)

		userHooksPath := filepath.Join(repo, ".agents", "hooks.json")
		userPluginManifest := filepath.Join(repo, ".agents", "plugins", "my-team", "plugin.json")
		if err := os.MkdirAll(filepath.Dir(userPluginManifest), 0o755); err != nil {
			t.Fatalf("mkdir user plugin: %v", err)
		}
		userHooksOrig := []byte(`{"lint":{"PostToolUse":[{"matcher":"*","hooks":[{"command":"./lint.sh"}]}]}}` + "\n")
		userPluginOrig := []byte(`{"name":"my-team"}` + "\n")
		if err := os.WriteFile(userHooksPath, userHooksOrig, 0o644); err != nil {
			t.Fatalf("write user hooks: %v", err)
		}
		if err := os.WriteFile(userPluginManifest, userPluginOrig, 0o644); err != nil {
			t.Fatalf("write user plugin: %v", err)
		}

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}

		if _, err := os.Lstat(filepath.Join(repo, ".agents", "plugins", "airtty")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("airtty plugin dir should be removed, err=%v", err)
		}
		if got, err := os.ReadFile(userHooksPath); err != nil || !bytes.Equal(got, userHooksOrig) {
			t.Fatalf("user .agents/hooks.json modified or deleted: err=%v got=%q", err, got)
		}
		if got, err := os.ReadFile(userPluginManifest); err != nil || !bytes.Equal(got, userPluginOrig) {
			t.Fatalf("user plugin modified or deleted: err=%v got=%q", err, got)
		}
	})

	t.Run("preserves_preexisting_empty_plugins_dir", func(t *testing.T) {
		repo := t.TempDir()
		initNormalGitDir(t, repo, strPtr(""), 0o644)
		pluginsDir := filepath.Join(repo, ".agents", "plugins")
		if err := os.MkdirAll(pluginsDir, 0o755); err != nil {
			t.Fatalf("mkdir plugins: %v", err)
		}

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}

		if _, err := os.Lstat(filepath.Join(pluginsDir, "airtty")); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("expected airtty dir removed")
		}
		if fi, err := os.Lstat(pluginsDir); err != nil || !fi.IsDir() {
			t.Fatalf("pre-existing empty .agents/plugins dir should be preserved, err=%v", err)
		}
	})

	t.Run("preserves_plugin_added_mid_session", func(t *testing.T) {
		repo := t.TempDir()
		initNormalGitDir(t, repo, strPtr("*.o\n"), 0o644)

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		midPlugin := filepath.Join(repo, ".agents", "plugins", "added-later", "plugin.json")
		if err := os.MkdirAll(filepath.Dir(midPlugin), 0o755); err != nil {
			t.Fatalf("mkdir mid-session plugin: %v", err)
		}
		if err := os.WriteFile(midPlugin, []byte(`{"name":"added-later"}`), 0o644); err != nil {
			t.Fatalf("write mid-session plugin: %v", err)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}
		if _, err := os.Stat(midPlugin); err != nil {
			t.Fatalf("mid-session user plugin should remain intact: %v", err)
		}
	})

	t.Run("preserves_user_bare_exclude_entry", func(t *testing.T) {
		repo := t.TempDir()
		orig := "# custom exclude\n.agents/plugins/airtty/\n*.swp\n"
		excludePath := initNormalGitDir(t, repo, &orig, 0o644)

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		during, err := os.ReadFile(excludePath)
		if err != nil || string(during) != orig {
			t.Fatalf("exclude should not change when user already excludes entry: got %q want %q", during, orig)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}
		after, err := os.ReadFile(excludePath)
		if err != nil || string(after) != orig {
			t.Fatalf("user bare exclude entry was altered on Cleanup: got %q want %q", after, orig)
		}
	})

	t.Run("preserves_user_exclude_line_appended_mid_session", func(t *testing.T) {
		repo := t.TempDir()
		orig := "*.tmp"
		excludePath := initNormalGitDir(t, repo, &orig, 0o644)

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		cur, err := os.ReadFile(excludePath)
		if err != nil {
			t.Fatalf("read exclude: %v", err)
		}
		if err := os.WriteFile(excludePath, append(cur, []byte("*.user-added\n")...), 0o644); err != nil {
			t.Fatalf("append user exclude line: %v", err)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}
		after, err := os.ReadFile(excludePath)
		if err != nil {
			t.Fatalf("read after cleanup: %v", err)
		}
		want := "*.tmp\n*.user-added\n"
		if string(after) != want {
			t.Fatalf("after cleanup = %q, want %q", string(after), want)
		}
	})

	t.Run("reversed_cleanup_order_preserves_no_trailing_newline", func(t *testing.T) {
		repo := t.TempDir()
		orig := "*.tmp"
		excludePath := initNormalGitDir(t, repo, &orig, 0o644)

		p1, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("p1 PrepareSession: %v", err)
		}
		p2, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("p2 PrepareSession: %v", err)
		}
		// Clean up p2 BEFORE p1 (reversed order): p1's plugin & exclude MUST stay active.
		if err := p2.SafeCleanup(); err != nil {
			t.Fatalf("p2 Cleanup: %v", err)
		}
		if err := p2.SafeCleanup(); err != nil {
			t.Fatalf("p2 repeat Cleanup: %v", err)
		}
		if _, err := os.Stat(filepath.Join(repo, ".agents", "plugins", "airtty", "hooks.json")); err != nil {
			t.Fatalf("p2 cleanup disarmed active p1 hooks.json: %v", err)
		}
		if during, err := os.ReadFile(excludePath); err != nil || !strings.Contains(string(during), excludeEntry) {
			t.Fatalf("p2 cleanup stripped active p1 exclude block: err=%v got=%q", err, during)
		}
		if err := p1.SafeCleanup(); err != nil {
			t.Fatalf("p1 Cleanup: %v", err)
		}
		after, err := os.ReadFile(excludePath)
		if err != nil {
			t.Fatalf("read exclude: %v", err)
		}
		if string(after) != orig {
			t.Fatalf("exclude after reversed cleanup = %q, want %q", after, orig)
		}
		if _, err := os.Lstat(filepath.Join(repo, ".agents")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("expected .agents removed after reversed cleanup, err=%v", err)
		}
	})

	t.Run("reversed_cleanup_newly_created_exclude_leaves_no_zero_byte_file", func(t *testing.T) {
		repo := t.TempDir()
		excludePath := initNormalGitDir(t, repo, nil, 0)

		p1, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("p1 PrepareSession: %v", err)
		}
		p2, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("p2 PrepareSession: %v", err)
		}
		if err := p2.SafeCleanup(); err != nil {
			t.Fatalf("p2 Cleanup: %v", err)
		}
		if _, err := os.Stat(excludePath); err != nil {
			t.Fatalf("exclude removed prematurely while p1 active: %v", err)
		}
		if err := p1.SafeCleanup(); err != nil {
			t.Fatalf("p1 Cleanup: %v", err)
		}
		if _, err := os.Lstat(excludePath); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("expected newly created info/exclude removed (no 0-byte leftover), err=%v", err)
		}
		if _, err := os.Lstat(filepath.Dir(excludePath)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("expected newly created .git/info removed, err=%v", err)
		}
	})

	t.Run("inline_marker_mention_does_not_hide_real_managed_block", func(t *testing.T) {
		repo := t.TempDir()
		orig := "# docs: " + excludeMarkerBegin + "\n# keep-me\n"
		excludePath := initNormalGitDir(t, repo, &orig, 0o644)

		p, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		// Inject a fake inline sequence referencing the full block mid-line above ours.
		cur, err := os.ReadFile(excludePath)
		if err != nil {
			t.Fatalf("read exclude: %v", err)
		}
		fakeInline := "# see: " + managedExcludeBlock()
		if err := os.WriteFile(excludePath, append([]byte(fakeInline), cur...), 0o644); err != nil {
			t.Fatalf("write exclude: %v", err)
		}
		if err := p.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup: %v", err)
		}
		after, err := os.ReadFile(excludePath)
		if err != nil {
			t.Fatalf("read exclude after cleanup: %v", err)
		}
		want := fakeInline + orig
		if string(after) != want {
			t.Fatalf("after cleanup = %q, want %q", after, want)
		}
	})
}

func TestPrepareSessionLinkedGitWorktreeAndNonGit(t *testing.T) {
	a := MustNew()

	for _, useRelative := range []bool{false, true} {
		name := "absolute_gitdir"
		if useRelative {
			name = "relative_gitdir"
		}
		t.Run(name, func(t *testing.T) {
			parent := t.TempDir()
			mainRepo := filepath.Join(parent, "main")
			wtDir := filepath.Join(parent, "wt-feature")
			if err := os.MkdirAll(mainRepo, 0o755); err != nil {
				t.Fatalf("mkdir main: %v", err)
			}
			if err := os.MkdirAll(wtDir, 0o755); err != nil {
				t.Fatalf("mkdir wt: %v", err)
			}
			origExclude := "# shared exclude\n.DS_Store\n"
			commonExclude := initNormalGitDir(t, mainRepo, &origExclude, 0o644)

			wtGitDir := filepath.Join(mainRepo, ".git", "worktrees", "wt-feature")
			if err := os.MkdirAll(wtGitDir, 0o755); err != nil {
				t.Fatalf("mkdir wt gitdir: %v", err)
			}
			if err := os.WriteFile(filepath.Join(wtGitDir, "HEAD"), []byte("ref: refs/heads/feat\n"), 0o644); err != nil {
				t.Fatalf("write wt HEAD: %v", err)
			}
			if err := os.WriteFile(filepath.Join(wtGitDir, "commondir"), []byte("../..\n"), 0o644); err != nil {
				t.Fatalf("write commondir: %v", err)
			}

			gitdirTarget := wtGitDir
			if useRelative {
				gitdirTarget = filepath.Join("..", "main", ".git", "worktrees", "wt-feature")
			}
			if err := os.WriteFile(filepath.Join(wtDir, ".git"), []byte("gitdir: "+gitdirTarget+"\n"), 0o644); err != nil {
				t.Fatalf("write wt .git file: %v", err)
			}

			patch, err := a.PrepareSession(baseSpec(wtDir))
			if err != nil {
				t.Fatalf("PrepareSession on worktree failed: %v", err)
			}

			// Verify entry was inserted into the common git dir info/exclude.
			got, err := os.ReadFile(commonExclude)
			if err != nil {
				t.Fatalf("read common exclude: %v", err)
			}
			if !strings.Contains(string(got), excludeEntry) {
				t.Fatalf("common exclude missing %q:\n%s", excludeEntry, got)
			}
			if _, err := os.Lstat(filepath.Join(wtGitDir, "info", "exclude")); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("should write to commondir info/exclude, not worktree-local info/exclude")
			}

			if err := patch.SafeCleanup(); err != nil {
				t.Fatalf("Cleanup failed: %v", err)
			}
			restored, err := os.ReadFile(commonExclude)
			if err != nil {
				t.Fatalf("read restored common exclude: %v", err)
			}
			if string(restored) != origExclude {
				t.Fatalf("common exclude mismatch:\ngot:  %q\nwant: %q", restored, origExclude)
			}
		})
	}

	t.Run("submodule_gitdir_without_commondir", func(t *testing.T) {
		parent := t.TempDir()
		subDir := filepath.Join(parent, "sub")
		modGitDir := filepath.Join(parent, "main", ".git", "modules", "sub")
		if err := os.MkdirAll(subDir, 0o755); err != nil {
			t.Fatalf("mkdir sub: %v", err)
		}
		if err := os.MkdirAll(filepath.Join(modGitDir, "info"), 0o755); err != nil {
			t.Fatalf("mkdir module gitdir: %v", err)
		}
		if err := os.WriteFile(filepath.Join(modGitDir, "HEAD"), []byte("ref: refs/heads/main\n"), 0o644); err != nil {
			t.Fatalf("write HEAD: %v", err)
		}
		orig := "*.cache\n"
		modExclude := filepath.Join(modGitDir, "info", "exclude")
		if err := os.WriteFile(modExclude, []byte(orig), 0o644); err != nil {
			t.Fatalf("write module exclude: %v", err)
		}
		if err := os.WriteFile(filepath.Join(subDir, ".git"), []byte("gitdir: ../main/.git/modules/sub\n"), 0o644); err != nil {
			t.Fatalf("write sub .git: %v", err)
		}

		patch, err := a.PrepareSession(baseSpec(subDir))
		if err != nil {
			t.Fatalf("PrepareSession submodule failed: %v", err)
		}
		got, _ := os.ReadFile(modExclude)
		if !strings.Contains(string(got), excludeEntry) {
			t.Fatalf("module exclude missing %q", excludeEntry)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup failed: %v", err)
		}
		after, _ := os.ReadFile(modExclude)
		if string(after) != orig {
			t.Fatalf("module exclude not restored: got %q want %q", after, orig)
		}
	})

	t.Run("two_concurrent_linked_worktrees_share_refcounted_exclude", func(t *testing.T) {
		parent := t.TempDir()
		mainRepo := filepath.Join(parent, "main")
		wt1 := filepath.Join(parent, "wt-1")
		wt2 := filepath.Join(parent, "wt-2")
		for _, d := range []string{mainRepo, wt1, wt2} {
			if err := os.MkdirAll(d, 0o755); err != nil {
				t.Fatalf("mkdir %s: %v", d, err)
			}
		}
		commonExclude := initNormalGitDir(t, mainRepo, nil, 0)
		for _, pair := range []struct {
			name string
			dir  string
		}{{"wt-1", wt1}, {"wt-2", wt2}} {
			wtGit := filepath.Join(mainRepo, ".git", "worktrees", pair.name)
			_ = os.MkdirAll(wtGit, 0o755)
			_ = os.WriteFile(filepath.Join(wtGit, "HEAD"), []byte("ref: refs/heads/"+pair.name+"\n"), 0o644)
			_ = os.WriteFile(filepath.Join(wtGit, "commondir"), []byte("../..\n"), 0o644)
			_ = os.WriteFile(filepath.Join(pair.dir, ".git"), []byte("gitdir: "+wtGit+"\n"), 0o644)
		}

		p1, err := a.PrepareSession(baseSpec(wt1))
		if err != nil {
			t.Fatalf("wt1 PrepareSession: %v", err)
		}
		p2, err := a.PrepareSession(baseSpec(wt2))
		if err != nil {
			t.Fatalf("wt2 PrepareSession: %v", err)
		}

		// Close wt1 first: wt1's plugin goes away, wt2's plugin & shared common
		// info/exclude stay intact!
		if err := p1.SafeCleanup(); err != nil {
			t.Fatalf("wt1 Cleanup: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(wt1, ".agents")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("wt1 .agents should be removed, err=%v", err)
		}
		if _, err := os.Stat(filepath.Join(wt2, ".agents", "plugins", "airtty", "hooks.json")); err != nil {
			t.Fatalf("wt2 hooks.json must stay active: %v", err)
		}
		if ex, err := os.ReadFile(commonExclude); err != nil || !strings.Contains(string(ex), excludeEntry) {
			t.Fatalf("shared common info/exclude stripped while wt2 still active: err=%v data=%q", err, ex)
		}

		// Close wt2 last: wt2's plugin AND newly created common info/exclude + info/ removed.
		if err := p2.SafeCleanup(); err != nil {
			t.Fatalf("wt2 Cleanup: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(wt2, ".agents")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("wt2 .agents should be removed, err=%v", err)
		}
		if _, err := os.Lstat(commonExclude); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("shared newly created commonExclude should be removed (no 0-byte leftover), err=%v", err)
		}
		if _, err := os.Lstat(filepath.Dir(commonExclude)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("shared newly created common info/ dir should be removed, err=%v", err)
		}
		if len(a.activePlugins) != 0 || len(a.activeExcludes) != 0 {
			t.Fatalf("refcount maps leaked entries: plugins=%d excludes=%d", len(a.activePlugins), len(a.activeExcludes))
		}
	})

	t.Run("non_git_directory_skips_exclude_safely", func(t *testing.T) {
		dir := t.TempDir()
		patch, err := a.PrepareSession(baseSpec(dir))
		if err != nil {
			t.Fatalf("PrepareSession in non-git dir failed: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(dir, ".git")); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("non-git workspace must not create .git")
		}
		if _, err := os.Stat(filepath.Join(dir, ".agents", "plugins", "airtty", "hooks.json")); err != nil {
			t.Fatalf("hooks.json missing in non-git dir: %v", err)
		}
		if err := patch.SafeCleanup(); err != nil {
			t.Fatalf("Cleanup failed: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(dir, ".agents")); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("expected .agents removed after cleanup in non-git dir")
		}
	})
}

func TestPrepareSessionRejectsSymlinkEscapes(t *testing.T) {
	a := MustNew()

	t.Run("symlink_agents_dir", func(t *testing.T) {
		repo := t.TempDir()
		outside := t.TempDir()
		initNormalGitDir(t, repo, strPtr(""), 0o644)
		if err := os.Symlink(outside, filepath.Join(repo, ".agents")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink .agents rejection")
		}
		entries, _ := os.ReadDir(outside)
		if len(entries) != 0 {
			t.Fatalf("outside dir was mutated: %v", entries)
		}
	})

	t.Run("symlink_plugins_dir", func(t *testing.T) {
		repo := t.TempDir()
		outside := t.TempDir()
		initNormalGitDir(t, repo, strPtr(""), 0o644)
		_ = os.MkdirAll(filepath.Join(repo, ".agents"), 0o755)
		if err := os.Symlink(outside, filepath.Join(repo, ".agents", "plugins")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink .agents/plugins rejection")
		}
	})

	t.Run("symlink_airtty_dir", func(t *testing.T) {
		repo := t.TempDir()
		outside := t.TempDir()
		initNormalGitDir(t, repo, strPtr(""), 0o644)
		_ = os.MkdirAll(filepath.Join(repo, ".agents", "plugins"), 0o755)
		if err := os.Symlink(outside, filepath.Join(repo, ".agents", "plugins", "airtty")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink airtty dir rejection")
		}
	})

	t.Run("symlink_hooks_json", func(t *testing.T) {
		repo := t.TempDir()
		outsideFile := filepath.Join(t.TempDir(), "victim.json")
		_ = os.WriteFile(outsideFile, []byte("keep"), 0o600)
		initNormalGitDir(t, repo, strPtr(""), 0o644)
		airttyDir := filepath.Join(repo, ".agents", "plugins", "airtty")
		_ = os.MkdirAll(airttyDir, 0o700)
		if err := os.Symlink(outsideFile, filepath.Join(airttyDir, "hooks.json")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink hooks.json rejection")
		}
		if got, _ := os.ReadFile(outsideFile); string(got) != "keep" {
			t.Fatalf("outside victim file was modified: %q", got)
		}
	})

	t.Run("symlink_dot_git", func(t *testing.T) {
		repo := t.TempDir()
		outside := t.TempDir()
		if err := os.Symlink(outside, filepath.Join(repo, ".git")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink .git rejection")
		}
		if _, err := os.Lstat(filepath.Join(repo, ".agents")); !errors.Is(err, os.ErrNotExist) {
			t.Fatal(".agents should not be created when .git symlink check fails")
		}
	})

	t.Run("symlink_git_info_dir", func(t *testing.T) {
		repo := t.TempDir()
		outside := t.TempDir()
		initNormalGitDir(t, repo, nil, 0)
		if err := os.Symlink(outside, filepath.Join(repo, ".git", "info")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink .git/info rejection")
		}
	})

	t.Run("symlink_git_exclude_file", func(t *testing.T) {
		repo := t.TempDir()
		outsideFile := filepath.Join(t.TempDir(), "victim-exclude")
		_ = os.WriteFile(outsideFile, []byte("untouched"), 0o600)
		initNormalGitDir(t, repo, nil, 0)
		_ = os.MkdirAll(filepath.Join(repo, ".git", "info"), 0o755)
		if err := os.Symlink(outsideFile, filepath.Join(repo, ".git", "info", "exclude")); err != nil {
			t.Fatalf("symlink: %v", err)
		}
		if _, err := a.PrepareSession(baseSpec(repo)); err == nil {
			t.Fatal("expected symlink .git/info/exclude rejection")
		}
		if got, _ := os.ReadFile(outsideFile); string(got) != "untouched" {
			t.Fatalf("outside exclude victim modified: %q", got)
		}
	})

	t.Run("worktree_relative_symlink_gitdir", func(t *testing.T) {
		parent := t.TempDir()
		realGit := filepath.Join(parent, "real-main")
		initNormalGitDir(t, realGit, strPtr("orig\n"), 0o644)
		wt := filepath.Join(parent, "wt")
		_ = os.MkdirAll(wt, 0o755)
		_ = os.Symlink(filepath.Join(realGit, ".git"), filepath.Join(parent, "link-git"))
		_ = os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: ../link-git\n"), 0o644)
		if _, err := a.PrepareSession(baseSpec(wt)); err == nil {
			t.Fatal("expected relative symlink gitdir rejection")
		}
	})

	t.Run("worktree_absolute_symlink_gitdir", func(t *testing.T) {
		parent := t.TempDir()
		realGit := filepath.Join(parent, "real-main")
		initNormalGitDir(t, realGit, strPtr("orig\n"), 0o644)
		wt := filepath.Join(parent, "wt")
		_ = os.MkdirAll(wt, 0o755)
		linkDir := filepath.Join(parent, "link-parent")
		_ = os.Symlink(realGit, linkDir)
		_ = os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: "+filepath.Join(linkDir, ".git")+"\n"), 0o644)
		if _, err := a.PrepareSession(baseSpec(wt)); err == nil {
			t.Fatal("expected absolute intermediate symlink gitdir rejection")
		}
	})

	t.Run("worktree_symlink_commondir_file_and_target", func(t *testing.T) {
		parent := t.TempDir()
		realMain := filepath.Join(parent, "real-main")
		initNormalGitDir(t, realMain, strPtr("orig\n"), 0o644)
		wtGit := filepath.Join(parent, "wt-git")
		_ = os.MkdirAll(wtGit, 0o755)
		_ = os.WriteFile(filepath.Join(wtGit, "HEAD"), []byte("ref: refs/heads/main\n"), 0o644)
		realPtr := filepath.Join(parent, "ptr")
		_ = os.WriteFile(realPtr, []byte("../real-main/.git\n"), 0o644)
		_ = os.Symlink(realPtr, filepath.Join(wtGit, "commondir"))

		wt := filepath.Join(parent, "wt")
		_ = os.MkdirAll(wt, 0o755)
		_ = os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: ../wt-git\n"), 0o644)
		if _, err := a.PrepareSession(baseSpec(wt)); err == nil {
			t.Fatal("expected symlink commondir file rejection")
		}

		// Replace commondir with regular file pointing through a symlink dir.
		_ = os.Remove(filepath.Join(wtGit, "commondir"))
		_ = os.Symlink(filepath.Join(realMain, ".git"), filepath.Join(parent, "evil-common"))
		_ = os.WriteFile(filepath.Join(wtGit, "commondir"), []byte("../evil-common\n"), 0o644)
		if _, err := a.PrepareSession(baseSpec(wt)); err == nil {
			t.Fatal("expected symlink commondir target rejection")
		}
	})

	t.Run("worktree_non_git_target_and_malformed_pointer", func(t *testing.T) {
		parent := t.TempDir()
		notGit := filepath.Join(parent, "not-a-git-dir")
		_ = os.MkdirAll(notGit, 0o755)
		wt := filepath.Join(parent, "wt")
		_ = os.MkdirAll(wt, 0o755)

		badContents := []string{
			"gitdir: " + notGit + "\n",
			"notgitdir: " + notGit + "\n",
			"gitdir:   \n",
			"gitdir: " + notGit + "\nextra-line\n",
			"gitdir: " + notGit + "\x00\n",
		}
		for _, c := range badContents {
			_ = os.WriteFile(filepath.Join(wt, ".git"), []byte(c), 0o644)
			if _, err := a.PrepareSession(baseSpec(wt)); err == nil {
				t.Errorf("expected rejection for .git content %q", c)
			}
		}
	})

	t.Run("symlink_workdir_rejected", func(t *testing.T) {
		parent := t.TempDir()
		realDir := filepath.Join(parent, "real")
		_ = os.MkdirAll(realDir, 0o755)
		linkDir := filepath.Join(parent, "link")
		_ = os.Symlink(realDir, linkDir)
		if _, err := a.PrepareSession(baseSpec(linkDir)); err == nil {
			t.Fatal("expected symlink workDir rejection")
		}
	})

	t.Run("cleanup_refuses_mid_session_symlink_swap", func(t *testing.T) {
		repo := t.TempDir()
		outside := filepath.Join(t.TempDir(), "do-not-delete")
		_ = os.WriteFile(outside, []byte("precious"), 0o600)
		excludePath := initNormalGitDir(t, repo, strPtr("*.log\n"), 0o644)

		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		_ = os.Remove(excludePath)
		_ = os.Symlink(outside, excludePath)

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected Cleanup error when exclude was swapped for symlink")
		}
		if got, err := os.ReadFile(outside); err != nil || string(got) != "precious" {
			t.Fatalf("outside target damaged during cleanup: err=%v got=%q", err, got)
		}
	})

	t.Run("cleanup_refuses_mid_session_dot_git_symlink_swap", func(t *testing.T) {
		repo := t.TempDir()
		outsideGit := filepath.Join(t.TempDir(), "victim-git")
		_ = os.MkdirAll(filepath.Join(outsideGit, "info"), 0o755)
		victimExclude := filepath.Join(outsideGit, "info", "exclude")
		victimOrig := "# victim\n" + managedExcludeBlock()
		_ = os.WriteFile(victimExclude, []byte(victimOrig), 0o600)

		initNormalGitDir(t, repo, strPtr("*.log\n"), 0o644)
		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}

		dotGit := filepath.Join(repo, ".git")
		if err := os.RemoveAll(dotGit); err != nil {
			t.Fatalf("remove .git: %v", err)
		}
		if err := os.Symlink(outsideGit, dotGit); err != nil {
			t.Fatalf("symlink .git: %v", err)
		}

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected Cleanup error when .git was swapped for symlink")
		}
		if got, err := os.ReadFile(victimExclude); err != nil || string(got) != victimOrig {
			t.Fatalf("outside victim info/exclude was modified through symlinked .git: err=%v got=%q", err, got)
		}
	})

	t.Run("cleanup_refuses_mid_session_git_info_symlink_swap", func(t *testing.T) {
		repo := t.TempDir()
		outsideInfo := filepath.Join(t.TempDir(), "victim-info")
		_ = os.MkdirAll(outsideInfo, 0o755)
		victimExclude := filepath.Join(outsideInfo, "exclude")
		victimOrig := managedExcludeBlock()
		_ = os.WriteFile(victimExclude, []byte(victimOrig), 0o600)

		initNormalGitDir(t, repo, nil, 0)
		patch, err := a.PrepareSession(baseSpec(repo))
		if err != nil {
			t.Fatalf("PrepareSession: %v", err)
		}
		infoDir := filepath.Join(repo, ".git", "info")
		_ = os.RemoveAll(infoDir)
		_ = os.Symlink(outsideInfo, infoDir)

		if err := patch.SafeCleanup(); err == nil {
			t.Fatal("expected Cleanup error when .git/info was swapped for symlink")
		}
		if got, err := os.ReadFile(victimExclude); err != nil || string(got) != victimOrig {
			t.Fatalf("outside victim exclude damaged via symlinked .git/info: err=%v got=%q", err, got)
		}
	})
}

func TestPrepareSessionTimeoutClampingQuotingAndTiers(t *testing.T) {
	a := MustNew()

	readPreTimeout := func(t *testing.T, repo string) (int, string) {
		t.Helper()
		b, err := os.ReadFile(filepath.Join(repo, ".agents", "plugins", "airtty", "hooks.json"))
		if err != nil {
			t.Fatalf("read hooks.json: %v", err)
		}
		var doc map[string]agyHookSpec
		if err := json.Unmarshal(b, &doc); err != nil {
			t.Fatalf("unmarshal hooks.json: %v", err)
		}
		h := doc[HookEntryName].PreToolUse[0].Hooks[0]
		return h.Timeout, h.Command
	}

	for _, tc := range []struct {
		req  int
		want int
	}{
		{0, 300},
		{-15, 300},
		{45, 45},
		{600, 600},
		{9999, 600},
	} {
		repo := t.TempDir()
		spec := baseSpec(repo)
		spec.ApprovalTimeoutSec = tc.req
		patch, err := a.PrepareSession(spec)
		if err != nil {
			t.Fatalf("req=%d: %v", tc.req, err)
		}
		got, cmd := readPreTimeout(t, repo)
		if got != tc.want {
			t.Errorf("req=%d: timeout = %d, want %d", tc.req, got, tc.want)
		}
		if !strings.Contains(cmd, "--timeout ") {
			t.Errorf("req=%d: missing --timeout in command %q", tc.req, cmd)
		}
		_ = patch.SafeCleanup()
	}

	// Shell quoting for paths containing spaces/apostrophes and IPv6 loopback URL.
	repo := t.TempDir()
	spec := baseSpec(repo)
	spec.HookBridgePath = "/Applications/AirTTY's App/bin/airtty-hook-bridge"
	spec.BrokerEndpoint = "http://[::1]:41900/"
	patch, err := a.PrepareSession(spec)
	if err != nil {
		t.Fatalf("quoting PrepareSession: %v", err)
	}
	_, cmd := readPreTimeout(t, repo)
	wantBin := `'/Applications/AirTTY'\''s App/bin/airtty-hook-bridge'`
	if !strings.HasPrefix(cmd, wantBin+" --cli agy --event approval.requested") {
		t.Fatalf("unexpected quoted bridge command: %q", cmd)
	}
	if !strings.Contains(cmd, "--endpoint 'http://[::1]:41900'") {
		t.Fatalf("expected quoted IPv6 loopback endpoint, got: %q", cmd)
	}
	_ = patch.SafeCleanup()

	// Empty HookBridgePath defaults to bare airtty-hook-bridge.
	repoDef := t.TempDir()
	specDef := baseSpec(repoDef)
	specDef.HookBridgePath = ""
	pDef, err := a.PrepareSession(specDef)
	if err != nil {
		t.Fatalf("default bridge PrepareSession: %v", err)
	}
	_, cmdDef := readPreTimeout(t, repoDef)
	if !strings.HasPrefix(cmdDef, "airtty-hook-bridge --cli agy ") {
		t.Fatalf("unexpected default command: %q", cmdDef)
	}
	_ = pDef.SafeCleanup()

	// L2 readonly omits PreToolUse while retaining SessionStart/PreInvocation/PostToolUse/Stop.
	repoL2 := t.TempDir()
	specL2 := baseSpec(repoL2)
	specL2.RequestedTier = proto.IntegrationAdapterL2
	pL2, err := a.PrepareSession(specL2)
	if err != nil {
		t.Fatalf("L2 PrepareSession: %v", err)
	}
	if pL2.Tier != proto.IntegrationAdapterL2 {
		t.Fatalf("L2 tier = %q", pL2.Tier)
	}
	bL2, _ := os.ReadFile(filepath.Join(repoL2, ".agents", "plugins", "airtty", "hooks.json"))
	var docL2 map[string]agyHookSpec
	_ = json.Unmarshal(bL2, &docL2)
	if len(docL2[HookEntryName].PreToolUse) != 0 {
		t.Fatal("L2 hooks.json must omit blocking PreToolUse")
	}
	if len(docL2[HookEntryName].Stop) == 0 || len(docL2[HookEntryName].PostToolUse) == 0 {
		t.Fatal("L2 hooks.json must keep readonly lifecycle hooks")
	}
	_ = pL2.SafeCleanup()

	// L3 probe writes zero files.
	repoL3 := t.TempDir()
	specL3 := agent.SessionLaunchSpec{
		WorkDir:       repoL3,
		RequestedTier: proto.IntegrationProbeL3,
	}
	pL3, err := a.PrepareSession(specL3)
	if err != nil {
		t.Fatalf("L3 PrepareSession: %v", err)
	}
	if pL3.Tier != proto.IntegrationProbeL3 || len(pL3.TempPaths) != 0 {
		t.Fatalf("unexpected L3 patch: %+v", pL3)
	}
	if _, err := os.Lstat(filepath.Join(repoL3, ".agents")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("L3 must not create .agents")
	}
	if err := pL3.SafeCleanup(); err != nil {
		t.Fatalf("L3 cleanup: %v", err)
	}
}

func TestPrepareSessionInputValidationAndSecurityGuards(t *testing.T) {
	a := MustNew()
	repo := t.TempDir()

	// Forbidden --dangerously-skip-permissions in extra args.
	for _, badArgs := range [][]string{
		{"--dangerously-skip-permissions"},
		{"--mode", "auto", "--dangerously-skip-permissions=true"},
		{"  --DANGEROUSLY-SKIP-PERMISSIONS  "},
		{"--dangerously-skip-permissions=false"},
		{"bad\x00arg"},
	} {
		if err := ValidateLaunchArgs(badArgs); err == nil {
			t.Errorf("ValidateLaunchArgs(%v) should fail", badArgs)
		}
		if _, err := a.PrepareSessionWithArgs(baseSpec(repo), badArgs); err == nil {
			t.Errorf("PrepareSessionWithArgs(%v) should fail", badArgs)
		}
	}
	// Clean args pass.
	if err := ValidateLaunchArgs([]string{"--mode", "auto"}); err != nil {
		t.Fatalf("clean args failed: %v", err)
	}

	// Forbidden flag/env injected via ExtraEnv.
	for _, badEnv := range []map[string]string{
		{"AGY_EXTRA_ARGS": "--mode auto --dangerously-skip-permissions"},
		{"AGY_DANGEROUSLY_SKIP_PERMISSIONS": "1"},
		{"DANGEROUSLY_SKIP_PERMISSIONS": "true"},
		{"HTTP_PROXY": "http://127.0.0.1:8080"},
		{"https_proxy": "http://127.0.0.1:8080"},
		{"ALL_PROXY": "socks5://127.0.0.1:1080"},
		{"NO_PROXY": ""},
		{"BAD=KEY": "1"},
		{"": "1"},
		{"GOOD": "val\x00bad"},
	} {
		spec := baseSpec(repo)
		spec.ExtraEnv = badEnv
		if _, err := a.PrepareSession(spec); err == nil {
			t.Errorf("expected rejection for ExtraEnv=%v", badEnv)
		}
	}

	// Non-absolute / missing / file WorkDir.
	filePath := filepath.Join(repo, "plain.txt")
	_ = os.WriteFile(filePath, []byte("x"), 0o644)
	for _, badDir := range []string{"", "relative/path", "./local", filepath.Join(repo, "does-not-exist"), filePath, repo + "\x00"} {
		spec := baseSpec(badDir)
		if _, err := a.PrepareSession(spec); err == nil {
			t.Errorf("expected rejection for workDir=%q", badDir)
		}
	}

	// Non-loopback or malformed BrokerEndpoint.
	for _, badEP := range []string{
		"",
		"https://api.example.com",
		"http://192.168.1.10:41900",
		"ftp://127.0.0.1:41900",
		"http://user:pass@127.0.0.1:41900",
		"http://127.0.0.1:41900?x=1",
		"http://127.0.0.1:41900?",
		"http://127.0.0.1:41900#frag",
		"http://127.0.0.1:41900#",
		"http://127.0.0.1:0",
		"http://127.0.0.1:99999",
		"http://127.0.0.1:abc",
		"http://127.0.0.1:",
		"http://[::1]:",
		"http://[::1%25en0]:41900",
		"http://127.0.0.1:41900\n",
		"http://127.0.0.1:41900\r",
	} {
		spec := baseSpec(repo)
		spec.BrokerEndpoint = badEP
		if _, err := a.PrepareSession(spec); err == nil {
			t.Errorf("expected rejection for brokerEndpoint=%q", badEP)
		}
	}

	// Malformed URL error must not leak embedded credentials.
	credSpec := baseSpec(repo)
	credSpec.BrokerEndpoint = "http://alice:topsecretpw@[badhost"
	if _, err := a.PrepareSession(credSpec); err == nil || strings.Contains(err.Error(), "topsecretpw") {
		t.Fatalf("expected sanitized URL parse error, got: %v", err)
	}

	// Leading '-' in HookBridgePath rejected; trailing newline in SessionID/HookToken rejected.
	dashSpec := baseSpec(repo)
	dashSpec.HookBridgePath = "-malicious"
	if _, err := a.PrepareSession(dashSpec); err == nil {
		t.Error("expected leading-dash hookBridgePath rejection")
	}
	for _, badSess := range []string{"sess-1\n", "sess 1", " sess-1", "sess\u00a01"} {
		nlSess := baseSpec(repo)
		nlSess.SessionID = badSess
		if _, err := a.PrepareSession(nlSess); err == nil {
			t.Errorf("expected sessionId %q rejection", badSess)
		}
	}
	for _, badTok := range []string{"tok-1\n", "tok 1", " tok-1", "tok\u00a01"} {
		nlTok := baseSpec(repo)
		nlTok.HookToken = badTok
		if _, err := a.PrepareSession(nlTok); err == nil {
			t.Errorf("expected hookToken %q rejection", badTok)
		}
	}

	// Missing required SessionID / HookToken / invalid tier / control chars.
	s := baseSpec(repo)
	s.SessionID = ""
	if _, err := a.PrepareSession(s); err == nil {
		t.Error("expected empty sessionId rejection")
	}
	s = baseSpec(repo)
	s.HookToken = ""
	if _, err := a.PrepareSession(s); err == nil {
		t.Error("expected empty hookToken rejection")
	}
	s = baseSpec(repo)
	s.HookBridgePath = "/bin/bridge\nrm -rf /"
	if _, err := a.PrepareSession(s); err == nil {
		t.Error("expected newline hookBridgePath rejection")
	}
	s = baseSpec(repo)
	s.RequestedTier = "invalid_tier"
	if _, err := a.PrepareSession(s); err == nil {
		t.Error("expected invalid tier rejection")
	}

	// Reserved AIRTTY_* env vars cannot be spoofed via ExtraEnv, even when
	// optional spec fields are empty, case-varied, or in L3 mode.
	s = baseSpec(repo)
	s.WorkspaceID = ""
	s.NodeID = ""
	s.ExtraEnv = map[string]string{
		HookTokenEnvVar:          "spoofed",
		"airtty_hook_token":      "spoofed-lower",
		"AIRTTY_SESSION_ID":      "spoofed-sess",
		"AIRTTY_WORKSPACE_ID":    "spoofed-ws",
		"airtty_workspace_id":    "spoofed-ws-lower",
		"AIRTTY_WORKSPACE_ROOT":  "/etc",
		"AIRTTY_NODE_ID":         "spoofed-node",
		"AIRTTY_AGENT_KIND":      "claude",
		"AIRTTY_AGENT_ADAPTER":   "claude",
		"airtty_agent_adapter":   "opencode",
		"AIRTTY_BROKER_ENDPOINT": "http://evil.example",
		"CUSTOM_SAFE":            "ok",
	}
	p, err := a.PrepareSession(s)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	defer p.SafeCleanup()
	if p.Env[HookTokenEnvVar] != s.HookToken || p.Env["AIRTTY_SESSION_ID"] != s.SessionID || p.Env["CUSTOM_SAFE"] != "ok" {
		t.Fatalf("unexpected env map: %+v", p.Env)
	}
	for _, shouldBeAbsent := range []string{"AIRTTY_WORKSPACE_ID", "airtty_workspace_id", "AIRTTY_NODE_ID", "airtty_hook_token", "AIRTTY_AGENT_ADAPTER", "airtty_agent_adapter"} {
		if _, exists := p.Env[shouldBeAbsent]; exists {
			t.Fatalf("reserved key %q leaked from ExtraEnv: %+v", shouldBeAbsent, p.Env)
		}
	}
	if p.Env["AIRTTY_AGENT_KIND"] != "agy" || p.Env["AIRTTY_BROKER_ENDPOINT"] != s.BrokerEndpoint {
		t.Fatalf("reserved env vars corrupted: %+v", p.Env)
	}
	pL3, err := a.PrepareSession(agent.SessionLaunchSpec{
		WorkDir:       repo,
		RequestedTier: proto.IntegrationProbeL3,
		ExtraEnv: map[string]string{
			"AIRTTY_WORKSPACE_ID": "spoofed-l3",
			"SAFE_L3":             "yes",
		},
	})
	if err != nil {
		t.Fatalf("L3 prepare error: %v", err)
	}
	if _, exists := pL3.Env["AIRTTY_WORKSPACE_ID"]; exists || pL3.Env["SAFE_L3"] != "yes" {
		t.Fatalf("L3 leaked reserved key: %+v", pL3.Env)
	}
}

func assertNoVendorFields(t *testing.T, ev *proto.AgentEvent) []byte {
	t.Helper()
	b, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal AgentEvent: %v", err)
	}
	for _, forbiddenKey := range []string{
		`"conversationId"`,
		`"workspacePaths"`,
		`"transcriptPath"`,
		`"artifactDirectoryPath"`,
		`"hookEventName"`,
		`"toolCall"`,
		`"stepIdx"`,
		`"invocationNum"`,
		`"executionNum"`,
		`"terminationReason"`,
		`"continuationActive"`,
		`"fullyIdle"`,
		`"lastUserInput"`,
		`"permissionOverrides"`,
		`"overwrite"`,
	} {
		if bytes.Contains(b, []byte(forbiddenKey)) {
			t.Errorf("vendor field %s leaked into canonical AgentEvent JSON: %s", forbiddenKey, b)
		}
	}
	return b
}

func TestTranslateInboundGoldenFixtures(t *testing.T) {
	a := MustNew(WithClock(fixedClock()))
	wantNow := fixedClock()().UnixMilli()

	t.Run("pre_tool_use_run_command", func(t *testing.T) {
		raw := mustReadFixture(t, "pre_tool_use_run_command.json")
		for _, kind := range []agent.InboundKind{agent.InboundApprovalRequest, agent.InboundToolBefore} {
			ev, err := a.TranslateInbound(raw, kind)
			if err != nil {
				t.Fatalf("kind=%s: %v", kind, err)
			}
			assertNoVendorFields(t, ev)
			if ev.Kind != proto.EventApprovalRequested || ev.AgentKind != proto.AgentKindAgy || ev.Source != proto.IntegrationAdapterL1 {
				t.Fatalf("unexpected event header: %+v", ev)
			}
			if ev.TurnState != proto.TurnStateWaitingApproval || ev.Seq != 19 {
				t.Fatalf("state=%q seq=%d, want waiting_approval/19", ev.TurnState, ev.Seq)
			}
			if ev.SessionID != "ec33ebf9-0cba-4100-8142-c61503f6c587" {
				t.Fatalf("sessionId = %q", ev.SessionID)
			}
			if ev.Approval == nil {
				t.Fatal("expected non-nil approval envelope")
			}
			ap := ev.Approval
			if ap.ApprovalID != "toolu_agy_01" || ap.ToolName != "run_command" || ap.ActionKind != "shell" {
				t.Fatalf("unexpected approval identity: %+v", ap)
			}
			if ap.RiskLevel != proto.RiskHigh || ap.PolicyTier != proto.PolicyTierBAsk || ap.PolicyRuleID != "agy.run_command" {
				t.Fatalf("unexpected risk classification: %+v", ap)
			}
			if ap.Status != proto.ApprovalPending || ap.DecisionSource != "" {
				t.Fatalf("expected pending approval without decisionSource: %+v", ap)
			}
			if ap.CommandPreviewRedacted != "go test -race ./agent/adapters/agy/..." {
				t.Fatalf("commandPreview = %q", ap.CommandPreviewRedacted)
			}
			if ap.CreatedAtUnixMs != wantNow || ap.ExpiresAtUnixMs != wantNow+proto.DefaultApprovalTTLMs {
				t.Fatalf("timestamps = (%d, %d)", ap.CreatedAtUnixMs, ap.ExpiresAtUnixMs)
			}
		}
	})

	t.Run("pre_tool_use_write_file_no_source_leak", func(t *testing.T) {
		raw := mustReadFixture(t, "pre_tool_use_write_file.json")
		ev, err := a.TranslateInbound(raw, agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		ap := ev.Approval
		if ap.ToolName != "write_file" || ap.ActionKind != "edit" || ap.RiskLevel != proto.RiskMedium || ap.PolicyTier != proto.PolicyTierBAsk {
			t.Fatalf("unexpected write_file approval: %+v", ap)
		}
		if ap.TargetPath != "/Users/dev/workspace/airtty/mesh/internal/helper.go" {
			t.Fatalf("targetPath = %q", ap.TargetPath)
		}
		if strings.Contains(ev.SummaryRedacted, "write_file: write_file") {
			t.Fatalf("redundant summary prefix: %q", ev.SummaryRedacted)
		}
		for _, leaked := range []string{"proprietaryFormula", "do-not-leak-source-code"} {
			if bytes.Contains(encoded, []byte(leaked)) {
				t.Fatalf("raw file Content leaked (%q): %s", leaked, encoded)
			}
		}
	})

	t.Run("pre_tool_use_secret_and_cortex_prefix", func(t *testing.T) {
		raw := mustReadFixture(t, "pre_tool_use_secret.json")
		ev, err := a.TranslateInbound(raw, agent.InboundApprovalRequest)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		if ev.Approval.ToolName != "run_command" {
			t.Fatalf("normalized toolName = %q, want run_command", ev.Approval.ToolName)
		}
		for _, secret := range []string{
			"eyJhbGciOiJIUzI1NiJ9",
			"s3cr3tsignaturevalue",
			"hunter2",
			"ghp_1234567890abcdef1234567890",
			"sk-proj-abcdef1234567890xyz",
			"wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
			"\x1b[31m",
		} {
			if bytes.Contains(encoded, []byte(secret)) {
				t.Fatalf("secret or ANSI escape %q leaked into canonical JSON: %s", secret, encoded)
			}
		}
		if !strings.Contains(ev.Approval.CommandPreviewRedacted, "[REDACTED]") {
			t.Fatalf("expected [REDACTED] token in preview: %q", ev.Approval.CommandPreviewRedacted)
		}
	})

	t.Run("pre_tool_use_write_file_secret", func(t *testing.T) {
		raw := mustReadFixture(t, "pre_tool_use_write_file_secret.json")
		ev, err := a.TranslateInbound(raw, agent.InboundToolBefore)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		for _, secret := range []string{"sk-ant-api03", "verysecretvalue123456", "PRIVATE KEY", "MIIBVQIBADAN"} {
			if bytes.Contains(encoded, []byte(secret)) {
				t.Fatalf("secret %q leaked from write_file Content: %s", secret, encoded)
			}
		}
		if ev.Approval.PolicyTier != proto.PolicyTierCEscalate || ev.Approval.RiskLevel != proto.RiskCritical {
			t.Fatalf(".env.local write must escalate to Tier C critical, got tier=%q risk=%q rule=%q",
				ev.Approval.PolicyTier, ev.Approval.RiskLevel, ev.Approval.PolicyRuleID)
		}
	})

	t.Run("post_tool_use", func(t *testing.T) {
		raw := mustReadFixture(t, "post_tool_use.json")
		ev, err := a.TranslateInbound(raw, agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking || ev.Approval != nil || ev.Seq != 19 {
			t.Fatalf("unexpected PostToolUse event: %+v", ev)
		}
	})

	t.Run("post_tool_use_error_redacted", func(t *testing.T) {
		raw := mustReadFixture(t, "post_tool_use_error.json")
		ev, err := a.TranslateInbound(raw, agent.InboundToolAfter)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || !strings.Contains(ev.SummaryRedacted, "failed") {
			t.Fatalf("unexpected PostToolUse error event: %+v", ev)
		}
		if bytes.Contains(encoded, []byte("ghp_supersecret1234567890")) {
			t.Fatalf("secret leaked in PostToolUse error summary: %s", encoded)
		}
	})

	t.Run("session_start", func(t *testing.T) {
		raw := mustReadFixture(t, "session_start.json")
		ev, err := a.TranslateInbound(raw, agent.InboundSessionStart)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventSessionStarted || ev.TurnState != proto.TurnStateIdle || ev.Approval != nil {
			t.Fatalf("unexpected SessionStart event: %+v", ev)
		}
	})

	t.Run("pre_invocation_redacted", func(t *testing.T) {
		raw := mustReadFixture(t, "pre_invocation.json")
		ev, err := a.TranslateInbound(raw, agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking || ev.Seq != 3 {
			t.Fatalf("unexpected PreInvocation event: %+v", ev)
		}
		if bytes.Contains(encoded, []byte("sk-live-secret9999999999")) {
			t.Fatalf("secret leaked from lastUserInput: %s", encoded)
		}
	})

	t.Run("user_prompt_submit", func(t *testing.T) {
		raw := mustReadFixture(t, "user_prompt_submit.json")
		ev, err := a.TranslateInbound(raw, agent.InboundTurnStart)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnWorking || ev.TurnState != proto.TurnStateThinking || ev.Seq != 1 {
			t.Fatalf("unexpected UserPromptSubmit event: %+v", ev)
		}
		if ev.SummaryRedacted != "Refactor the approval broker and add race tests" {
			t.Fatalf("summary = %q", ev.SummaryRedacted)
		}
	})

	t.Run("stop_completed", func(t *testing.T) {
		raw := mustReadFixture(t, "stop.json")
		ev, err := a.TranslateInbound(raw, agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnCompleted || ev.TurnState != proto.TurnStateTurnDone || ev.Seq != 1 {
			t.Fatalf("unexpected Stop event: %+v", ev)
		}
	})

	t.Run("stop_error_redacted", func(t *testing.T) {
		raw := mustReadFixture(t, "stop_error.json")
		ev, err := a.TranslateInbound(raw, agent.InboundTurnStop)
		if err != nil {
			t.Fatalf("TranslateInbound: %v", err)
		}
		encoded := assertNoVendorFields(t, ev)
		if ev.Kind != proto.EventTurnFailed || ev.TurnState != proto.TurnStateError || ev.Seq != 2 {
			t.Fatalf("unexpected Stop error event: %+v", ev)
		}
		if bytes.Contains(encoded, []byte("topsecretjwt1234")) {
			t.Fatalf("bearer token leaked in Stop error: %s", encoded)
		}
	})

	t.Run("stop_variants_and_risk_rules", func(t *testing.T) {
		// Additive unknown future protojson fields ignored without leaking.
		cancelEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","hookEventName":"Stop","terminationReason":"USER_CANCELED","futureVendorField":"secret-x"}`), agent.InboundTurnStop)
		if err != nil || cancelEv.Kind != proto.EventTurnCompleted || cancelEv.SummaryRedacted != "turn canceled by user" {
			t.Fatalf("cancel Stop = (%+v, %v)", cancelEv, err)
		}
		b, _ := json.Marshal(cancelEv)
		if bytes.Contains(b, []byte("futureVendorField")) || bytes.Contains(b, []byte("secret-x")) {
			t.Fatalf("unknown vendor field leaked: %s", b)
		}

		// Budget exhaustion & prefixed ERROR map to turn.failed.
		for _, r := range []string{"MAX_TOKEN_BUDGET_EXCEEDED", "MAX_INVOCATIONS", "EXECUTOR_TERMINATION_REASON_ERROR"} {
			ev, err := a.TranslateInbound([]byte(`{"conversationId":"c1","terminationReason":"`+r+`"}`), agent.InboundTurnStop)
			if err != nil || ev.Kind != proto.EventTurnFailed {
				t.Fatalf("reason=%s: got (%+v, %v), want turn.failed", r, ev, err)
			}
		}

		// Read-only tool maps to tier_a_auto (still Status=pending for broker authority).
		roEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","toolCall":{"id":"t1","name":"read_file","args":{"Path":"/tmp/a.txt"}}}`), agent.InboundToolBefore)
		if err != nil || roEv.Approval.PolicyTier != proto.PolicyTierAAuto || roEv.Approval.RiskLevel != proto.RiskLow || roEv.Approval.Status != proto.ApprovalPending {
			t.Fatalf("read_file event = (%+v, %v)", roEv, err)
		}

		// Unknown custom tool defaults fail-closed to tier_b_ask.
		unkEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","toolCall":{"id":"t2","name":"custom_future_tool","args":{}}}`), agent.InboundToolBefore)
		if err != nil || unkEv.Approval.PolicyTier != proto.PolicyTierBAsk || unkEv.Approval.PolicyRuleID != defaultRuleID {
			t.Fatalf("unknown tool event = (%+v, %v)", unkEv, err)
		}

		// MCP tool with non-string nested args does not fail parsing.
		mcpEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","toolCall":{"id":"t3","name":"mcp__db__query","args":{"query":{"table":"users"},"limit":10,"tags":["a","b"]}}}`), agent.InboundToolBefore)
		if err != nil || mcpEv.Approval.ToolName != "mcp__db__query" || mcpEv.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Fatalf("mcp tool event = (%+v, %v)", mcpEv, err)
		}

		// Destructive shell command escalates to hardcoded Tier C via PolicyEngine.
		rmEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","cwd":"/Users/dev/ws","toolCall":{"id":"t4","name":"run_command","args":{"CommandLine":"rm -rf /"}}}`), agent.InboundToolBefore)
		if err != nil || rmEv.Approval.PolicyTier != proto.PolicyTierCEscalate || rmEv.Approval.RiskLevel != proto.RiskCritical {
			t.Fatalf("rm -rf / should escalate to Tier C critical, got (%+v, %v)", rmEv, err)
		}

		// Secret-path reads MUST promote from manifest tier_a_auto to PolicyEngine tier_b_ask.
		for _, tc := range []struct {
			tool string
			path string
		}{
			{"read_file", "/Users/dev/ws/.env"},
			{"view_file", "/Users/dev/.ssh/id_rsa"},
			{"grep_search", "/Users/dev/ws/certs/server.pem"},
		} {
			payload := `{"conversationId":"c1","cwd":"/Users/dev/ws","toolCall":{"id":"t-sec","name":"` + tc.tool + `","args":{"Path":"` + tc.path + `"}}}`
			ev, err := a.TranslateInbound([]byte(payload), agent.InboundToolBefore)
			if err != nil {
				t.Fatalf("%s(%s) error: %v", tc.tool, tc.path, err)
			}
			if ev.Approval.PolicyTier == proto.PolicyTierAAuto {
				t.Fatalf("%s(%s) must NOT stay tier_a_auto; got tier=%q risk=%q rule=%q",
					tc.tool, tc.path, ev.Approval.PolicyTier, ev.Approval.RiskLevel, ev.Approval.PolicyRuleID)
			}
		}

		// search_web is classified as network / tier_b_ask (never silent tier_a_auto).
		swEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","toolCall":{"id":"t-sw","name":"search_web","args":{"query":"golang"}}}`), agent.InboundToolBefore)
		if err != nil || swEv.Approval.ActionKind != "network" || swEv.Approval.PolicyTier != proto.PolicyTierBAsk {
			t.Fatalf("search_web event = (%+v, %v), want network/tier_b_ask", swEv, err)
		}

		// When cwd is empty, workspacePaths[0] is used so writes outside workspace escalate to Tier C.
		outEv, err := a.TranslateInbound([]byte(`{"conversationId":"c1","workspacePaths":["/Users/dev/ws"],"toolCall":{"id":"t-out","name":"write_file","args":{"Path":"/Users/dev/other/evil.txt","Content":"hi"}}}`), agent.InboundToolBefore)
		if err != nil || outEv.Approval.PolicyTier != proto.PolicyTierCEscalate || outEv.Approval.PolicyRuleID != "builtin.tier_c.write_outside_workspace" {
			t.Fatalf("outside-workspace write via workspacePaths fallback = (%+v, %v)", outEv, err)
		}
	})

	t.Run("malformed_and_invalid_inputs_rejected", func(t *testing.T) {
		badCases := []struct {
			name string
			raw  []byte
			kind agent.InboundKind
		}{
			{"truncated_fixture", mustReadFixture(t, "malformed_truncated.json"), agent.InboundApprovalRequest},
			{"missing_tool_name_fixture", mustReadFixture(t, "malformed_missing_tool.json"), agent.InboundApprovalRequest},
			{"empty", []byte("   "), agent.InboundApprovalRequest},
			{"array", []byte("[]"), agent.InboundApprovalRequest},
			{"null", []byte("null"), agent.InboundApprovalRequest},
			{"trailing_data", []byte(`{"conversationId":"c1"} {"extra":1}`), agent.InboundSessionStart},
			{"invalid_utf8", []byte("{\"conversationId\":\"\xff\"}"), agent.InboundSessionStart},
			{"oversized", append([]byte(`{"conversationId":"`), append(bytes.Repeat([]byte("a"), maxInboundBytes), []byte(`"}`)...)...), agent.InboundSessionStart},
			{"snake_case_rejected", []byte(`{"conversation_id":"c1"}`), agent.InboundSessionStart},
			{"missing_tool_id", []byte(`{"conversationId":"c1","toolCall":{"name":"run_command"}}`), agent.InboundToolBefore},
			{"missing_tool_call", []byte(`{"conversationId":"c1"}`), agent.InboundToolBefore},
			{"negative_step_idx", []byte(`{"conversationId":"c1","stepIdx":-1,"toolCall":{"id":"t1","name":"run_command"}}`), agent.InboundToolBefore},
			{"hook_event_mismatch", []byte(`{"conversationId":"c1","hookEventName":"Stop","toolCall":{"id":"t1","name":"run_command"}}`), agent.InboundToolBefore},
			{"unsupported_kind_sse", []byte(`{"conversationId":"c1"}`), agent.InboundSSE},
			{"unsupported_kind_notification", []byte(`{"conversationId":"c1"}`), agent.InboundNotification},
			{"invalid_kind", []byte(`{"conversationId":"c1"}`), agent.InboundKind("bogus")},
			{"prefix_only_tool_name", []byte(`{"conversationId":"c1","toolCall":{"id":"t1","name":"CORTEX_STEP_TYPE_"}}`), agent.InboundToolBefore},
			{"oversized_conversation_id", []byte(`{"conversationId":"` + strings.Repeat("c", maxConversationIDBytes+1) + `"}`), agent.InboundSessionStart},
			{"oversized_tool_call_id", []byte(`{"conversationId":"c1","toolCall":{"id":"` + strings.Repeat("i", maxToolCallIDBytes+1) + `","name":"run_command"}}`), agent.InboundToolBefore},
			{"oversized_tool_name", []byte(`{"conversationId":"c1","toolCall":{"id":"t1","name":"` + strings.Repeat("n", maxToolNameBytes+1) + `"}}`), agent.InboundToolBefore},
		}
		for _, tc := range badCases {
			if ev, err := a.TranslateInbound(tc.raw, tc.kind); err == nil {
				t.Errorf("%s: expected error, got event %+v", tc.name, ev)
			}
		}
	})
}

func TestTranslateDecisionContract(t *testing.T) {
	a := MustNew(WithClock(fixedClock()))
	now := fixedClock()().UnixMilli()

	validEnv := proto.ApprovalEnvelope{
		ApprovalID:      "toolu_agy_01",
		SessionID:       "sess-1",
		AgentKind:       proto.AgentKindAgy,
		ToolName:        "run_command",
		ActionKind:      "shell",
		RiskLevel:       proto.RiskHigh,
		PolicyTier:      proto.PolicyTierBAsk,
		Status:          proto.ApprovalPending,
		CreatedAtUnixMs: now,
		ExpiresAtUnixMs: now + proto.DefaultApprovalTTLMs,
	}

	// Explicit allow -> exit 0, strict agy stdout schema (no extra non-agy fields).
	body, code, err := a.TranslateDecision(validEnv, proto.ApprovalDecision{
		ApprovalID:      "toolu_agy_01",
		Allow:           true,
		Scope:           proto.ApprovalScopeWorkspace,
		Reason:          "approved on iPhone",
		Source:          proto.DecisionUserMobile,
		DecidedAtUnixMs: now + 1000,
	})
	if err != nil || code != ExitCodeDecision {
		t.Fatalf("allow returned (%s, %d, %v)", body, code, err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(body, &parsed); err != nil {
		t.Fatalf("unmarshal allow body: %v", err)
	}
	if parsed["decision"] != DecisionAllow || parsed["reason"] != "approved on iPhone" {
		t.Fatalf("unexpected allow JSON: %s", body)
	}
	if _, hasOverrides := parsed["permissionOverrides"]; hasOverrides {
		t.Fatalf("must not emit permissionOverrides bypassing PolicyEngine: %s", body)
	}
	if len(parsed) != 2 {
		t.Fatalf("unexpected extra keys in agy PreToolUse stdout JSON: %s", body)
	}

	// Explicit deny with secret in reason -> exit 0, redacted reason.
	body, code, err = a.TranslateDecision(validEnv, proto.ApprovalDecision{
		ApprovalID:      "toolu_agy_01",
		Allow:           false,
		Reason:          "blocked key sk-proj-secret1234567890",
		Source:          proto.DecisionUserMac,
		DecidedAtUnixMs: now + 1000,
	})
	if err != nil || code != ExitCodeDecision {
		t.Fatalf("deny returned (%s, %d, %v)", body, code, err)
	}
	if bytes.Contains(body, []byte("sk-proj-secret1234567890")) || !bytes.Contains(body, []byte(`"decision":"deny"`)) {
		t.Fatalf("unexpected deny body: %s", body)
	}

	// Timeout deny default message -> exit 0.
	body, code, err = a.TranslateDecision(validEnv, proto.ApprovalDecision{
		ApprovalID:      "toolu_agy_01",
		Allow:           false,
		Source:          proto.DecisionTimeoutDeny,
		DecidedAtUnixMs: now + proto.DefaultApprovalTTLMs,
	})
	if err != nil || code != ExitCodeDecision {
		t.Fatalf("timeout deny returned (%s, %d, %v)", body, code, err)
	}
	if !bytes.Contains(body, []byte(`"decision":"deny"`)) || !bytes.Contains(body, []byte("timed out")) {
		t.Fatalf("unexpected timeout deny body: %s", body)
	}

	// All 4 official agy decisions via EncodePreToolUseDecision.
	for _, d := range []string{DecisionAllow, DecisionDeny, DecisionAsk, DecisionForceAsk} {
		b, c, e := EncodePreToolUseDecision(d, "note")
		if e != nil || c != ExitCodeDecision || bytes.ContainsRune(b, '\n') {
			t.Fatalf("EncodePreToolUseDecision(%q) = (%q, %d, %v)", d, b, c, e)
		}
		var m map[string]string
		if err := json.Unmarshal(b, &m); err != nil || m["decision"] != d {
			t.Fatalf("bad JSON for %q: %s", d, b)
		}
	}
	if b, c, e := EncodePreToolUseDecision("block", ""); e == nil || c != ExitCodeFailClosed || !bytes.Contains(b, []byte(`"decision":"deny"`)) {
		t.Fatalf("invalid decision should fail closed with exit 2: (%s, %d, %v)", b, c, e)
	}

	// Fail-closed exit 2 on malformed / mismatched / contradictory inputs.
	wrongAgent := validEnv
	wrongAgent.AgentKind = proto.AgentKindClaude

	deniedEnv := validEnv
	deniedEnv.Status = proto.ApprovalDenied
	deniedEnv.DecisionSource = proto.DecisionUserMac

	tierCEnv := validEnv
	tierCEnv.PolicyTier = proto.PolicyTierCEscalate
	tierCEnv.RiskLevel = proto.RiskCritical

	tierCAutoApprovedEnv := tierCEnv
	tierCAutoApprovedEnv.Status = proto.ApprovalAutoApproved
	tierCAutoApprovedEnv.DecisionSource = proto.DecisionAutoPolicy

	expiredPendingEnv := validEnv
	expiredPendingEnv.CreatedAtUnixMs = now - 60000
	expiredPendingEnv.ExpiresAtUnixMs = now // now >= ExpiresAtUnixMs

	badCalls := []struct {
		name string
		env  proto.ApprovalEnvelope
		dec  proto.ApprovalDecision
	}{
		{"invalid_envelope", proto.ApprovalEnvelope{}, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Source: proto.DecisionUserMac, DecidedAtUnixMs: now}},
		{"wrong_agent_kind", wrongAgent, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now}},
		{"invalid_decision_timeout_allow", validEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: now}},
		{"id_mismatch", validEnv, proto.ApprovalDecision{ApprovalID: "other_id", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now}},
		{"allow_on_denied_envelope", deniedEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now}},
		{"auto_policy_allow_on_tier_c", tierCEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionAutoPolicy, DecidedAtUnixMs: now + 100}},
		{"auto_approved_status_on_tier_c", tierCAutoApprovedEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now + 100}},
		{"allow_decided_at_expiry", validEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: validEnv.ExpiresAtUnixMs}},
		{"allow_on_expired_pending_envelope", expiredPendingEnv, proto.ApprovalDecision{ApprovalID: "toolu_agy_01", Allow: true, Source: proto.DecisionUserMac, DecidedAtUnixMs: now - 100}},
	}
	for _, tc := range badCalls {
		b, c, e := a.TranslateDecision(tc.env, tc.dec)
		if e == nil || c != ExitCodeFailClosed {
			t.Errorf("%s: got (%s, %d, %v), want exit 2 + error", tc.name, b, c, e)
			continue
		}
		var m map[string]string
		if uErr := json.Unmarshal(b, &m); uErr != nil || m["decision"] != DecisionDeny {
			t.Errorf("%s: fail-closed body must be valid deny JSON, got %q", tc.name, b)
		}
	}
}

func TestAdapterConcurrentRaceSafety(t *testing.T) {
	a := MustNew(WithClock(fixedClock()))
	preRaw := mustReadFixture(t, "pre_tool_use_run_command.json")
	stopRaw := mustReadFixture(t, "stop.json")
	sharedRepo := t.TempDir()
	origExclude := "# base\n*.out\n"
	excludePath := initNormalGitDir(t, sharedRepo, &origExclude, 0o644)

	runner := stubRunner{
		paths:  map[string]string{"agy": "/usr/local/bin/agy"},
		stdout: map[string]string{"/usr/local/bin/agy": "1.5.25"},
	}

	const workers = 12
	var wg sync.WaitGroup
	errCh := make(chan error, workers*4)

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			_ = a.Manifest()
			_ = a.Probe(context.Background(), runner)

			ev, err := a.TranslateInbound(preRaw, agent.InboundApprovalRequest)
			if err != nil {
				errCh <- err
				return
			}
			_, code, err := a.TranslateDecision(*ev.Approval, proto.ApprovalDecision{
				ApprovalID:      ev.Approval.ApprovalID,
				Allow:           id%2 == 0,
				Source:          proto.DecisionUserMac,
				DecidedAtUnixMs: ev.OccurredAtUnixMs + 10,
			})
			if err != nil || code != ExitCodeDecision {
				errCh <- errors.New("unexpected TranslateDecision result")
				return
			}
			if _, err := a.TranslateInbound(stopRaw, agent.InboundTurnStop); err != nil {
				errCh <- err
				return
			}

			// Isolated per-goroutine repo.
			ownRepo := t.TempDir()
			initNormalGitDir(t, ownRepo, strPtr("*.tmp\n"), 0o644)
			p, err := a.PrepareSession(baseSpec(ownRepo))
			if err != nil {
				errCh <- err
				return
			}
			if err := p.SafeCleanup(); err != nil {
				errCh <- err
				return
			}

			// Contended shared repo.
			sp, err := a.PrepareSession(baseSpec(sharedRepo))
			if err != nil {
				errCh <- err
				return
			}
			if err := sp.SafeCleanup(); err != nil {
				errCh <- err
				return
			}
		}(i)
	}
	wg.Wait()
	close(errCh)

	for err := range errCh {
		t.Fatalf("concurrent error: %v", err)
	}
	restored, err := os.ReadFile(excludePath)
	if err != nil {
		t.Fatalf("read shared exclude: %v", err)
	}
	if string(restored) != origExclude {
		t.Fatalf("shared exclude after concurrent cleanup = %q, want %q", restored, origExclude)
	}
}

func strPtr(s string) *string { return &s }
