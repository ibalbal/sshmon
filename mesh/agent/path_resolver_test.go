package agent

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
)

func makeExecFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestPathEnrichedPrecedenceAndDedup(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix PATH layout test")
	}
	home := t.TempDir()
	base := "/custom/first:/usr/bin:/opt/homebrew/bin:/usr/bin:/bad\nentry"
	got := EnrichedPATH(base, home)
	parts := strings.Split(got, ":")

	if len(parts) < 10 {
		t.Fatalf("expected enriched PATH entries, got %v", parts)
	}
	if parts[0] != "/custom/first" || parts[1] != "/usr/bin" || parts[2] != "/opt/homebrew/bin" {
		t.Fatalf("basePath precedence broken: got prefix %v", parts[:3])
	}

	seen := map[string]int{}
	for _, p := range parts {
		seen[p]++
		if seen[p] > 1 {
			t.Fatalf("duplicate PATH entry %q in %v", p, parts)
		}
		if strings.ContainsAny(p, "\n\r\x00") {
			t.Fatalf("control char leaked in PATH entry %q", p)
		}
	}

	required := []string{
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
		filepath.Join(home, ".local", "bin"),
		filepath.Join(home, ".npm-global", "bin"),
		filepath.Join(home, ".pnpm"),
		filepath.Join(home, "Library", "pnpm"),
		filepath.Join(home, ".bun", "bin"),
		filepath.Join(home, ".volta", "bin"),
		filepath.Join(home, ".local", "share", "mise", "shims"),
		filepath.Join(home, ".asdf", "shims"),
		filepath.Join(home, ".cargo", "bin"),
		filepath.Join(home, "go", "bin"),
	}
	for _, want := range required {
		if seen[want] != 1 {
			t.Errorf("missing expected candidate dir %q in %v", want, parts)
		}
	}
}

