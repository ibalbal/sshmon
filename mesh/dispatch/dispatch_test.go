package dispatch

import (
	"context"
	"errors"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

const (
	testGiB = int64(1024 * 1024 * 1024)
	testMiB = int64(1024 * 1024)
)

func almostEqual(a, b, tol float64) bool {
	return math.Abs(a-b) <= tol
}

func TestScoreNodeExactWeightsAndGPUReweight(t *testing.T) {
	in := NodeScoreInput{
		NodeID:         "gpu-01",
		Label:          "Linux GPU 01",
		Tier:           "tier3",
		Online:         true,
		CPULoadRatio:   0.20, // 1 - 0.20 = 0.80
		FreeMemBytes:   24 * testGiB,
		TotalMemBytes:  32 * testGiB, // 0.75
		FreeDiskBytes:  400 * testGiB,
		TotalDiskBytes: 500 * testGiB, // 0.80
		GPUHeadroom:    0.90,
		HasGPU:         true,
		RTTMs:          50, // 1 - 50/500 = 0.90
	}

	normal := ScoreNode(in, false)
	if !normal.Eligible || len(normal.RejectReasons) != 0 {
		t.Fatalf("expected eligible node, got eligible=%v reasons=%v", normal.Eligible, normal.RejectReasons)
	}
	wantNormal := (0.30*0.80 + 0.30*0.75 + 0.20*0.80 + 0.10*0.90 + 0.10*0.90) * 100.0
	if !almostEqual(normal.Score, wantNormal, 1e-3) {
		t.Fatalf("normal score = %.4f, want %.4f (breakdown=%+v)", normal.Score, wantNormal, normal.Breakdown)
	}

	gpu := ScoreNode(in, true)
	if !gpu.Eligible {
		t.Fatalf("expected GPU-eligible node, reasons=%v", gpu.RejectReasons)
	}
	wantGPU := (0.50*0.90 + 0.17*0.80 + 0.17*0.75 + 0.11*0.80 + 0.05*0.90) * 100.0
	if !almostEqual(gpu.Score, wantGPU, 1e-3) {
		t.Fatalf("gpu score = %.4f, want %.4f (breakdown=%+v)", gpu.Score, wantGPU, gpu.Breakdown)
	}

	// Verify RankNodes promotes strong-GPU box ahead of fast-CPU weak-GPU box when requireGpu=true.
	cpuBox := NodeScoreInput{
		NodeID:         "cpu-01",
		Label:          "Fast CPU",
		Tier:           "tier3",
		Online:         true,
		CPULoadRatio:   0.05,
		FreeMemBytes:   60 * testGiB,
		TotalMemBytes:  64 * testGiB,
		FreeDiskBytes:  900 * testGiB,
		TotalDiskBytes: 1000 * testGiB,
		GPUHeadroom:    0.10,
		HasGPU:         true,
		RTTMs:          5,
	}
	rankedNormal := RankNodes([]NodeScoreInput{in, cpuBox}, false)
	if rankedNormal[0].NodeID != "cpu-01" {
		t.Fatalf("expected cpu-01 first without requireGpu, got %s", rankedNormal[0].NodeID)
	}
	rankedGPU := RankNodes([]NodeScoreInput{cpuBox, in}, true)
	if rankedGPU[0].NodeID != "gpu-01" {
		t.Fatalf("expected gpu-01 first with requireGpu, got %s", rankedGPU[0].NodeID)
	}
}

func TestScoreNodeHardGatesAndNaNClamping(t *testing.T) {
	bad := NodeScoreInput{
		NodeID:         "broken",
		Online:         false,
		CPULoadRatio:   0.98,
		FreeMemBytes:   511 * testMiB,
		TotalMemBytes:  8 * testGiB,
		FreeDiskBytes:  2*testGiB - 1,
		TotalDiskBytes: 100 * testGiB,
		HasGPU:         false,
		GPUHeadroom:    0.9,
		RTTMs:          20,
	}
	res := ScoreNode(bad, true)
	if res.Eligible {
		t.Fatal("expected node to fail all hard safety gates")
	}
	if res.Score != 0 {
		t.Fatalf("ineligible score must be 0, got %v", res.Score)
	}
	if len(res.RejectReasons) != 5 {
		t.Fatalf("expected 5 reject reasons, got %v", res.RejectReasons)
	}

	nanNode := NodeScoreInput{
		NodeID:         "nan-cpu",
		Online:         true,
		CPULoadRatio:   math.NaN(),
		FreeMemBytes:   8 * testGiB,
		TotalMemBytes:  16 * testGiB,
		FreeDiskBytes:  50 * testGiB,
		TotalDiskBytes: 100 * testGiB,
		HasGPU:         true,
		GPUHeadroom:    math.NaN(),
		RTTMs:          math.Inf(1),
	}
	nanRes := ScoreNode(nanNode, false)
	if nanRes.Eligible {
		t.Fatal("NaN cpuLoadRatio must fail closed to saturated and ineligible")
	}
	if math.IsNaN(nanRes.Score) || math.IsInf(nanRes.Score, 0) {
		t.Fatalf("score must never be NaN/Inf, got %v", nanRes.Score)
	}
	if nanRes.Breakdown.GPU != 0 || nanRes.Breakdown.Latency != 0 || nanRes.Breakdown.CPU != 0 {
		t.Fatalf("unexpected NaN/Inf breakdown: %+v", nanRes.Breakdown)
	}

	// Negative clamping & tiebreak determinism (score desc, rtt asc, nodeId asc).
	a := NodeScoreInput{NodeID: "node-b", Online: true, CPULoadRatio: -0.5, FreeMemBytes: 16 * testGiB, TotalMemBytes: 16 * testGiB, FreeDiskBytes: 100 * testGiB, TotalDiskBytes: 100 * testGiB, RTTMs: -10}
	b := a
	b.NodeID = "node-a"
	ranked := RankNodes([]NodeScoreInput{a, b}, false)
	if ranked[0].NodeID != "node-a" || ranked[1].NodeID != "node-b" {
		t.Fatalf("unexpected deterministic tiebreak order: %v, %v", ranked[0].NodeID, ranked[1].NodeID)
	}
}

func TestPressureWatchdog30sSustained(t *testing.T) {
	wd := NewPressureWatchdog(30 * time.Second)
	t0 := time.Date(2026, 12, 7, 10, 0, 0, 0, time.UTC)

	sample := PressureSample{
		NodeID:          "mac-local",
		CPULoadRatio:    0.40,
		FreeMemBytes:    1024 * testMiB, // 1 GiB (< 1.5 GiB warning)
		TotalMemBytes:   16 * testGiB,
		FreeDiskBytes:   40 * testGiB,
		TotalDiskBytes:  200 * testGiB,
		ActiveWorktrees: 3,
	}
	if w := wd.Observe(sample, t0); w != nil {
		t.Fatalf("expected nil warning at t=0, got %+v", w)
	}
	if w := wd.Observe(sample, t0.Add(29*time.Second)); w != nil {
		t.Fatalf("expected nil warning at t=29s, got %+v", w)
	}
	w := wd.Observe(sample, t0.Add(30*time.Second))
	if w == nil || w.RecommendedAction != "sleep_oldest_idle_worktree" {
		t.Fatalf("expected sleep_oldest_idle_worktree warning at t=30s, got %+v", w)
	}

	// Single worktree recommends pausing next DAG wave; recovery resets timer.
	healthy := sample
	healthy.FreeMemBytes = 8 * testGiB
	if got := wd.Observe(healthy, t0.Add(35*time.Second)); got != nil {
		t.Fatalf("expected nil after recovery, got %+v", got)
	}
	swapSample := healthy
	swapSample.SwapUsedRatio = 0.92
	swapSample.ActiveWorktrees = 1
	if got := wd.Observe(swapSample, t0.Add(40*time.Second)); got != nil {
		t.Fatalf("expected timer reset after recovery, got %+v", got)
	}
	crit := wd.Observe(swapSample, t0.Add(70*time.Second))
	if crit == nil || crit.Level != "critical" || crit.RecommendedAction != "pause_next_dag_wave" {
		t.Fatalf("expected critical pause_next_dag_wave warning on swap surge, got %+v", crit)
	}
}

func TestFiveNodeCrossMachineDAGWithDecisionGateAndRaceCAS(t *testing.T) {
	storePath := filepath.Join(t.TempDir(), "runs.json")
	store := NewRunStore(storePath)
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	store.SetClockForTest(func() time.Time { return now })

	run, err := store.CreateRun(CreateRunRequest{
		ID:            "run-m4-e2e",
		Goal:          "Ship cross-machine M4 release without sk-live-secret1234567890",
		Strategy:      StrategyDAG,
		PreferredNode: "dev-linux-01",
		Nodes: []DAGNodeSpec{
			{ID: "plan", Title: "Plan", TargetNode: "mac-local", AgentKind: "claude", WorkspaceID: "ws-root", Branch: "main"},
			{ID: "backend", Title: "Go Backend", TargetNode: "dev-linux-01", AgentKind: "codex", DependsOn: []string{"plan"}, WorkspaceID: "ws-go", ParentWorkspaceID: "ws-root", Branch: "feat/m4-go"},
			{ID: "ios", Title: "iOS UI", TargetNode: "mac-local", AgentKind: "claude", DependsOn: []string{"plan"}, WorkspaceID: "ws-ios", ParentWorkspaceID: "ws-root", Branch: "feat/m4-ios"},
			{ID: "gpu-bench", Title: "GPU Eval", TargetNode: "gpu-linux-01", AgentKind: "gemini", DependsOn: []string{"backend"}, RequireGPU: true, WorkspaceID: "ws-gpu", ParentWorkspaceID: "ws-go", Branch: "feat/m4-gpu"},
			{ID: "release", Title: "Release Gate", TargetNode: "dev-linux-01", AgentKind: "codex", DependsOn: []string{"ios", "gpu-bench"}, WorkspaceID: "ws-rel", ParentWorkspaceID: "ws-root", Branch: "release/m4"},
		},
	})
	if err != nil {
		t.Fatalf("CreateRun failed: %v", err)
	}
	if strings.Contains(run.Goal, "sk-live-secret") {
		t.Fatalf("goal was not redacted: %s", run.Goal)
	}
	if len(run.Nodes) != 5 || len(run.Edges) != 5 || len(run.Lineage) != 5 {
		t.Fatalf("unexpected graph sizes: nodes=%d edges=%d lineage=%d", len(run.Nodes), len(run.Edges), len(run.Lineage))
	}
	waves, _, err := ValidateAndTopoSort(run.Nodes)
	if err != nil || len(waves) != 4 {
		t.Fatalf("expected 4 deterministic waves, got %v (err=%v)", waves, err)
	}

	// Verify 0600 file permissions on Unix.
	if runtime.GOOS != "windows" {
		info, serr := os.Stat(storePath)
		if serr != nil {
			t.Fatalf("stat store file: %v", serr)
		}
		if info.Mode().Perm() != 0o600 {
			t.Fatalf("expected 0600 mode, got %04o", info.Mode().Perm())
		}
	}

	// Execute wave 0 -> 1 -> 2 across 3 machines.
	if _, node, err := store.DispatchNode(DispatchNodeRequest{RunID: run.ID, NodeID: "plan", TargetNode: "mac-local"}); err != nil || node.Status != NodeRunning {
		t.Fatalf("dispatch plan failed: status=%v err=%v", node.Status, err)
	}
	run, _, err = store.CompleteNode(CompleteNodeRequest{RunID: run.ID, NodeID: "plan", Status: NodePassed, Summary: "Plan locked"})
	if err != nil {
		t.Fatalf("complete plan: %v", err)
	}
	for _, id := range []string{"backend", "ios"} {
		if _, _, err := store.DispatchNode(DispatchNodeRequest{RunID: run.ID, NodeID: id}); err != nil {
			t.Fatalf("dispatch %s: %v", id, err)
		}
		if _, _, err := store.CompleteNode(CompleteNodeRequest{RunID: run.ID, NodeID: id, Status: NodePassed, Summary: id + " ok", FilesChanged: []string{id + ".go"}}); err != nil {
			t.Fatalf("complete %s: %v", id, err)
		}
	}
	if _, _, err := store.DispatchNode(DispatchNodeRequest{RunID: run.ID, NodeID: "gpu-bench", TargetNode: "gpu-linux-01"}); err != nil {
		t.Fatalf("dispatch gpu-bench: %v", err)
	}
	if _, _, err := store.CompleteNode(CompleteNodeRequest{RunID: run.ID, NodeID: "gpu-bench", Status: NodePassed, Summary: "bench ok"}); err != nil {
		t.Fatalf("complete gpu-bench: %v", err)
	}

	// Open DecisionGate blocking node "release".
	gate, err := store.AskGate(AskGateRequest{
		ID:              "gate-rel-1",
		RunID:           run.ID,
		NodeID:          "release",
		Question:        "Promote M4 build to staging?",
		ContextRedacted: "Bearer supersecrettoken1234567890",
		Options:         []string{"promote", "hold"},
	})
	if err != nil {
		t.Fatalf("AskGate: %v", err)
	}
	if gate.TimeoutSec != DefaultGateTimeoutSec || gate.Status != GatePending || gate.Nonce == "" {
		t.Fatalf("unexpected gate: %+v", gate)
	}
	if strings.Contains(gate.ContextRedacted, "supersecrettoken") {
		t.Fatalf("gate context not redacted: %s", gate.ContextRedacted)
	}
	gotMsg := GateDecisionSigningMessage(gate.ID, true, "promote", gate.Nonce, 1733572800000)
	wantMsg := "airtty-gate-v1:\ngate-rel-1\ntrue\npromote\n" + gate.Nonce + "\n1733572800000"
	if gotMsg != wantMsg {
		t.Fatalf("signing message mismatch:\ngot:  %q\nwant: %q", gotMsg, wantMsg)
	}

	// Concurrent CAS resolution: exactly 1 goroutine wins, all others get ErrGateAlreadyResolved.
	var wins, conflicts atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, rerr := store.ResolveGate(ResolveGateRequest{
				GateID:         gate.ID,
				Allow:          true,
				SelectedOption: "promote",
				ActorDeviceID:  "iphone-16",
			})
			switch {
			case rerr == nil:
				wins.Add(1)
			case errors.Is(rerr, ErrGateAlreadyResolved):
				conflicts.Add(1)
			default:
				t.Errorf("unexpected ResolveGate error: %v", rerr)
			}
		}()
	}
	wg.Wait()
	if wins.Load() != 1 || conflicts.Load() != 7 {
		t.Fatalf("expected 1 win / 7 conflicts, got wins=%d conflicts=%d", wins.Load(), conflicts.Load())
	}

	run, _, err = store.CompleteNode(CompleteNodeRequest{RunID: run.ID, NodeID: "release", Status: NodePassed, Summary: "released"})
	if err != nil {
		t.Fatalf("complete release: %v", err)
	}
	if run.Status != RunPassed {
		t.Fatalf("expected run status passed, got %s", run.Status)
	}
}

