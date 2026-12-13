package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"sshmon/mesh/dispatch"
)

func TestCLIv2OrchestrationOfflineAndControlFlow(t *testing.T) {
	tmp := t.TempDir()
	storePath := filepath.Join(tmp, "runs.json")
	runYAML := filepath.Join(tmp, "run.yaml")
	yamlBody := `id: run-cli-1
goal: Cross-machine release test
strategy: dag
preferredNode: dev-linux-01
nodes:
  - id: plan
    title: Plan changes
    targetNode: mac-local
    agentKind: claude
    workspaceId: ws-root
    branch: main
  - id: backend
    title: Go backend
    targetNode: dev-linux-01
    agentKind: codex
    dependsOn: [plan]
    workspaceId: ws-go
    parentWorkspaceId: ws-root
    branch: feat/go
`
	if err := os.WriteFile(runYAML, []byte(yamlBody), 0o600); err != nil {
		t.Fatal(err)
	}

	execCLI := func(args ...string) (int, cliEnvelope) {
		t.Helper()
		var out, errBuf bytes.Buffer
		code := run(context.Background(), args, cliDeps{
			stdout: &out,
			stderr: &errBuf,
			getenv: func(k string) string {
				if k == envRunStoreFile {
					return storePath
				}
				return ""
			},
			userConfigDir: func() (string, error) { return tmp, nil },
		})
		if bytes.Count(bytes.TrimRight(out.Bytes(), "\n"), []byte("\n")) != 0 {
			t.Fatalf("expected compact single-line JSON output for %v, got %q", args, out.String())
		}
		return code, decodeEnvelope(t, out.String())
	}

	// 1. node score --gpu --json (offline local fallback)
	if code, env := execCLI("node", "score", "--gpu", "--json"); code != exitOK || !env.OK {
		t.Fatalf("node score failed: code=%d env=%+v", code, env)
	}

	// 2. run create --file run.yaml --json
	if code, env := execCLI("run", "create", "--strategy", "dag", "--file", runYAML, "--json"); code != exitOK || !env.OK {
		t.Fatalf("run create failed: code=%d env=%+v", code, env)
	}

	// 3. run status --run run-cli-1 --json
	if code, env := execCLI("run", "status", "--run", "run-cli-1", "--json"); code != exitOK || !env.OK {
		t.Fatalf("run status failed: code=%d env=%+v", code, env)
	}

	// 4. dispatch create (adds node release depending on backend) + list + done
	if code, env := execCLI("dispatch", "create", "--run", "run-cli-1", "--node", "release", "--on", "auto", "--depends-on", "backend", "--json"); code != exitOK || !env.OK {
		t.Fatalf("dispatch create failed: code=%d env=%+v", code, env)
	}
	if code, env := execCLI("dispatch", "list", "--run", "run-cli-1", "--json"); code != exitOK || !env.OK {
		t.Fatalf("dispatch list failed: code=%d env=%+v", code, env)
	}
	if code, env := execCLI("dispatch", "done", "--run", "run-cli-1", "--node", "plan", "--status", "passed", "--summary", "done", "--json"); code != exitOK || !env.OK {
		t.Fatalf("dispatch done failed: code=%d env=%+v", code, env)
	}

	// 5. ask --run run-cli-1 --node release --gate "Approve?" --timeout 30m --json
	if code, env := execCLI("ask", "--run", "run-cli-1", "--node", "release", "--gate", "Approve deploy?", "--options", "yes,no", "--timeout", "30m", "--json"); code != exitOK || !env.OK {
		t.Fatalf("ask gate failed: code=%d env=%+v", code, env)
	}

	// 6. run cancel --run run-cli-1 --json
	if code, env := execCLI("run", "cancel", "--run", "run-cli-1", "--json"); code != exitOK || !env.OK {
		t.Fatalf("run cancel failed: code=%d env=%+v", code, env)
	}

	// 7. ws handoff --on dev-linux-01 --repo <temp-git-repo> --json
	repo := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	git := func(a ...string) {
		t.Helper()
		cmd := exec.Command("git", a...)
		cmd.Dir = repo
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=Test",
			"GIT_AUTHOR_EMAIL=test@airtty.local",
			"GIT_COMMITTER_NAME=Test",
			"GIT_COMMITTER_EMAIL=test@airtty.local",
			"GIT_TERMINAL_PROMPT=0",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", a, err, string(out))
		}
	}
	git("init", "-b", "main")
	_ = os.WriteFile(filepath.Join(repo, "f.txt"), []byte("v1\n"), 0o644)
	git("add", ".")
	git("commit", "-m", "init")
	_ = os.WriteFile(filepath.Join(repo, "f.txt"), []byte("v2\n"), 0o644)

	code, env := execCLI("ws", "handoff", "--on", "dev-linux-01", "--repo", repo, "--env-hints", "GOFLAGS,API_SECRET_KEY", "--suspend", "--json")
	if code != exitOK || !env.OK {
		t.Fatalf("ws handoff failed: code=%d env=%+v", code, env)
	}
	rawHandoff, _ := json.Marshal(env.Data)
	if strings.Contains(string(rawHandoff), "API_SECRET_KEY") || !strings.Contains(string(rawHandoff), "airtty/handoff-") {
		t.Fatalf("unexpected handoff payload: %s", string(rawHandoff))
	}

	// 8. skills get orchestration --full --json documents CLI v2 orchestration commands.
	code, env = execCLI("skills", "get", "orchestration", "--full", "--json")
	if code != exitOK || !env.OK {
		t.Fatalf("skills get orchestration failed: %d", code)
	}
	md := env.Data.(map[string]any)["content"].(string)
	for _, needle := range []string{"airtty node score", "airtty run create", "airtty dispatch", "airtty ask", "airtty ws handoff", "allowReadOnlyTriageAgent", "Proxy: nil"} {
		if !strings.Contains(md, needle) {
			t.Errorf("skills orchestration manual missing %q", needle)
		}
	}

	// 9. Control client path verified in-memory (zero loopback TCP bind) with header token forwarding.
	var gotPath, gotQuery, gotTok string
	inMemClient := &http.Client{
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			gotPath = r.URL.Path
			gotQuery = r.URL.RawQuery
			gotTok = r.Header.Get(controlTokenHeader)
			rec := httptest.NewRecorder()
			rec.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(rec).Encode(dispatch.ScoreNodesResponse{
				RequireGPU: true,
				Ranked:     []dispatch.NodeScoreResult{{NodeID: "gpu-01", Score: 92.5, Eligible: true, RejectReasons: []string{}}},
			})
			return rec.Result(), nil
		}),
	}
	var outBuf bytes.Buffer
	c := run(context.Background(), []string{
		"node", "score", "--gpu", "--control-url", "http://127.0.0.1:18090", "--control-token", "secret-tok", "--json",
	}, cliDeps{stdout: &outBuf, httpClient: mockNegotiatedClient(inMemClient)})
	if c != exitOK || gotPath != "/v1/nodes/score" || gotQuery != "gpu=true" || gotTok != "secret-tok" {
		t.Fatalf("unexpected control dispatch: code=%d path=%q query=%q tok=%q out=%s", c, gotPath, gotQuery, gotTok, outBuf.String())
	}

	// Verify production transports strictly keep Proxy == nil (N10).
	if tr := newLoopbackHTTPTransport(); tr.Proxy != nil {
		t.Fatal("N10 violation: loopback transport Proxy must be nil")
	}
	if tr := newUnixSocketHTTPTransport("/tmp/nonexistent.sock"); tr.Proxy != nil {
		t.Fatal("N10 violation: unix socket transport Proxy must be nil")
	}

	// 10. Regression checks: trailing JSON tokens, tab-indented YAML, negative limits, and >1 MiB handoff control response.
	if _, err := parseRunSpecDocument([]byte(`{"goal":"ok"}{"goal":"extra"}`)); err == nil {
		t.Fatal("expected trailing JSON tokens rejected")
	}
	if _, err := parseRunSpecDocument([]byte("goal: ok\nnodes:\n\t- id: a\n")); err == nil {
		t.Fatal("expected leading tab indentation rejected in run.yaml")
	}
	if _, err := parseRunSpecDocument([]byte("goal: ok\nnodes:\n \t- id: a\n")); err == nil {
		t.Fatal("expected mixed space+tab indentation rejected in run.yaml")
	}
	if code, _ := execCLI("run", "create", "--goal", "neg", "--max-retries", "-1", "--json"); code != exitUsage {
		t.Fatalf("expected exitUsage for negative --max-retries, got %d", code)
	}
	if code, _ := execCLI("run", "create", "--goal", "neg", "--max-minutes", "-5", "--json"); code != exitUsage {
		t.Fatalf("expected exitUsage for negative --max-minutes, got %d", code)
	}

	bigPatch := strings.Repeat("x", 1500*1024) // 1.5 MiB (> 1 MiB default cap, < 6 MiB handoff cap)
	bigClient := &http.Client{
		Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			rec.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(rec).Encode(map[string]any{
				"handoff": dispatch.HandoffPackage{
					ID:         "hoff-big",
					SourceNode: "local",
					TargetNode: "dev-linux-01",
					TempBranch: "airtty/handoff-big",
					BaseCommit: strings.Repeat("a", 40),
					Patch:      bigPatch,
					PatchBytes: len(bigPatch),
					EnvHints:   []string{"GOFLAGS"},
				},
			})
			return rec.Result(), nil
		}),
	}
	var bigOut bytes.Buffer
	bc := run(context.Background(), []string{
		"ws", "handoff", "--on", "dev-linux-01", "--repo", repo, "--control-url", "http://127.0.0.1:18090", "--json",
	}, cliDeps{stdout: &bigOut, httpClient: mockNegotiatedClient(bigClient)})
	if bc != exitOK {
		t.Fatalf("expected 1.5 MiB handoff control response to succeed, got code=%d out=%s", bc, bigOut.String())
	}
}