func TestPathEnrichedNVMSemverOrderingAndAliasDefault(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix nvm/fnm layout test")
	}
	home := t.TempDir()
	for _, ver := range []string{"v18.19.1", "v20.9.0", "v22.2.0", "v22.12.0"} {
		if err := os.MkdirAll(filepath.Join(home, ".nvm", "versions", "node", ver, "bin"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for _, ver := range []string{"v18.1.0", "v22.5.0", "v20.11.0"} {
		if err := os.MkdirAll(filepath.Join(home, ".fnm", "node-versions", ver, "installation", "bin"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.MkdirAll(filepath.Join(home, "Library", "Application Support", "fnm", "node-versions", "v23.1.0", "installation", "bin"), 0o755); err != nil {
		t.Fatal(err)
	}

	// Without alias/default: strict semver descending (v22.12.0 > v22.2.0 > v20.9.0 > v18.19.1).
	enriched := EnrichedPATH("/usr/bin:/bin", home)
	indexOf := func(sub string) int {
		for i, p := range strings.Split(enriched, ":") {
			if p == sub {
				return i
			}
		}
		return -1
	}
	nvmBin := func(v string) string { return filepath.Join(home, ".nvm", "versions", "node", v, "bin") }
	i2212 := indexOf(nvmBin("v22.12.0"))
	i222 := indexOf(nvmBin("v22.2.0"))
	i209 := indexOf(nvmBin("v20.9.0"))
	i1819 := indexOf(nvmBin("v18.19.1"))
	if !(i2212 > 0 && i2212 < i222 && i222 < i209 && i209 < i1819) {
		t.Fatalf("unexpected NVM semver ordering: v22.12.0=%d v22.2.0=%d v20.9.0=%d v18.19.1=%d", i2212, i222, i209, i1819)
	}

	fnmBin := func(v string) string { return filepath.Join(home, ".fnm", "node-versions", v, "installation", "bin") }
	if !(indexOf(fnmBin("v22.5.0")) < indexOf(fnmBin("v20.11.0")) && indexOf(fnmBin("v20.11.0")) < indexOf(fnmBin("v18.1.0"))) {
		t.Fatalf("unexpected FNM semver ordering in %s", enriched)
	}
	macFNM := filepath.Join(home, "Library", "Application Support", "fnm", "node-versions", "v23.1.0", "installation", "bin")
	if indexOf(macFNM) < 0 {
		t.Fatalf("missing macOS Application Support fnm dir %s", macFNM)
	}

	// With alias/default pinning 20.9.0: v20.9.0 moves before v22.12.0 without duplicates.
	aliasDir := filepath.Join(home, ".nvm", "alias")
	if err := os.MkdirAll(aliasDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(aliasDir, "default"), []byte("20.9.0\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	enriched = EnrichedPATH("/usr/bin:/bin", home)
	if !(indexOf(nvmBin("v20.9.0")) < indexOf(nvmBin("v22.12.0"))) {
		t.Fatalf("expected nvm alias/default v20.9.0 ahead of v22.12.0: %s", enriched)
	}

	// Chained alias with major prefix (default -> lts/jod -> 22 -> v22.12.0).
	if err := os.MkdirAll(filepath.Join(aliasDir, "lts"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(aliasDir, "lts", "jod"), []byte("22\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(aliasDir, "default"), []byte("lts/jod\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	enriched = EnrichedPATH("/usr/bin:/bin", home)
	if !(indexOf(nvmBin("v22.12.0")) < indexOf(nvmBin("v22.2.0"))) {
		t.Fatalf("expected chained alias lts/jod to pick v22.12.0 first: %s", enriched)
	}

	// Path traversal in alias/default is ignored safely.
	if err := os.WriteFile(filepath.Join(aliasDir, "default"), []byte("../../etc/passwd\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	enriched = EnrichedPATH("/usr/bin:/bin", home)
	if !(indexOf(nvmBin("v22.12.0")) < indexOf(nvmBin("v20.9.0"))) {
		t.Fatalf("expected traversal alias to be ignored safely: %s", enriched)
	}
}

func TestPathResolveBinaryStrippedPATHAndEdgeCases(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix executable permission test")
	}
	home := t.TempDir()
	// Install fake claude in v18.19.1, v20.9.0, v22.12.0 and leave v22.21.1 without claude.
	for _, ver := range []string{"v18.19.1", "v20.9.0", "v22.12.0"} {
		makeExecFile(t, filepath.Join(home, ".nvm", "versions", "node", ver, "bin", "claude-fake"), "#!/bin/sh\necho "+ver+"\n")
	}
	if err := os.MkdirAll(filepath.Join(home, ".nvm", "versions", "node", "v22.21.1", "bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	makeExecFile(t, filepath.Join(home, ".local", "bin", "agy-fake"), "#!/bin/sh\necho 2.0.0\n")

	// Directory named like a binary must be rejected.
	if err := os.MkdirAll(filepath.Join(home, ".local", "bin", "dir-fake"), 0o755); err != nil {
		t.Fatal(err)
	}
	// Non-executable regular file must be rejected.
	if err := os.WriteFile(filepath.Join(home, ".local", "bin", "noexec-fake"), []byte("data"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Broken symlink must be rejected; valid symlink must be accepted.
	if err := os.Symlink("/nonexistent/target", filepath.Join(home, ".local", "bin", "broken-fake")); err != nil {
		t.Fatal(err)
	}
	realTarget := filepath.Join(home, "opt", "real-tool")
	makeExecFile(t, realTarget, "#!/bin/sh\necho ok\n")
	linkPath := filepath.Join(home, ".local", "bin", "link-fake")
	if err := os.Symlink(realTarget, linkPath); err != nil {
		t.Fatal(err)
	}

	var shellCalls atomic.Int32
	cfg := pathResolverConfig{
		goos:        runtime.GOOS,
		pathListSep: ":",
		getenv: func(k string) string {
			if k == "PATH" {
				return "/usr/bin:/bin:/usr/sbin:/sbin"
			}
			return ""
		},
		userHomeDir: func() (string, error) { return home, nil },
		stat:        os.Stat,
		readDir:     os.ReadDir,
		readFile:    os.ReadFile,
		loginShellPath: func(_, _ string) string {
			shellCalls.Add(1)
			return ""
		},
	}

	gotClaude, err := cfg.resolveBinaryPath("claude-fake")
	wantClaude := filepath.Join(home, ".nvm", "versions", "node", "v22.12.0", "bin", "claude-fake")
	if err != nil || gotClaude != wantClaude {
		t.Fatalf("resolveBinaryPath(claude-fake) = (%q, %v), want (%q, nil)", gotClaude, err, wantClaude)
	}
	gotAgy, err := cfg.resolveBinaryPath("agy-fake")
	wantAgy := filepath.Join(home, ".local", "bin", "agy-fake")
	if err != nil || gotAgy != wantAgy {
		t.Fatalf("resolveBinaryPath(agy-fake) = (%q, %v), want (%q, nil)", gotAgy, err, wantAgy)
	}
	gotLink, err := cfg.resolveBinaryPath("link-fake")
	if err != nil || gotLink != linkPath {
		t.Fatalf("resolveBinaryPath(link-fake) = (%q, %v), want (%q, nil)", gotLink, err, linkPath)
	}
	if shellCalls.Load() != 0 {
		t.Fatalf("expected 0 login-shell probes when binaries found in candidate dirs, got %d", shellCalls.Load())
	}

	for _, bad := range []string{"", "   ", "bad\x00name", "dir-fake", "noexec-fake", "broken-fake"} {
		if p, err := cfg.resolveBinaryPath(bad); err == nil {
			t.Errorf("expected failure for %q, got %q", bad, p)
		}
	}
}

func TestPathResolveBinaryLoginShellFallbackAndDisableFlag(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix login shell probe test")
	}
	home := t.TempDir()
	customDir := filepath.Join(home, "custom-shell-only-bin")
	makeExecFile(t, filepath.Join(customDir, "mystery-cli"), "#!/bin/sh\necho 1.0.0\n")

	var shellCalls atomic.Int32
	disabled := "1"
	cfg := pathResolverConfig{
		goos:        runtime.GOOS,
		pathListSep: ":",
		getenv: func(k string) string {
			switch k {
			case "PATH":
				return "/usr/bin:/bin"
			case DisableLoginShellProbeEnv:
				return disabled
			default:
				return ""
			}
		},
		userHomeDir: func() (string, error) { return home, nil },
		stat:        os.Stat,
		readDir:     os.ReadDir,
		readFile:    os.ReadFile,
		loginShellPath: func(_, _ string) string {
			shellCalls.Add(1)
			raw := "Welcome MOTD noise!\n" + loginShellPathBegin + "relative/dir:" + customDir + ":/usr/bin" + loginShellPathEnd + "\ntrailing"
			return extractSanitizedShellPATH(raw, ":")
		},
	}

	if _, err := cfg.resolveBinaryPath("mystery-cli"); err == nil {
		t.Fatal("expected not found when login-shell probe disabled")
	}
	if shellCalls.Load() != 0 {
		t.Fatalf("expected 0 login-shell calls when %s=1, got %d", DisableLoginShellProbeEnv, shellCalls.Load())
	}

	disabled = ""
	got, err := cfg.resolveBinaryPath("mystery-cli")
	want := filepath.Join(customDir, "mystery-cli")
	if err != nil || got != want {
		t.Fatalf("expected fallback resolve %q, got (%q, %v)", want, got, err)
	}
	if shellCalls.Load() != 1 {
		t.Fatalf("expected 1 login-shell call, got %d", shellCalls.Load())
	}
}

func TestAdapterExecRunnerEnvNodeShebangUnderStrippedPATH(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shebang test")
	}
	resetLoginShellCacheForTest()
	home := t.TempDir()
	nvmBin := filepath.Join(home, ".nvm", "versions", "node", "v22.12.0", "bin")

	// Fake node interpreter that echoes a version and verifies HTTPS_PROXY is preserved (N10).
	makeExecFile(t, filepath.Join(nvmBin, "node"), "#!/bin/sh\nprintf '2.1.337 proxy=%s\\n' \"$HTTPS_PROXY\"\n")
	// Fake claude using #!/usr/bin/env node (requires nvmBin in PATH when invoked!).
	fakeClaude := filepath.Join(nvmBin, "claude-shebang-test")
	makeExecFile(t, fakeClaude, "#!/usr/bin/env node\nconsole.log('ignored-by-fake-node');\n")

	t.Setenv("HOME", home)
	t.Setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
	t.Setenv(DisableLoginShellProbeEnv, "1")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:7890")

	runner := ExecRunner{}
	resolved, err := runner.LookPath("claude-shebang-test")
	if err != nil || resolved != fakeClaude {
		t.Fatalf("ExecRunner.LookPath = (%q, %v), want (%q, nil)", resolved, err, fakeClaude)
	}
	stdout, stderr, err := runner.Run(context.Background(), resolved, "--version")
	if err != nil {
		t.Fatalf("ExecRunner.Run failed under stripped PATH: %v (stderr=%q)", err, string(stderr))
	}
	out := strings.TrimSpace(string(stdout))
	if out != "2.1.337 proxy=http://127.0.0.1:7890" {
		t.Fatalf("unexpected stdout %q (want version + preserved proxy)", out)
	}
}
