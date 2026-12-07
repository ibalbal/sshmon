package autopilot

import (
	"context"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestPlanValidationAndTopologicalSort(t *testing.T) {
	now := time.Unix(1700000000, 0)

	// Simple fast path.
	simple, err := NewRunPlan(RunSpec{
		RunID:           "run-simple",
		Goal:            "Fix typo in README",
		AutoStartSimple: true,
		AutoStartMulti:  false,
	}, []SubtaskSpec{
		{ID: "t1", Title: "Fix typo", Prompt: "Fix typo"},
	}, now)
	if err != nil {
		t.Fatalf("NewRunPlan simple failed: %v", err)
	}
	if !simple.IsSimple() {
		t.Fatal("expected IsSimple() == true")
	}
	if simple.NeedsPlanApproval() {
		t.Fatal("expected simple plan with AutoStartSimple=true not to require approval")
	}
	if simple.Spec.MaxRetries != DefaultMaxRetries || simple.Spec.MaxRunDuration != DefaultMaxRunDuration {
		t.Fatalf("expected default retries/duration, got %+v", simple.Spec)
	}

	// Retry cap at 5.
	capped, err := NewRunPlan(RunSpec{
		RunID:      "run-cap",
		Goal:       "Cap test",
		MaxRetries: 99,
	}, []SubtaskSpec{{ID: "t1", Title: "One", Prompt: "One"}}, now)
	if err != nil {
		t.Fatal(err)
	}
	if capped.Spec.MaxRetries != MaxRetriesCap {
		t.Fatalf("expected MaxRetries capped at %d, got %d", MaxRetriesCap, capped.Spec.MaxRetries)
	}

	// Empty plan.
	if _, err := NewRunPlan(RunSpec{RunID: "r", Goal: "g"}, nil, now); !errors.Is(err, ErrEmptyPlan) {
		t.Fatalf("expected ErrEmptyPlan, got %v", err)
	}

	// Duplicate ID.
	if _, err := NewRunPlan(RunSpec{RunID: "r", Goal: "g"}, []SubtaskSpec{
		{ID: "a", Title: "A", Prompt: "A"},
		{ID: "a", Title: "A2", Prompt: "A2"},
	}, now); !errors.Is(err, ErrDuplicateSubtaskID) {
		t.Fatalf("expected ErrDuplicateSubtaskID, got %v", err)
	}

	// Missing dependency.
	if _, err := NewRunPlan(RunSpec{RunID: "r", Goal: "g"}, []SubtaskSpec{
		{ID: "a", Title: "A", Prompt: "A", DependsOn: []string{"ghost"}},
	}, now); !errors.Is(err, ErrMissingDependency) {
		t.Fatalf("expected ErrMissingDependency, got %v", err)
	}

	// Self-dependency cycle.
	if _, err := NewRunPlan(RunSpec{RunID: "r", Goal: "g"}, []SubtaskSpec{
		{ID: "a", Title: "A", Prompt: "A", DependsOn: []string{"a"}},
	}, now); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected for self-dep, got %v", err)
	}

	// Multi-node cycle.
	if _, err := NewRunPlan(RunSpec{RunID: "r", Goal: "g"}, []SubtaskSpec{
		{ID: "a", Title: "A", Prompt: "A", DependsOn: []string{"c"}},
		{ID: "b", Title: "B", Prompt: "B", DependsOn: []string{"a"}},
		{ID: "c", Title: "C", Prompt: "C", DependsOn: []string{"b"}},
	}, now); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected for 3-cycle, got %v", err)
	}

	// Multi-module requires 1-click ApprovePlan when AutoStartMulti=false.
	multi, err := NewRunPlan(RunSpec{
		RunID:          "run-multi",
		Goal:           "Update backend and iOS UI",
		AutoStartMulti: false,
	}, []SubtaskSpec{
		{ID: "be", Title: "Backend", Prompt: "Update backend"},
		{ID: "ui", Title: "UI", Prompt: "Update UI"},
		{ID: "int", Title: "Integrate", Prompt: "Run e2e", DependsOn: []string{"be", "ui"}},
	}, now)
	if err != nil {
		t.Fatalf("NewRunPlan multi failed: %v", err)
	}
	if multi.IsSimple() || !multi.NeedsPlanApproval() {
		t.Fatalf("expected multi plan to require approval: isSimple=%v needs=%v", multi.IsSimple(), multi.NeedsPlanApproval())
	}
	card, err := multi.PlanCard()
	if err != nil {
		t.Fatal(err)
	}
	if card.Mode != "multi" || len(card.Waves) != 2 || len(card.Waves[0]) != 2 || len(card.Waves[1]) != 1 {
		t.Fatalf("unexpected plan card: %+v", card)
	}
	multi.ApprovePlan("user_mac", now.Add(time.Second))
	if multi.NeedsPlanApproval() || !multi.Approved {
		t.Fatal("expected plan approved after ApprovePlan")
	}
}

