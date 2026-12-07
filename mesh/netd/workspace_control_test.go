package netd

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"sshmon/mesh/autopilot"
	"sshmon/mesh/diff"
	"sshmon/mesh/worktree"
)

func initWorkspaceControlTestRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	run := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Dir = dir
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
	run("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte("package main\n\nfunc main() {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	run("add", ".")
	run("commit", "-m", "init")
	return dir
}

func doControlJSON(t *testing.T, handler http.Handler, token, method, target string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var reader *bytes.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		reader = bytes.NewReader(raw)
	} else {
		reader = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, target, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set(controlTokenHeader, token)
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	return rec
}

func TestWorkspaceControlAuthAndSandboxGuards(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.controlToken = "ctrl-tok-secret"
	d.controlRequireToken = true
	authHandler := d.controlTokenMiddleware(d.ControlHandler())

	// Missing control token -> 401.
	rec := doControlJSON(t, authHandler, "", http.MethodGet, "/v1/worktrees?repo=/tmp", nil)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without control token, got %d", rec.Code)
	}

	// SandboxInProcess is true by default -> subprocess routes return 403.
	rec = doControlJSON(t, authHandler, "ctrl-tok-secret", http.MethodGet, "/v1/worktrees?repo=/tmp", nil)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 in sandbox mode for /v1/worktrees, got %d", rec.Code)
	}
	rec = doControlJSON(t, authHandler, "ctrl-tok-secret", http.MethodGet, "/v1/diff/summary?repo=/tmp", nil)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 in sandbox mode for /v1/diff/summary, got %d", rec.Code)
	}
}

