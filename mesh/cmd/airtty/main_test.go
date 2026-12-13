package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func decodeEnvelope(t *testing.T, out string) cliEnvelope {
	t.Helper()
	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	if len(lines) != 1 {
		t.Fatalf("expected compact single-line JSON, got %d lines:\n%s", len(lines), out)
	}
	var env cliEnvelope
	if err := json.Unmarshal([]byte(lines[0]), &env); err != nil {
		t.Fatalf("invalid JSON envelope: %v\nraw: %s", err, out)
	}
	if env.ProtocolVersion != proto.ControlProtocolVersion {
		t.Fatalf("expected protocolVersion %q, got %q", proto.ControlProtocolVersion, env.ProtocolVersion)
	}
	return env
}

func TestLoopbackTransportEnforcesN10ProxyNil(t *testing.T) {
	t.Setenv("HTTP_PROXY", "http://192.0.2.1:9999")
	t.Setenv("HTTPS_PROXY", "http://192.0.2.1:9999")

	tr := newLoopbackHTTPTransport()
	if tr.Proxy != nil {
		t.Fatal("N10 violation: loopback http.Transport.Proxy MUST be explicitly nil")
	}
	utr := newUnixSocketHTTPTransport("/tmp/airtty-c.sock")
	if utr.Proxy != nil {
		t.Fatal("N10 violation: unix socket http.Transport.Proxy MUST be explicitly nil")
	}
	if os.Getenv("HTTP_PROXY") != "http://192.0.2.1:9999" || os.Getenv("HTTPS_PROXY") != "http://192.0.2.1:9999" {
		t.Fatal("N10 violation: proxy environment variables must never be mutated")
	}

	if _, err := validateLoopbackControlURL("http://127.0.0.1:41234"); err != nil {
		t.Fatalf("expected valid 127.0.0.1 URL: %v", err)
	}
	if _, err := validateLoopbackControlURL("http://[::1]:41234"); err != nil {
		t.Fatalf("expected valid [::1] URL: %v", err)
	}
	for _, bad := range []string{
		"http://example.com:8080",
		"http://192.168.1.5:8080",
		"http://localhost:8080",
		"https://127.0.0.1:8080",
		"http://user:pass@127.0.0.1:8080",
		"http://127.0.0.1",
	} {
		if _, err := validateLoopbackControlURL(bad); err == nil {
			t.Errorf("expected validateLoopbackControlURL(%q) to fail", bad)
		}
	}
}