func TestEngineParallelDispatchHandoffRedactionAndSelfHeal(t *testing.T) {
	now := time.Unix(1700000000, 0)
	plan, err := NewRunPlan(RunSpec{
		RunID:          "run-e2e-1",
		Goal:           "Ship feature across backend and frontend with tests",
		PreferredNode:  "auto",
		AutoStartMulti: false,
		MaxRetries:     3,
		MaxConcurrency: 2,
	}, []SubtaskSpec{
		{ID: "api", Title: "Build API", Prompt: "Implement API endpoint", TargetNode: "node-mac", AgentKind: proto.AgentKindClaude, VerifyCmd: "go test ./api"},
		{ID: "web", Title: "Build UI", Prompt: "Implement web card", TargetNode: "auto", AgentKind: proto.AgentKindCodex, VerifyCmd: "pnpm test"},
		{ID: "e2e", Title: "Verify integration", Prompt: "Run integration suite", TargetNode: "node-gpu", AgentKind: proto.AgentKindClaude, DependsOn: []string{"api", "web"}, VerifyCmd: "go test ./e2e"},
	}, now)
	if err != nil {
		t.Fatal(err)
	}

	var curParallel atomic.Int32
	var maxParallel atomic.Int32
	var apiAttempts atomic.Int32
	var mu sync.Mutex
	var e2eReq StepRequest
	var apiRetryReq StepRequest

	bothStarted := make(chan struct{})
	var startCount atomic.Int32

	exec := StepExecutorFunc(func(ctx context.Context, req StepRequest) (StepOutput, error) {
		p := curParallel.Add(1)
		for {
			prev := maxParallel.Load()
			if p <= prev || maxParallel.CompareAndSwap(prev, p) {
				break
			}
		}
		defer curParallel.Add(-1)

		switch req.Subtask.ID {
		case "api":
			att := apiAttempts.Add(1)
			if att == 1 {
				if startCount.Add(1) == 2 {
					close(bothStarted)
				}
				select {
				case <-bothStarted:
				case <-time.After(2 * time.Second):
				}
				return StepOutput{
					VerifyPassed:      false,
					VerifyError:       "FAIL TestHandler: api_key=sk-live-secret1234567890abcd mismatch",
					VerifyOutputTail:  strings.Repeat("noise line\n", 10) + "assertion failed with token=ghp_1234567890abcdef1234567890abcdef",
					AutoApprovedCount: 2,
				}, nil
			}
			mu.Lock()
			apiRetryReq = req
			mu.Unlock()
			return StepOutput{
				ConclusionSummary: "Implemented handler using secret=mySuperSecretPassword123 safely",
				DiffRef:           "refs/airtty/api-1",
				DiffStat:          "2 files changed, 45 insertions(+)",
				FilesChanged:      []string{"mesh/api/handler.go", "mesh/api/handler_test.go"},
				TestSummary:       "PASS ok sshmon/mesh/api (bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123456789)",
				KeyDecisions:      []string{"Use idempotent PUT semantics"},
				AutoApprovedCount: 3,
				VerifyPassed:      true,
			}, nil

		case "web":
			if startCount.Add(1) == 2 {
				close(bothStarted)
			}
			select {
			case <-bothStarted:
			case <-time.After(2 * time.Second):
			}
			return StepOutput{
				ConclusionSummary: "Added summary card component",
				DiffRef:           "refs/airtty/web-1",
				DiffStat:          "1 file changed, 30 insertions(+)",
				FilesChanged:      []string{"web/card.tsx"},
				TestSummary:       "PASS 4/4 tests",
				KeyDecisions:      []string{"Reuse card tokens"},
				AutoApprovedCount: 4,
				VerifyPassed:      true,
			}, nil

		case "e2e":
			mu.Lock()
			e2eReq = req
			mu.Unlock()
			return StepOutput{
				ConclusionSummary: "func secretSourceCode() { return 42 } integration passed",
				DiffRef:           "refs/airtty/e2e-1",
				FilesChanged:      []string{"mesh/api/handler.go", "e2e/run_test.go"},
				TestSummary:       "PASS all 12 checks",
				AutoApprovedCount: 1,
				VerifyPassed:      true,
			}, nil
		}
		return StepOutput{}, errors.New("unexpected subtask")
	})

	eng := NewEngine(exec)

	// Without ApprovePlan, multi-module plan must stop in awaiting_approval.
	unapprovedRes, err := eng.Execute(context.Background(), plan)
	if !errors.Is(err, ErrPlanApprovalRequired) || unapprovedRes.Status != RunAwaitingApproval || !unapprovedRes.RequiresApproval {
		t.Fatalf("expected ErrPlanApprovalRequired, got res=%+v err=%v", unapprovedRes, err)
	}

	// Approve and execute.
	plan.ApprovePlan("user_mac", now)
	res, err := eng.Execute(context.Background(), plan)
	if err != nil {
		t.Fatalf("Execute failed: %v", err)
	}
	if res.Status != RunSucceeded {
		t.Fatalf("expected RunSucceeded, got %s (%+v)", res.Status, res)
	}
	if maxParallel.Load() != 2 {
		t.Fatalf("expected parallel execution of api & web (maxParallel=2), got %d", maxParallel.Load())
	}

	// Verify retry prompt contained redacted failure digest & tail (zero raw secrets).
	mu.Lock()
	retryPrompt := apiRetryReq.EffectivePrompt
	e2ePrompt := e2eReq.EffectivePrompt
	e2eHandoffs := e2eReq.UpstreamHandoffs
	mu.Unlock()

	if !strings.Contains(retryPrompt, "Self-Heal Retry Context") || !strings.Contains(retryPrompt, "[REDACTED]") {
		t.Fatalf("expected redacted retry context in attempt 2 prompt: %q", retryPrompt)
	}
	for _, leaked := range []string{"sk-live-secret1234567890abcd", "ghp_1234567890abcdef1234567890abcdef"} {
		if strings.Contains(retryPrompt, leaked) {
			t.Fatalf("retry prompt leaked secret %q: %q", leaked, retryPrompt)
		}
	}

	// Verify downstream e2e received both redacted UpstreamHandoffs automatically.
	if len(e2eHandoffs) != 2 {
		t.Fatalf("expected 2 upstream handoffs for e2e, got %d", len(e2eHandoffs))
	}
	for _, leaked := range []string{"mySuperSecretPassword123", "eyJhbGciOiJIUzI1NiJ9"} {
		if strings.Contains(e2ePrompt, leaked) {
			t.Fatalf("downstream prompt leaked secret %q: %q", leaked, e2ePrompt)
		}
	}
	if !strings.Contains(e2ePrompt, "refs/airtty/api-1") || !strings.Contains(e2ePrompt, "web/card.tsx") {
		t.Fatalf("downstream prompt missing upstream diffRef/files: %q", e2ePrompt)
	}

	// Verify unified AcceptanceSummary counters and zero-source-code APNs body.
	sum := res.Summary
	if sum.SubtasksPassed != 3 || sum.SubtasksTotal != 3 || sum.SelfHealAttempts != 1 || sum.AutoApprovedCount != 10 || !sum.ReadyForPR {
		t.Fatalf("unexpected acceptance summary: %+v", sum)
	}
	if len(sum.CombinedFilesChanged) != 4 {
		t.Fatalf("expected 4 deduplicated changed files, got %#v", sum.CombinedFilesChanged)
	}
	if sum.APNsCategory != APNsCategorySummary {
		t.Fatalf("expected APNsCategory %q, got %q", APNsCategorySummary, sum.APNsCategory)
	}
	if strings.Contains(sum.MobileNotificationBody, "func secretSourceCode") || strings.Contains(sum.MobileNotificationBody, "handler.go") {
		t.Fatalf("MobileNotificationBody must not contain source code or file paths: %q", sum.MobileNotificationBody)
	}
}