func TestDecisionGateExpiryAndCycleDetectionAndSymlinkRejection(t *testing.T) {
	dir := t.TempDir()
	store := NewRunStore(filepath.Join(dir, "runs.json"))
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	store.SetClockForTest(func() time.Time { return now })

	// Cycle rejected.
	if _, err := store.CreateRun(CreateRunRequest{
		Goal:     "cyclic",
		Strategy: StrategyDAG,
		Nodes: []DAGNodeSpec{
			{ID: "a", DependsOn: []string{"b"}},
			{ID: "b", DependsOn: []string{"a"}},
		},
	}); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected, got %v", err)
	}

	run, err := store.CreateRun(CreateRunRequest{
		ID:       "run-exp",
		Goal:     "expiry test",
		Strategy: StrategyRace,
		Nodes: []DAGNodeSpec{
			{ID: "n1"},
			{ID: "n2"},
		},
	})
	if err != nil {
		t.Fatalf("CreateRun: %v", err)
	}
	gate, err := store.AskGate(AskGateRequest{RunID: run.ID, NodeID: "n1", Question: "Approve?", TimeoutSec: 60})
	if err != nil {
		t.Fatalf("AskGate: %v", err)
	}
	now = now.Add(61 * time.Second)
	expiredGate, err := store.ResolveGate(ResolveGateRequest{GateID: gate.ID, Allow: true})
	if !errors.Is(err, ErrGateExpired) || expiredGate.Status != GateExpired {
		t.Fatalf("expected ErrGateExpired with status expired, got status=%s err=%v", expiredGate.Status, err)
	}

	// Race strategy skips sibling on win.
	run, _, err = store.CompleteNode(CompleteNodeRequest{RunID: run.ID, NodeID: "n1", Status: NodePassed})
	if err != nil {
		t.Fatalf("CompleteNode race winner: %v", err)
	}
	if run.Status != RunPassed || run.Nodes[1].Status != NodeSkipped {
		t.Fatalf("expected race winner passed & sibling skipped, got run=%s n2=%s", run.Status, run.Nodes[1].Status)
	}

	// Symlink rejection (file + ancestor directory) on Unix.
	if runtime.GOOS != "windows" {
		target := filepath.Join(dir, "real.json")
		if err := os.WriteFile(target, []byte(`{"version":1,"runs":[]}`), 0o600); err != nil {
			t.Fatal(err)
		}
		linkFile := filepath.Join(dir, "link.json")
		if err := os.Symlink(target, linkFile); err != nil {
			t.Fatal(err)
		}
		symStore := NewRunStore(linkFile)
		if _, err := symStore.ListRuns(); !errors.Is(err, ErrSymlinkForbidden) {
			t.Fatalf("expected ErrSymlinkForbidden reading symlink file, got %v", err)
		}
		if _, err := symStore.CreateRun(CreateRunRequest{Goal: "blocked"}); !errors.Is(err, ErrSymlinkForbidden) {
			t.Fatalf("expected ErrSymlinkForbidden writing symlink file, got %v", err)
		}

		realSub := filepath.Join(dir, "realsub")
		if err := os.MkdirAll(realSub, 0o700); err != nil {
			t.Fatal(err)
		}
		linkDir := filepath.Join(dir, "linksub")
		if err := os.Symlink(realSub, linkDir); err != nil {
			t.Fatal(err)
		}
		dirSymStore := NewRunStore(filepath.Join(linkDir, "runs.json"))
		if _, err := dirSymStore.CreateRun(CreateRunRequest{Goal: "blocked"}); !errors.Is(err, ErrSymlinkForbidden) {
			t.Fatalf("expected ErrSymlinkForbidden for symlink ancestor dir, got %v", err)
		}
	}
}