func TestPolicyCheckAndList(t *testing.T) {
	repo := t.TempDir()
	cfgYAML := `version: 1
autoApproval:
  preset: balanced
  allow:
    - "read:*"
    - "shell:go test ./..."
    - "shell:*"
`
	if err := os.WriteFile(filepath.Join(repo, "airtty.yaml"), []byte(cfgYAML), 0o644); err != nil {
		t.Fatal(err)
	}

	// Tier A read-only command passes with allowAuto=true.
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"policy", "check", "git status", "--repo", repo, "--on", "local", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("expected exit 0, got %d (stderr=%s stdout=%s)", code, stderr.String(), stdout.String())
	}
	env := decodeEnvelope(t, stdout.String())
	if !env.OK {
		t.Fatalf("expected ok=true, got %+v", env)
	}
	data := env.Data.(map[string]any)
	verdict := data["verdict"].(map[string]any)
	if verdict["tier"] != string(proto.PolicyTierAAuto) || verdict["allowAuto"] != true {
		t.Fatalf("expected Tier A auto-approve for git status, got %+v", verdict)
	}

	// Tier C destructive command returns exitDenied with --fail-on-escalate even with shell:* in allow!
	stdout.Reset()
	code = run(context.Background(), []string{
		"policy", "check", "git push --force origin main", "--repo", repo, "--fail-on-escalate", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitDenied {
		t.Fatalf("expected exit %d for Tier C escalation, got %d (%s)", exitDenied, code, stdout.String())
	}
	env = decodeEnvelope(t, stdout.String())
	verdict = env.Data.(map[string]any)["verdict"].(map[string]any)
	if verdict["tier"] != string(proto.PolicyTierCEscalate) || verdict["allowAuto"] != false {
		t.Fatalf("expected Tier C escalate for git push --force, got %+v", verdict)
	}

	// policy list flags shell:* wildcard.
	stdout.Reset()
	code = run(context.Background(), []string{"policy", "list", "--repo", repo, "--json"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("policy list failed: code=%d %s", code, stdout.String())
	}
	env = decodeEnvelope(t, stdout.String())
	findings := env.Data.(map[string]any)["riskyFindings"].([]any)
	if len(findings) == 0 {
		t.Fatalf("expected risky findings for shell:*, got none: %s", stdout.String())
	}
}

func TestAutopilotPlanAndValidate(t *testing.T) {
	now := func() time.Time { return time.Unix(1700000000, 0) }
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"autopilot", "plan", "Update backend API and iOS UI", "--on", "auto", "--max-retries", "2", "--run-id", "run-test-1", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr, now: now, getwd: func() (string, error) { return t.TempDir(), nil }})
	if code != exitOK {
		t.Fatalf("autopilot plan failed: code=%d stdout=%s stderr=%s", code, stdout.String(), stderr.String())
	}
	env := decodeEnvelope(t, stdout.String())
	planRaw, err := json.Marshal(env.Data.(map[string]any)["plan"])
	if err != nil {
		t.Fatal(err)
	}

	// Validate generated plan via stdin ("-").
	stdout.Reset()
	code = run(context.Background(), []string{
		"autopilot", "validate", "--file", "-", "--json",
	}, cliDeps{stdin: bytes.NewReader(planRaw), stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("autopilot validate failed: code=%d stdout=%s", code, stdout.String())
	}
	env = decodeEnvelope(t, stdout.String())
	if env.Data.(map[string]any)["valid"] != true {
		t.Fatalf("expected valid=true, got %+v", env.Data)
	}

	// Cyclic plan rejected.
	badPlan := `{"spec":{"runId":"r1","goal":"g"},"subtasks":[{"id":"a","title":"A","prompt":"A","dependsOn":["b"]},{"id":"b","title":"B","prompt":"B","dependsOn":["a"]}]}`
	stdout.Reset()
	code = run(context.Background(), []string{
		"autopilot", "validate", "--file", "-", "--json",
	}, cliDeps{stdin: strings.NewReader(badPlan), stdout: &stdout, stderr: &stderr})
	if code != exitError {
		t.Fatalf("expected exitError for cyclic plan, got %d", code)
	}
	env = decodeEnvelope(t, stdout.String())
	if env.OK || env.Error == nil || env.Error.Code != "invalid_plan" {
		t.Fatalf("unexpected cyclic plan envelope: %+v", env)
	}
}

func TestWorkspaceCheckConfigTrustAndList(t *testing.T) {
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit := func(args ...string) {
		cmd := exec.Command("git", append([]string{"-C", repo}, args...)...)
		cmd.Env = append(os.Environ(),
			"LC_ALL=C",
			"GIT_AUTHOR_NAME=Test", "GIT_AUTHOR_EMAIL=t@local",
			"GIT_COMMITTER_NAME=Test", "GIT_COMMITTER_EMAIL=t@local",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "airtty.yaml"), []byte("version: 1\ndefaultBranch: main\nautoApproval:\n  preset: balanced\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "airtty.yaml")
	runGit("commit", "-m", "init")

	trustFile := filepath.Join(tmp, "trust.json")
	var stdout, stderr bytes.Buffer

	// Untrusted with --require-trusted exits 3.
	code := run(context.Background(), []string{
		"ws", "check-config", "--repo", repo, "--trust-file", trustFile, "--require-trusted", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitDenied {
		t.Fatalf("expected exit %d for untrusted config, got %d (%s)", exitDenied, code, stdout.String())
	}

	// Trust config.
	stdout.Reset()
	code = run(context.Background(), []string{
		"ws", "trust", "--repo", repo, "--trust-file", trustFile, "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("ws trust failed: code=%d %s", code, stdout.String())
	}

	// Now --require-trusted exits 0.
	stdout.Reset()
	code = run(context.Background(), []string{
		"ws", "check-config", "--repo", repo, "--trust-file", trustFile, "--require-trusted", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("expected exit 0 after trust, got %d (%s)", code, stdout.String())
	}

	// ws list returns the main worktree.
	stdout.Reset()
	code = run(context.Background(), []string{
		"ws", "list", "--repo", repo, "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("ws list failed: code=%d %s", code, stdout.String())
	}
	env := decodeEnvelope(t, stdout.String())
	if env.Data.(map[string]any)["count"].(float64) != 1 {
		t.Fatalf("expected 1 worktree, got %+v", env.Data)
	}
}

func TestDaemonQueriesWithMockRoundTripperAndSkills(t *testing.T) {
	mockClient := &http.Client{
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			if r.Header.Get(controlTokenHeader) != "tok-123" {
				return &http.Response{
					StatusCode: http.StatusUnauthorized,
					Body:       io.NopCloser(strings.NewReader(`{"error":"unauthorized"}`)),
					Header:     make(http.Header),
				}, nil
			}
			var body string
			switch r.URL.Path {
			case "/v1/status":
				body = `{"nodeId":"mac-1","nodeName":"Studio","state":"running","peers":[{"id":"gpu-1","tier":"tier_3_netd","online":true}]}`
			case "/v1/conn/pty-sessions":
				if r.URL.Query().Get("peerNodeId") != "gpu-1" {
					t.Fatalf("wrong term list peer URL %s", r.URL)
				}
				body = `{"sessions":[{"ptySessionId":"s1","labels":{"airtty.workspaceId":"ws-a"}},{"ptySessionId":"s2","labels":{"airtty.workspaceId":"ws-b"}},{"ptySessionId":"s3","workspaceId":"ws-a"}]}`
			default:
				return &http.Response{StatusCode: http.StatusNotFound, Body: io.NopCloser(strings.NewReader(`{}`))}, nil
			}
			return &http.Response{
				StatusCode: http.StatusOK,
				Body:       io.NopCloser(strings.NewReader(body)),
				Header:     http.Header{"Content-Type": []string{"application/json"}},
			}, nil
		}),
	}

	var stdout, stderr bytes.Buffer
	deps := cliDeps{stdout: &stdout, stderr: &stderr, httpClient: mockNegotiatedClient(mockClient)}

	// node list --on auto
	code := run(context.Background(), []string{
		"--json", "node", "list", "--on", "auto", "--control-url", "http://127.0.0.1:41234", "--control-token", "tok-123",
	}, deps)
	if code != exitOK {
		t.Fatalf("node list failed: code=%d %s", code, stdout.String())
	}
	env := decodeEnvelope(t, stdout.String())
	if env.Data.(map[string]any)["count"].(float64) != 2 {
		t.Fatalf("expected 2 nodes, got %+v", env.Data)
	}

	// term list filtered by --ws ws-a
	stdout.Reset()
	code = run(context.Background(), []string{
		"term", "list", "--on", "gpu-1", "--ws", "ws-a", "--control-url", "http://127.0.0.1:41234", "--control-token", "tok-123", "--json",
	}, deps)
	if code != exitOK {
		t.Fatalf("term list failed: code=%d %s", code, stdout.String())
	}
	env = decodeEnvelope(t, stdout.String())
	if sessions := env.Data.(map[string]any)["sessions"].([]any); len(sessions) != 1 || sessions[0].(map[string]any)["ptySessionId"] != "s1" {
		t.Fatalf("expected only session s1, got %+v", env.Data)
	}

	// sftp status
	stdout.Reset()
	code = run(context.Background(), []string{
		"sftp", "status", "--on", "gpu-1", "--control-url", "http://127.0.0.1:41234", "--control-token", "tok-123", "--json",
	}, deps)
	if code != exitOK {
		t.Fatalf("sftp status failed: code=%d %s", code, stdout.String())
	}
	env = decodeEnvelope(t, stdout.String())
	if env.Data.(map[string]any)["resumeSupported"] != true || env.Data.(map[string]any)["daemonState"] != "running" {
		t.Fatalf("unexpected sftp status: %+v", env.Data)
	}

	// Non-loopback --control-url rejected fail-closed with exitUnavailable.
	stdout.Reset()
	code = run(context.Background(), []string{
		"node", "list", "--control-url", "http://192.168.1.9:41234", "--json",
	}, deps)
	if code != exitUnavailable {
		t.Fatalf("expected exitUnavailable for non-loopback control URL, got %d", code)
	}

	// Offline default (no control URL) succeeds gracefully.
	stdout.Reset()
	code = run(context.Background(), []string{"sftp", "status", "--json"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("offline sftp status failed: code=%d", code)
	}

	// skills get cli (--json and plain markdown).
	stdout.Reset()
	code = run(context.Background(), []string{"skills", "get", "cli", "--full", "--json"}, deps)
	if code != exitOK {
		t.Fatalf("skills get cli --json failed: code=%d", code)
	}
	env = decodeEnvelope(t, stdout.String())
	content := env.Data.(map[string]any)["content"].(string)
	if !strings.Contains(content, "AirTTY CLI v1 Manual") || !strings.Contains(content, "Proxy: nil") {
		t.Fatalf("unexpected skills manual content: %q", content)
	}

	stdout.Reset()
	code = run(context.Background(), []string{"skills", "get", "cli"}, deps)
	if code != exitOK || !strings.Contains(stdout.String(), "# AirTTY CLI v1 Manual") {
		t.Fatalf("skills get cli markdown failed: code=%d out=%q", code, stdout.String())
	}
}

func TestRegressionReviewFindingsCLI(t *testing.T) {
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	trustFile := filepath.Join(tmp, "trust.json")
	rawCfg := []byte("version: 1\nautopilot:\n  autoStartMulti: true\n  maxRetries: 0\n")
	if err := os.WriteFile(filepath.Join(repo, "airtty.yaml"), rawCfg, 0o644); err != nil {
		t.Fatal(err)
	}

	// #11a + #11d: maxRetries: 0 preserved (not turned into 3) AND autoStartMulti ignored when untrusted.
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{
		"autopilot", "plan", "Update backend API and iOS UI",
		"--repo", repo, "--trust-file", trustFile, "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("autopilot plan failed: code=%d out=%s err=%s", code, stdout.String(), stderr.String())
	}
	env := decodeEnvelope(t, stdout.String())
	data := env.Data.(map[string]any)
	card := data["card"].(map[string]any)
	if card["maxRetries"].(float64) != 0 {
		t.Fatalf("expected maxRetries=0 preserved from airtty.yaml, got %v", card["maxRetries"])
	}
	if card["requiresApproval"] != true || data["configTrusted"] != false {
		t.Fatalf("expected untrusted airtty.yaml autoStartMulti to be ignored: data=%+v", data)
	}

	// Once trusted, autoStartMulti: true in airtty.yaml is honored.
	stdout.Reset()
	code = run(context.Background(), []string{"ws", "trust", "--repo", repo, "--trust-file", trustFile, "--json"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("ws trust failed: %d", code)
	}
	stdout.Reset()
	code = run(context.Background(), []string{
		"autopilot", "plan", "Update backend API and iOS UI",
		"--repo", repo, "--trust-file", trustFile, "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("autopilot plan trusted failed: %d", code)
	}
	env = decodeEnvelope(t, stdout.String())
	data = env.Data.(map[string]any)
	card = data["card"].(map[string]any)
	if card["requiresApproval"] != false || data["configTrusted"] != true {
		t.Fatalf("expected trusted airtty.yaml autoStartMulti honored: data=%+v", data)
	}

	// #11b: Trailing JSON token rejected by autopilot validate.
	trailing := `{"spec":{"runId":"r1","goal":"g"},"subtasks":[{"id":"a","title":"A","prompt":"A"}]} {"extra":1}`
	stdout.Reset()
	code = run(context.Background(), []string{"autopilot", "validate", "--file", "-", "--json"}, cliDeps{stdin: strings.NewReader(trailing), stdout: &stdout, stderr: &stderr})
	if code != exitError {
		t.Fatalf("expected exitError for trailing JSON tokens, got %d (%s)", code, stdout.String())
	}

	// #11c: "--" separator preserved so leading-dash command args work.
	stdout.Reset()
	code = run(context.Background(), []string{"policy", "check", "--repo", repo, "--json", "--", "-v"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("expected exitOK with -- -v, got %d (%s)", code, stdout.String())
	}

	// Low: 127.0.0.2 and port 0 rejected by validateLoopbackControlURL; single-dash -json works on errors.
	for _, bad := range []string{"http://127.0.0.2:8080", "http://127.0.0.1:0", "http://127.0.0.1:70000", "http://[::1%25lo0]:8080"} {
		if _, err := validateLoopbackControlURL(bad); err == nil {
			t.Errorf("expected validateLoopbackControlURL(%q) to fail", bad)
		}
	}
	stdout.Reset()
	code = run(context.Background(), []string{"-json", "nonexistent"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitUsage {
		t.Fatalf("expected exitUsage, got %d", code)
	}
	_ = decodeEnvelope(t, stdout.String())
}

func TestDiffCLILocalAndControlIPCAndSkills(t *testing.T) {
	repo := t.TempDir()
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Dir = repo
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=AirTTY Test",
			"GIT_AUTHOR_EMAIL=test@airtty.local",
			"GIT_COMMITTER_NAME=AirTTY Test",
			"GIT_COMMITTER_EMAIL=test@airtty.local",
			"GIT_TERMINAL_PROMPT=0",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "app.go"), []byte("package app\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "init")
	if err := os.WriteFile(filepath.Join(repo, "app.go"), []byte("package app\n\nfunc Hello() string { return \"hi\" }\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 1. Direct local `airtty diff summary --json`.
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), []string{"diff", "summary", "--repo", repo, "--ws", "ws-cli", "--json"}, cliDeps{
		stdout: &stdout, stderr: &stderr,
	})
	if code != exitOK {
		t.Fatalf("diff summary failed: code=%d stdout=%s stderr=%s", code, stdout.String(), stderr.String())
	}
	env := decodeEnvelope(t, stdout.String())
	if !env.OK {
		t.Fatalf("expected ok=true: %+v", env)
	}
	data := env.Data.(map[string]any)
	files := data["files"].([]any)
	if len(files) != 1 || data["daemonConnected"] != false || data["workspaceId"] != "ws-cli" {
		t.Fatalf("unexpected diff summary data: %+v", data)
	}

	// Reject leading '-' base ref.
	stdout.Reset()
	code = run(context.Background(), []string{"diff", "summary", "--repo", repo, "--base", "--evil", "--json"}, cliDeps{
		stdout: &stdout, stderr: &stderr,
	})
	if code != exitUsage {
		t.Fatalf("expected exitUsage for --base --evil, got %d", code)
	}

	// 2. Direct local `airtty diff comments --add`, list, and `diff reply --resolve`.
	storeFile := filepath.Join(t.TempDir(), "comments.json")
	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "comments", "--ws", "ws-cli", "--store", storeFile,
		"--add", "--file", "app.go", "--line", "3", "--side", "new", "--body", "Add doc comment", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("diff comments --add failed: code=%d stdout=%s stderr=%s", code, stdout.String(), stderr.String())
	}
	addEnv := decodeEnvelope(t, stdout.String())
	commentObj := addEnv.Data.(map[string]any)["comment"].(map[string]any)
	commentID := commentObj["id"].(string)
	if commentID == "" {
		t.Fatal("expected generated comment id")
	}

	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "reply", "--ws", "ws-cli", "--store", storeFile,
		"--comment", commentID, "--author", "agent", "--body", "Added doc comment.", "--resolve", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("diff reply failed: code=%d stdout=%s stderr=%s", code, stdout.String(), stderr.String())
	}
	repEnv := decodeEnvelope(t, stdout.String())
	if repEnv.Data.(map[string]any)["comment"].(map[string]any)["status"] != "resolved" {
		t.Fatalf("expected resolved status: %+v", repEnv.Data)
	}

	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "comments", "--ws", "ws-cli", "--store", storeFile, "--status", "open", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("diff comments list failed: code=%d", code)
	}
	listEnv := decodeEnvelope(t, stdout.String())
	if int(listEnv.Data.(map[string]any)["count"].(float64)) != 0 {
		t.Fatalf("expected 0 open comments, got %+v", listEnv.Data)
	}

	// 3. Control-IPC mode via --control-url & --control-socket alias (zero TCP binds).
	var seenPaths []string
	mockClient := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.Header.Get(controlTokenHeader) != "tok-ipc-secret" {
			t.Fatalf("missing control token header")
		}
		seenPaths = append(seenPaths, r.Method+" "+r.URL.Path)
		var body string
		switch r.URL.Path {
		case "/v1/diff/summary":
			body = `{"repoRoot":"/repo","branch":"main","baseRef":"","staged":false,"files":[],"totalAdditions":0,"totalDeletions":0,"truncated":false}`
		case "/v1/diff/comments":
			body = `{"workspaceId":"ws-ipc","comments":[]}`
		case "/v1/diff/reply":
			body = `{"comment":{"id":"c1","workspaceId":"ws-ipc","filePath":"a.go","side":"new","startLine":1,"endLine":1,"body":"hi","status":"resolved","createdAtUnixMs":1,"updatedAtUnixMs":2,"replies":[{"id":"r1","author":"agent","body":"done","createdAtUnixMs":2}]},"reply":{"id":"r1","author":"agent","body":"done","createdAtUnixMs":2}}`
		default:
			return &http.Response{StatusCode: 404, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"error":"not found"}`))}, nil
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
	})}

	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "summary", "--repo", repo, "--control-url", "http://127.0.0.1:41999", "--control-token", "tok-ipc-secret", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr, httpClient: mockNegotiatedClient(mockClient)})
	if code != exitOK {
		t.Fatalf("ipc diff summary failed: code=%d stdout=%s", code, stdout.String())
	}
	if decodeEnvelope(t, stdout.String()).Data.(map[string]any)["daemonConnected"] != true {
		t.Fatal("expected daemonConnected=true in IPC mode")
	}

	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "comments", "--ws", "ws-ipc", "--control-socket", "/tmp/fake.sock", "--control-token", "tok-ipc-secret", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr, httpClient: mockNegotiatedClient(mockClient)})
	if code != exitOK {
		t.Fatalf("ipc diff comments failed: code=%d stdout=%s", code, stdout.String())
	}

	stdout.Reset()
	code = run(context.Background(), []string{
		"diff", "reply", "--ws", "ws-ipc", "--comment", "c1", "--body", "done", "--resolve", "--control-socket", "/tmp/fake.sock", "--control-token", "tok-ipc-secret", "--json",
	}, cliDeps{stdout: &stdout, stderr: &stderr, httpClient: mockNegotiatedClient(mockClient)})
	if code != exitOK {
		t.Fatalf("ipc diff reply failed: code=%d stdout=%s", code, stdout.String())
	}
	if len(seenPaths) != 3 {
		t.Fatalf("expected 3 IPC requests, got %v", seenPaths)
	}

	// 4. skills get cli --full documents diff commands and all 5 Tier-1 adapters.
	stdout.Reset()
	code = run(context.Background(), []string{"skills", "get", "cli", "--full", "--json"}, cliDeps{stdout: &stdout, stderr: &stderr})
	if code != exitOK {
		t.Fatalf("skills get cli failed: %d", code)
	}
	md := decodeEnvelope(t, stdout.String()).Data.(map[string]any)["content"].(string)
	for _, needle := range []string{
		"airtty diff summary",
		"airtty diff comments",
		"airtty diff reply",
		"claude", "codex", "gemini", "agy", "opencode",
	} {
		if !strings.Contains(md, needle) {
			t.Errorf("skills manual missing %q", needle)
		}
	}
}