func TestWorkspaceControlWorktreesLifecycleAndConfigTrust(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.SandboxInProcess = false
	d.controlToken = "ctrl-tok-wt"
	handler := d.controlTokenMiddleware(d.ControlHandler())

	repo := initWorkspaceControlTestRepo(t)
	wtBase := t.TempDir()

	// Write airtty.yaml with risky rule to verify check-config + trust-config flow.
	yamlCfg := "version: 1\ndefaultBranch: main\ndefaultAgent: claude\nautoApproval:\n  preset: balanced\n  allow:\n    - \"shell:*\"\n"
	if err := os.WriteFile(filepath.Join(repo, "airtty.yaml"), []byte(yamlCfg), 0o644); err != nil {
		t.Fatal(err)
	}

	rec := doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/check-config", map[string]any{
		"repoRoot": repo,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("check-config status %d: %s", rec.Code, rec.Body.String())
	}
	var chk worktreeCheckConfigResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &chk); err != nil {
		t.Fatal(err)
	}
	if !chk.Exists || chk.Trust == nil || chk.Trust.Status != worktree.TrustStatusUntrustedNew || len(chk.Findings) == 0 {
		t.Fatalf("unexpected check-config response: %+v", chk)
	}

	// Missing or malformed expectedSha256 when revoke=false -> 400 Bad Request (#190 #8).
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/trust-config", map[string]any{
		"repoRoot": repo,
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 when expectedSha256 is omitted, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/trust-config", map[string]any{
		"repoRoot":       repo,
		"expectedSha256": "not-a-valid-sha256",
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 when expectedSha256 is not 64 hex chars, got %d: %s", rec.Code, rec.Body.String())
	}

	// Wrong expectedSha256 -> 409 Conflict.
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/trust-config", map[string]any{
		"repoRoot":       repo,
		"expectedSha256": strings.Repeat("0", 64),
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on hash mismatch, got %d: %s", rec.Code, rec.Body.String())
	}

	// Exact expectedSha256 -> 200 trusted.
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/trust-config", map[string]any{
		"repoRoot":       repo,
		"expectedSha256": chk.Trust.CurrentSHA256,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("trust-config status %d: %s", rec.Code, rec.Body.String())
	}

	// Create worktree.
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/create", map[string]any{
		"repoRoot":     repo,
		"baseDir":      wtBase,
		"worktreePath": "wt-feat",
		"branch":       "feat/m3-test",
		"baseRef":      "main",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create worktree status %d: %s", rec.Code, rec.Body.String())
	}
	var created worktree.CreateResult
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}

	// Sleep & verify list shows sleeping state.
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/sleep", map[string]any{
		"repoRoot":       repo,
		"worktreePath":   created.Worktree.Path,
		"branch":         "feat/m3-test",
		"agentKind":      "claude",
		"agentSessionId": "sess-1",
		"lastSummary":    "paused with token=secret123",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("sleep status %d: %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), "secret123") {
		t.Fatalf("sleep summary leaked secret: %s", rec.Body.String())
	}

	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodGet, "/v1/worktrees?repo="+url.QueryEscape(repo), nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("list worktrees status %d: %s", rec.Code, rec.Body.String())
	}
	var listed worktreesListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &listed); err != nil {
		t.Fatal(err)
	}
	foundSleeping := false
	for _, wt := range listed.Worktrees {
		if wt.ID == created.Worktree.ID && wt.State == worktree.WorktreeSleeping {
			foundSleeping = true
		}
	}
	if !foundSleeping {
		t.Fatalf("expected worktree %s to be sleeping in %+v", created.Worktree.ID, listed.Worktrees)
	}

	// Wake.
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/wake", map[string]any{
		"worktreePath": created.Worktree.Path,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("wake status %d: %s", rec.Code, rec.Body.String())
	}
	var woke worktreeWakeControlResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &woke); err != nil || woke.State != worktree.WorktreeActive || woke.PreviousResume == nil {
		t.Fatalf("unexpected wake response: %s (err=%v)", rec.Body.String(), err)
	}

	// Dirty worktree refuses silent close with 409, succeeds with force=true.
	if err := os.WriteFile(filepath.Join(created.Worktree.Path, "dirty.txt"), []byte("wip"), 0o644); err != nil {
		t.Fatal(err)
	}
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/close", map[string]any{
		"repoRoot":     repo,
		"worktreePath": created.Worktree.Path,
		"baseBranch":   "main",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for dirty worktree close, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "ctrl-tok-wt", http.MethodPost, "/v1/worktrees/close", map[string]any{
		"repoRoot":     repo,
		"worktreePath": created.Worktree.Path,
		"baseBranch":   "main",
		"force":        true,
		"deleteBranch": true,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("forced close status %d: %s", rec.Code, rec.Body.String())
	}
}