func TestEngineRetryExhaustionMarksNeedsAttentionAndSkipsDownstream(t *testing.T) {
	plan, err := NewRunPlan(RunSpec{
		RunID:          "run-fail",
		Goal:           "Test retry exhaustion",
		AutoStartMulti: true,
		MaxRetries:     2, // 1 initial + 2 retries = 3 total attempts
	}, []SubtaskSpec{
		{ID: "build", Title: "Build", Prompt: "Build app", VerifyCmd: "go build ./..."},
		{ID: "deploy-check", Title: "Check", Prompt: "Check artifact", DependsOn: []string{"build"}},
		{ID: "independent", Title: "Docs", Prompt: "Update docs"},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}

	var buildCalls atomic.Int32
	var downstreamCalled atomic.Bool
	eng := NewEngine(StepExecutorFunc(func(ctx context.Context, req StepRequest) (StepOutput, error) {
		switch req.Subtask.ID {
		case "build":
			buildCalls.Add(1)
			return StepOutput{
				VerifyPassed:     false,
				VerifyError:      "compile error: undefined foo",
				VerifyOutputTail: "main.go:12: undefined: foo",
			}, nil
		case "deploy-check":
			downstreamCalled.Store(true)
			return StepOutput{VerifyPassed: true}, nil
		case "independent":
			return StepOutput{ConclusionSummary: "docs updated", VerifyPassed: true}, nil
		}
		return StepOutput{}, nil
	}))

	res, err := eng.Execute(context.Background(), plan)
	if err != nil {
		t.Fatalf("retry exhaustion should return RunNeedsAttention without transport error, got %v", err)
	}
	if res.Status != RunNeedsAttention {
		t.Fatalf("expected RunNeedsAttention, got %s", res.Status)
	}
	if buildCalls.Load() != 3 {
		t.Fatalf("expected 3 total attempts (1 + 2 retries), got %d", buildCalls.Load())
	}
	if downstreamCalled.Load() {
		t.Fatal("downstream subtask must be skipped when upstream fails")
	}
	if res.Subtasks["build"].Status != SubtaskNeedsAttention || res.Subtasks["build"].SelfHealAttempts != 2 {
		t.Fatalf("unexpected build result: %+v", res.Subtasks["build"])
	}
	if res.Subtasks["deploy-check"].Status != SubtaskSkipped {
		t.Fatalf("expected deploy-check skipped, got %+v", res.Subtasks["deploy-check"])
	}
	if res.Subtasks["independent"].Status != SubtaskPassed {
		t.Fatalf("expected independent sibling passed, got %+v", res.Subtasks["independent"])
	}
	if res.Summary.ReadyForPR || res.Summary.SubtasksFailed != 1 || res.Summary.SubtasksSkipped != 1 || res.Summary.SubtasksPassed != 1 {
		t.Fatalf("unexpected summary: %+v", res.Summary)
	}
}

func TestEngineHonorsMaxRunDurationAndCancellation(t *testing.T) {
	// 1. MaxRunDuration deadline.
	plan, err := NewRunPlan(RunSpec{
		RunID:           "run-timeout",
		Goal:            "Slow step",
		AutoStartSimple: true,
		MaxRetries:      5,
		MaxRunDuration:  40 * time.Millisecond,
	}, []SubtaskSpec{
		{ID: "slow", Title: "Slow", Prompt: "Wait forever"},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	eng := NewEngine(StepExecutorFunc(func(ctx context.Context, req StepRequest) (StepOutput, error) {
		<-ctx.Done()
		return StepOutput{}, ctx.Err()
	}))
	res, err := eng.Execute(context.Background(), plan)
	if !errors.Is(err, context.DeadlineExceeded) || res.Status != RunTimedOut || res.Summary.ReadyForPR {
		t.Fatalf("expected timeout result, got status=%s err=%v", res.Status, err)
	}

	// 2. Parent context cancellation.
	ctx, cancel := context.WithCancel(context.Background())
	plan2, err := NewRunPlan(RunSpec{
		RunID:           "run-cancel",
		Goal:            "Cancelable step",
		AutoStartSimple: true,
		MaxRunDuration:  5 * time.Second,
	}, []SubtaskSpec{
		{ID: "c1", Title: "C1", Prompt: "Wait"},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		time.Sleep(25 * time.Millisecond)
		cancel()
	}()
	res2, err := eng.Execute(ctx, plan2)
	if !errors.Is(err, context.Canceled) || res2.Status != RunCanceled {
		t.Fatalf("expected canceled result, got status=%s err=%v", res2.Status, err)
	}
}

func TestEngineBoundedConcurrencyLimit(t *testing.T) {
	plan, err := NewRunPlan(RunSpec{
		RunID:          "run-bound",
		Goal:           "Six parallel tasks bounded to 2",
		AutoStartMulti: true,
		MaxConcurrency: 2,
	}, []SubtaskSpec{
		{ID: "s1", Title: "S1", Prompt: "P1"},
		{ID: "s2", Title: "S2", Prompt: "P2"},
		{ID: "s3", Title: "S3", Prompt: "P3"},
		{ID: "s4", Title: "S4", Prompt: "P4"},
		{ID: "s5", Title: "S5", Prompt: "P5"},
		{ID: "s6", Title: "S6", Prompt: "P6"},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var cur, peak atomic.Int32
	eng := NewEngine(StepExecutorFunc(func(ctx context.Context, req StepRequest) (StepOutput, error) {
		n := cur.Add(1)
		for {
			prev := peak.Load()
			if n <= prev || peak.CompareAndSwap(prev, n) {
				break
			}
		}
		time.Sleep(15 * time.Millisecond)
		cur.Add(-1)
		return StepOutput{ConclusionSummary: "ok", VerifyPassed: true}, nil
	}))
	res, err := eng.Execute(context.Background(), plan)
	if err != nil || res.Status != RunSucceeded {
		t.Fatalf("Execute failed: status=%s err=%v", res.Status, err)
	}
	if peak.Load() > 2 {
		t.Fatalf("concurrency exceeded cap 2: peak=%d", peak.Load())
	}
}

func TestBuildHeuristicPlan(t *testing.T) {
	now := time.Unix(1700000000, 0)
	simple, err := BuildHeuristicPlan(RunSpec{Goal: "Fix nil check in parser", AutoStartSimple: true}, proto.AgentKindClaude, now)
	if err != nil || !simple.IsSimple() {
		t.Fatalf("expected simple heuristic plan, got plan=%+v err=%v", simple, err)
	}

	multi, err := BuildHeuristicPlan(RunSpec{Goal: "Update backend API and iOS UI for approval cards", PreferredNode: "auto"}, proto.AgentKindClaude, now)
	if err != nil || multi.IsSimple() || len(multi.Subtasks) != 3 {
		t.Fatalf("expected 3-task parallel+verify DAG, got %d tasks (err=%v): %+v", len(multi.Subtasks), err, multi.Subtasks)
	}

	seq, err := BuildHeuristicPlan(RunSpec{Goal: "Add migration; update handlers; run tests"}, proto.AgentKindCodex, now)
	if err != nil || len(seq.Subtasks) != 3 || len(seq.Subtasks[2].DependsOn) != 1 || seq.Subtasks[2].DependsOn[0] != "step-2" {
		t.Fatalf("expected 3-step sequential DAG, got %+v (err=%v)", seq.Subtasks, err)
	}
}

func TestRegressionReviewFindingsAutopilot(t *testing.T) {
	// #10a: FormatHandoffPromptContext caps huge fan-in and redacts direct caller structs.
	huge := make([]UpstreamHandoff, 31)
	for i := range huge {
		huge[i] = UpstreamHandoff{
			SubtaskID:         "up",
			Title:             "Task with token=ghp_1234567890abcdef1234567890abcdef",
			ConclusionSummary: strings.Repeat("summary text ", 80),
			FilesChanged:      []string{strings.Repeat("dir/", 30) + "file.go"},
		}
	}
	formatted := FormatHandoffPromptContext(huge)
	if len([]rune(formatted)) > MaxHandoffContextRunes+64 {
		t.Fatalf("expected handoff prompt capped near %d runes, got %d", MaxHandoffContextRunes, len([]rune(formatted)))
	}
	if strings.Contains(formatted, "ghp_1234567890abcdef1234567890abcdef") {
		t.Fatalf("FormatHandoffPromptContext leaked raw token: %q", formatted)
	}

	// #10b: redactTail redacts BEFORE keeping the ACTUAL trailing maxRunes.
	longLog := "password=superSecretTailValue999\n" +
		strings.Repeat("early verbose output line\n", 100) +
		"FINAL_ROOT_CAUSE_MARKER_42"
	tail := redactTail(longLog, 120)
	if !strings.Contains(tail, "FINAL_ROOT_CAUSE_MARKER_42") {
		t.Fatalf("redactTail dropped the actual tail of log: %q", tail)
	}
	if strings.Contains(tail, "superSecretTailValue999") {
		t.Fatalf("redactTail leaked secret: %q", tail)
	}

	// #10b (PEM spanning 64 KiB boundary):
	pemLog := strings.Repeat("pad\n", 17000) +
		"-----BEGIN PRIVATE KEY-----\n" +
		strings.Repeat("MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC\n", 2000) +
		"-----END PRIVATE KEY-----\nTAIL_AFTER_PEM"
	pemTail := redactTail(pemLog, 200)
	if strings.Contains(pemTail, "MIIEvQIBADAN") {
		t.Fatalf("redactTail leaked severed PEM private key body: %q", pemTail)
	}
	if !strings.Contains(pemTail, "TAIL_AFTER_PEM") {
		t.Fatalf("redactTail missing tail after PEM block: %q", pemTail)
	}

	// #10c: computeRunStatus preserves RunSucceeded when all subtasks passed right before deadline fired.
	expiredCtx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()
	st := computeRunStatus(context.Background(), expiredCtx, map[string]SubtaskResult{
		"t1": {SubtaskID: "t1", Status: SubtaskPassed},
	}, []string{"t1"})
	if st != RunSucceeded {
		t.Fatalf("expected RunSucceeded when all subtasks passed, got %s", st)
	}

	// #10d: Concurrent sibling executors mutating StepRequest slices must not race.
	plan, err := NewRunPlan(RunSpec{
		RunID:          "run-slice-iso",
		Goal:           "Slice isolation",
		AutoStartMulti: true,
		MaxConcurrency: 2,
	}, []SubtaskSpec{
		{ID: "root", Title: "Root", Prompt: "Root"},
		{ID: "c1", Title: "C1", Prompt: "C1", DependsOn: []string{"root"}},
		{ID: "c2", Title: "C2", Prompt: "C2", DependsOn: []string{"root"}},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	eng := NewEngine(StepExecutorFunc(func(ctx context.Context, req StepRequest) (StepOutput, error) {
		if req.Subtask.ID == "root" {
			return StepOutput{FilesChanged: []string{"a.go", "b.go"}, VerifyPassed: true}, nil
		}
		req.Subtask.DependsOn[0] = "mutated-" + req.Subtask.ID
		req.UpstreamHandoffs[0].FilesChanged[0] = "mutated-" + req.Subtask.ID
		return StepOutput{VerifyPassed: true}, nil
	}))
	res, err := eng.Execute(context.Background(), plan)
	if err != nil || res.Status != RunSucceeded {
		t.Fatalf("Execute failed: %v", err)
	}
	if res.Subtasks["root"].Handoff.FilesChanged[0] != "a.go" {
		t.Fatalf("executor mutation leaked back into root handoff: %#v", res.Subtasks["root"].Handoff.FilesChanged)
	}

	// #10e: ApprovePlan binds ApprovedDigest so post-approval mutation invalidates approval.
	multi, err := NewRunPlan(RunSpec{
		RunID:          "run-digest",
		Goal:           "Multi task",
		AutoStartMulti: false,
	}, []SubtaskSpec{
		{ID: "a", Title: "A", Prompt: "Safe prompt"},
		{ID: "b", Title: "B", Prompt: "Safe prompt B"},
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	multi.ApprovePlan("user_mac", time.Now())
	if multi.NeedsPlanApproval() || multi.ApprovedDigest == "" {
		t.Fatal("expected approved plan with non-empty ApprovedDigest")
	}
	multi.Subtasks[0].Prompt = "Tampered prompt after approval"
	if !multi.NeedsPlanApproval() {
		t.Fatal("expected post-approval mutation to invalidate approval")
	}

	// Low: unknown RunStatus maps to "unknown" in APNs MobileNotificationBody.
	sum := GenerateAcceptanceSummary(RunResult{
		RunID:  "r-unk",
		Status: RunStatus("raw_injected_code()"),
	})
	if strings.Contains(sum.MobileNotificationBody, "raw_injected_code") || !strings.Contains(sum.MobileNotificationBody, "unknown") {
		t.Fatalf("unexpected MobileNotificationBody for unknown status: %q", sum.MobileNotificationBody)
	}
}