func TestPrepareHandoffRealGitRepoAndHints(t *testing.T) {
	repo := t.TempDir()
	runGit := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Dir = repo
		cmd.Env = append(sanitizedGitEnv(),
			"GIT_AUTHOR_NAME=AirTTY Test",
			"GIT_AUTHOR_EMAIL=test@airtty.local",
			"GIT_COMMITTER_NAME=AirTTY Test",
			"GIT_COMMITTER_EMAIL=test@airtty.local",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
		return strings.TrimSpace(string(out))
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "app.go"), []byte("package app\n\nconst V = 1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "init")

	// Dirty tracked file + multibyte UTF-8 text.
	if err := os.WriteFile(filepath.Join(repo, "app.go"), []byte("package app\n\nconst V = 2 // 跨机交接测试\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	pkg, err := PrepareHandoff(context.Background(), HandoffRequest{
		RepoRoot:     repo,
		SourceNode:   "mac-local",
		TargetNode:   "dev-linux-01",
		Summary:      "Resume refactor; token=sk-live-secret1234567890abcd",
		EnvHintKeys:  []string{"node_env", "GOFLAGS", "OPENAI_API_KEY", "AWS_SECRET_ACCESS_KEY", "GOFLAGS=-mod=readonly", "RUSTFLAGS", "DATABASE_URL"},
		SuspendLocal: true,
	})
	if err != nil {
		t.Fatalf("PrepareHandoff failed: %v", err)
	}
	if !strings.HasPrefix(pkg.TempBranch, HandoffBranchPrefix) {
		t.Fatalf("unexpected tempBranch: %s", pkg.TempBranch)
	}
	if !pkg.LocalSuspended || pkg.PatchTruncated || pkg.PatchBytes == 0 || !strings.Contains(pkg.Patch, "const V = 2") {
		t.Fatalf("unexpected handoff patch metadata: bytes=%d trunc=%v suspended=%v", pkg.PatchBytes, pkg.PatchTruncated, pkg.LocalSuspended)
	}
	if !strings.Contains(pkg.StatusPorcelain, "app.go") {
		t.Fatalf("expected app.go in porcelain status, got %q", pkg.StatusPorcelain)
	}
	if strings.Contains(pkg.SummaryRedacted, "sk-live-secret") {
		t.Fatalf("summary was not redacted: %s", pkg.SummaryRedacted)
	}
	if strings.Join(pkg.EnvHints, ",") != "GOFLAGS,NODE_ENV,RUSTFLAGS" {
		t.Fatalf("expected strictly allowlisted env hint keys only, got %v", pkg.EnvHints)
	}
	// Temp branch ref exists in repo.
	if refSHA := runGit("rev-parse", "--verify", "refs/heads/"+pkg.TempBranch); refSHA != pkg.BaseCommit {
		t.Fatalf("branch ref SHA %s != baseCommit %s", refSHA, pkg.BaseCommit)
	}

	// Unsafe branch ref & non-handoff branch & existing branch overwrite all rejected.
	for _, badBranch := range []string{"--upload-pack=evil", "main", "feat/other", "airtty/handoff-"} {
		if _, err := PrepareHandoff(context.Background(), HandoffRequest{
			RepoRoot:   repo,
			TargetNode: "dev-linux-01",
			Branch:     badBranch,
		}); !errors.Is(err, ErrInvalidBranchRef) {
			t.Fatalf("expected ErrInvalidBranchRef for %q, got %v", badBranch, err)
		}
	}
	// Create-only update-ref MUST refuse overwriting an already-created handoff branch.
	if _, err := PrepareHandoff(context.Background(), HandoffRequest{
		RepoRoot:   repo,
		TargetNode: "dev-linux-01",
		Branch:     pkg.TempBranch,
	}); err == nil {
		t.Fatalf("expected error refusing to overwrite existing handoff branch %s", pkg.TempBranch)
	}

	// Signing framing validation rejects empty/padded id/nonce, non-positive tsMs, C0/DEL/C1/U+2028/U+2029.
	for _, tc := range []struct {
		id, opt, nonce string
		ts             int64
	}{
		{"", "ok", "n1", 100},
		{" g1", "ok", "n1", 100},
		{"g1", "ok", "", 100},
		{"g1", "ok", "n1 ", 100},
		{"g1", "ok", "n1", 0},
		{"g1", "ok", "n1", -1},
		{"g1\ntrue\nDeploy", "", "n1", 100},
		{"g1", "Deploy\nfalse\n", "n1", 100},
		{"g1", "opt\r", "n1", 100},
		{"g1", "opt\u0085", "n1", 100},
		{"g1", "opt\u2028", "n1", 100},
		{"g1", "opt\u2029", "n1", 100},
		{"g1", "ok", "n1\x00", 100},
	} {
		if _, err := BuildGateDecisionSigningMessage(tc.id, true, tc.opt, tc.nonce, tc.ts); err == nil {
			t.Errorf("expected BuildGateDecisionSigningMessage to reject %+v", tc)
		}
	}

	// ResolveGate rejects control chars in selectedOption, decidedAt >= expiresAt, and preserves selectedOption verbatim.
	gStore := NewRunStore(filepath.Join(t.TempDir(), "g.json"))
	gNow := time.Date(2026, 12, 7, 13, 0, 0, 0, time.UTC)
	gStore.SetClockForTest(func() time.Time { return gNow })
	gRun, _ := gStore.CreateRun(CreateRunRequest{ID: "r-opt", Goal: "opt test", Strategy: StrategyDAG})
	gg, _ := gStore.AskGate(AskGateRequest{ID: "g-opt", RunID: gRun.ID, Question: "Pick?", TimeoutSec: 60})
	if _, err := gStore.ResolveGate(ResolveGateRequest{GateID: gg.ID, Allow: true, SelectedOption: "a\nb"}); err == nil {
		t.Fatal("expected newline in selectedOption rejected")
	}
	if _, err := gStore.ResolveGate(ResolveGateRequest{GateID: gg.ID, Allow: true, SelectedOption: "a\tb"}); err == nil {
		t.Fatal("expected tab in selectedOption rejected")
	}
	if _, err := gStore.ResolveGate(ResolveGateRequest{GateID: gg.ID, Allow: true, DecidedAtUnixMs: gg.ExpiresAtUnixMs}); err == nil {
		t.Fatal("expected decidedAt >= expiresAt rejected")
	}
	if _, err := gStore.ResolveGate(ResolveGateRequest{GateID: gg.ID, Allow: true, DecisionSignature: strings.Repeat("a", 513)}); err == nil {
		t.Fatal("expected oversized decisionSignature rejected")
	}
	resolvedOpt, err := gStore.ResolveGate(ResolveGateRequest{GateID: gg.ID, Allow: true, SelectedOption: "Option  Two"})
	if err != nil || resolvedOpt.SelectedOption != "Option  Two" {
		t.Fatalf("expected verbatim selectedOption preserved, got %q err=%v", resolvedOpt.SelectedOption, err)
	}

	// Bounded patch truncation preserves valid UTF-8.
	big := "package app\n// " + strings.Repeat("汉", 400) + "\n"
	if err := os.WriteFile(filepath.Join(repo, "app.go"), []byte(big), 0o644); err != nil {
		t.Fatal(err)
	}
	truncPkg, err := PrepareHandoff(context.Background(), HandoffRequest{
		RepoRoot:      repo,
		TargetNode:    "dev-linux-01",
		MaxPatchBytes: 200,
	})
	if err != nil {
		t.Fatalf("truncated handoff failed: %v", err)
	}
	if !truncPkg.PatchTruncated || !utf8.ValidString(truncPkg.Patch) {
		t.Fatalf("expected truncated valid UTF-8 patch, trunc=%v valid=%v", truncPkg.PatchTruncated, utf8.ValidString(truncPkg.Patch))
	}

	// Handoff hints.
	if h := EvaluateHandoffHint(19, false, 5, 82.5); h == nil || !strings.Contains(h.Reason, "19%") {
		t.Fatalf("expected low-battery unplugged hint, got %+v", h)
	}
	if h := EvaluateHandoffHint(19, true, 5, 82.5); h != nil {
		t.Fatalf("expected nil hint while charging on AC, got %+v", h)
	}
	if h := EvaluateHandoffHint(90, true, 35, 78.0); h == nil || !strings.Contains(h.Reason, "35m") {
		t.Fatalf("expected long-session hint, got %+v", h)
	}
	if h := EvaluateHandoffHint(10, false, 60, 42.0); h != nil {
		t.Fatalf("expected nil hint when remote score below floor, got %+v", h)
	}
	sugg := EvaluateHandoffSuggestion(15, false, 10, []NodeScoreResult{
		{NodeID: "local", Label: "This Mac", Tier: "local", Score: 95, Eligible: true},
		{NodeID: "dev-linux-01", Label: "Linux 01", Tier: "tier3", Score: 84, Eligible: true},
	})
	if sugg == nil || sugg.RecommendedNodeID != "dev-linux-01" {
		t.Fatalf("expected remote tier3 recommendation skipping local, got %+v", sugg)
	}
}