func TestWorkspaceControlAutopilotAndDiffRoutes(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.SandboxInProcess = false
	handler := d.ControlHandler()

	// Autopilot plan + validate (valid and cycle).
	rec := doControlJSON(t, handler, "", http.MethodPost, "/v1/autopilot/plan", map[string]any{
		"goal":          "Update backend API and then update iOS UI",
		"preferredNode": "auto",
		"maxRetries":    3,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("autopilot plan status %d: %s", rec.Code, rec.Body.String())
	}
	var planResp autopilotPlanControlResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &planResp); err != nil {
		t.Fatal(err)
	}
	if planResp.Card.SubtaskCount < 1 {
		t.Fatalf("expected >=1 subtask, got %+v", planResp.Card)
	}

	rec = doControlJSON(t, handler, "", http.MethodPost, "/v1/autopilot/validate", map[string]any{
		"plan": planResp.Plan,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("autopilot validate status %d: %s", rec.Code, rec.Body.String())
	}
	var valResp autopilotValidateControlResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &valResp); err != nil || !valResp.Valid || valResp.Digest == "" {
		t.Fatalf("expected valid plan response, got %s", rec.Body.String())
	}

	cyclic := autopilot.RunPlan{
		Spec: autopilot.RunSpec{RunID: "run-cyc", Goal: "cycle"},
		Subtasks: []autopilot.SubtaskSpec{
			{ID: "a", Title: "A", Prompt: "p", TargetNode: "local", DependsOn: []string{"b"}},
			{ID: "b", Title: "B", Prompt: "p", TargetNode: "local", DependsOn: []string{"a"}},
		},
	}
	rec = doControlJSON(t, handler, "", http.MethodPost, "/v1/autopilot/validate", map[string]any{"plan": cyclic})
	if rec.Code != http.StatusOK {
		t.Fatalf("cyclic validate status %d: %s", rec.Code, rec.Body.String())
	}
	var cycResp autopilotValidateControlResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &cycResp); err != nil || cycResp.Valid || cycResp.Error == "" {
		t.Fatalf("expected invalid cyclic plan, got %s", rec.Body.String())
	}

	// Diff summary & patch + injection guards.
	repo := initWorkspaceControlTestRepo(t)
	if err := os.WriteFile(filepath.Join(repo, "main.go"), []byte("package main\n\nfunc main() { println(\"hi\") }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/summary?repo="+url.QueryEscape(repo), nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("diff summary status %d: %s", rec.Code, rec.Body.String())
	}
	var sum diff.DiffSummary
	if err := json.Unmarshal(rec.Body.Bytes(), &sum); err != nil || len(sum.Files) != 1 || sum.Files[0].Path != "main.go" {
		t.Fatalf("unexpected diff summary: %s", rec.Body.String())
	}

	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/patch?repo="+url.QueryEscape(repo)+"&file=main.go", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("diff patch status %d: %s", rec.Code, rec.Body.String())
	}
	var pat diff.DiffPatch
	if err := json.Unmarshal(rec.Body.Bytes(), &pat); err != nil || pat.File != "main.go" || pat.Bytes == 0 || !strings.Contains(pat.Patch, "println") {
		t.Fatalf("unexpected diff patch: %s", rec.Body.String())
	}

	// Reject bad ref and path traversal.
	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/summary?repo="+url.QueryEscape(repo)+"&base=--evil", nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on leading '-' base ref, got %d", rec.Code)
	}
	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/patch?repo="+url.QueryEscape(repo)+"&file=../secret", nil)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 on path traversal, got %d", rec.Code)
	}

	// Diff comments & reply.
	rec = doControlJSON(t, handler, "", http.MethodPost, "/v1/diff/comments", map[string]any{
		"workspaceId": "ws-alpha",
		"filePath":    "main.go",
		"side":        "new",
		"startLine":   3,
		"endLine":     3,
		"body":        "Use structured logger instead of println.",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("add comment status %d: %s", rec.Code, rec.Body.String())
	}
	var added diffCommentSingleResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &added); err != nil || added.Comment.ID == "" {
		t.Fatalf("unexpected add comment resp: %s", rec.Body.String())
	}

	rec = doControlJSON(t, handler, "", http.MethodPost, "/v1/diff/reply", map[string]any{
		"workspaceId": "ws-alpha",
		"commentId":   added.Comment.ID,
		"author":      "agent",
		"body":        "Switched to log.Printf.",
		"resolve":     true,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("reply status %d: %s", rec.Code, rec.Body.String())
	}

	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/comments?ws=ws-alpha&status=resolved", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("list comments status %d: %s", rec.Code, rec.Body.String())
	}
	var cmts diffCommentsListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &cmts); err != nil || len(cmts.Comments) != 1 || len(cmts.Comments[0].Replies) != 1 {
		t.Fatalf("unexpected comments list: %s", rec.Body.String())
	}

	// Control char in ws rejected.
	rec = doControlJSON(t, handler, "", http.MethodGet, "/v1/diff/comments?ws=bad%0aws", nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on control char in ws, got %d", rec.Code)
	}

	// Unsupported HTTP method returns 405 before checking StateDir.
	dNoState := &Daemon{}
	rec = doControlJSON(t, dNoState.ControlHandler(), "", http.MethodDelete, "/v1/diff/comments?ws=ws-alpha", nil)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for DELETE /v1/diff/comments, got %d", rec.Code)
	}
}
