package agent

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeClock struct {
	mu  sync.RWMutex
	now time.Time
}

func newFakeClock(t time.Time) *fakeClock {
	return &fakeClock{now: t}
}

func (c *fakeClock) Now() time.Time {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.mu.Unlock()
}

func (c *fakeClock) Set(t time.Time) {
	c.mu.Lock()
	c.now = t
	c.mu.Unlock()
}

func TestResumeSchedulerLockedDefaultsAndClamping(t *testing.T) {
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{DisableTicker: true})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	def := sched.GlobalDefaults()
	if def.ApprovalMode != ApprovalModeBalanced {
		t.Fatalf("expected locked default approvalMode=balanced, got %q", def.ApprovalMode)
	}
	if def.QuotaStrategy != QuotaStrategySameEngineResume {
		t.Fatalf("expected locked default quotaStrategy=same_engine_resume, got %q", def.QuotaStrategy)
	}
	if def.DefaultEngine != EngineAuto {
		t.Fatalf("expected defaultEngine=auto, got %q", def.DefaultEngine)
	}
	if strings.Join(def.FallbackOrder, ",") != "claude,codex,gemini,agy,opencode" {
		t.Fatalf("unexpected default fallbackOrder: %v", def.FallbackOrder)
	}
	if def.MaxAutoRetries != 5 || def.FallbackBackoffSec != 900 {
		t.Fatalf("unexpected numeric defaults: retries=%d backoff=%d", def.MaxAutoRetries, def.FallbackBackoffSec)
	}

	// Out-of-range clamping and fallbackOrder deduplication.
	updated, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{
		ApprovalMode:       ApprovalModeAutonomous,
		QuotaStrategy:      QuotaStrategyFailoverChain,
		DefaultEngine:      "CODEX",
		FallbackOrder:      []string{"Gemini", "codex", "gemini", "claude"},
		MaxAutoRetries:     99,
		FallbackBackoffSec: 5,
	})
	if err != nil {
		t.Fatalf("SetGlobalDefaults: %v", err)
	}
	if updated.ApprovalMode != ApprovalModeAutonomous || updated.QuotaStrategy != QuotaStrategyFailoverChain {
		t.Fatalf("unexpected updated enums: %+v", updated)
	}
	if updated.DefaultEngine != "codex" || strings.Join(updated.FallbackOrder, ",") != "gemini,codex,claude" {
		t.Fatalf("unexpected engine normalization: %+v", updated)
	}
	if updated.MaxAutoRetries != 20 || updated.FallbackBackoffSec != 30 {
		t.Fatalf("expected clamped 20/30, got %d/%d", updated.MaxAutoRetries, updated.FallbackBackoffSec)
	}

	// Lower bound & upper bound clamping including explicit 0 via Input DTO.
	zero := 0
	huge := 999999
	clamped, err := sched.SetGlobalDefaultsInput(GlobalAutonomyDefaultsInput{
		MaxAutoRetries:     &zero,
		FallbackBackoffSec: &huge,
	})
	if err != nil {
		t.Fatalf("SetGlobalDefaultsInput: %v", err)
	}
	if clamped.MaxAutoRetries != 1 || clamped.FallbackBackoffSec != 86400 {
		t.Fatalf("expected clamped 1/86400, got %d/%d", clamped.MaxAutoRetries, clamped.FallbackBackoffSec)
	}
	if clamped.ApprovalMode != ApprovalModeBalanced || clamped.QuotaStrategy != QuotaStrategySameEngineResume {
		t.Fatalf("omitted input fields should fall back to locked defaults, got %+v", clamped)
	}

	// Invalid values rejected fail-closed.
	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{ApprovalMode: "yolo"}); !errors.Is(err, ErrInvalidAutonomyInput) {
		t.Fatalf("expected ErrInvalidAutonomyInput for approvalMode=yolo, got %v", err)
	}
	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{QuotaStrategy: "random"}); !errors.Is(err, ErrInvalidAutonomyInput) {
		t.Fatalf("expected ErrInvalidAutonomyInput for invalid quotaStrategy, got %v", err)
	}
	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{DefaultEngine: "unknown"}); !errors.Is(err, ErrInvalidAutonomyInput) {
		t.Fatalf("expected ErrInvalidAutonomyInput for invalid defaultEngine, got %v", err)
	}
	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{FallbackOrder: []string{"auto"}}); !errors.Is(err, ErrInvalidAutonomyInput) {
		t.Fatalf("expected ErrInvalidAutonomyInput for auto in fallbackOrder, got %v", err)
	}
}

func TestResumeSchedulerPerSessionPolicyOverridesAndInheritance(t *testing.T) {
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		DisableTicker: true,
		NowFunc:       clk.Now,
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	// Without override, inherits locked defaults.
	ov, eff, err := sched.SessionPolicy("sess-1")
	if err != nil {
		t.Fatalf("SessionPolicy: %v", err)
	}
	if ov != nil {
		t.Fatalf("expected nil override, got %+v", ov)
	}
	if eff.ApprovalMode != ApprovalModeBalanced || eff.QuotaStrategy != QuotaStrategySameEngineResume ||
		!eff.InheritsApproval || !eff.InheritsQuotaStrategy || !eff.InheritsPreferredEngine || eff.HasSessionOverride {
		t.Fatalf("unexpected default effective policy: %+v", eff)
	}

	// Partial override: only approvalMode=autonomous and targetFailoverEngine=codex.
	mode := ApprovalModeAutonomous
	target := "codex"
	saved, eff2, err := sched.SetSessionPolicy(SessionAutonomyPolicy{
		SessionID:            "sess-1",
		ApprovalMode:         &mode,
		TargetFailoverEngine: &target,
	})
	if err != nil {
		t.Fatalf("SetSessionPolicy: %v", err)
	}
	if saved.UpdatedAtUnixMs != clk.Now().UnixMilli() {
		t.Fatalf("expected updatedAt=%d, got %d", clk.Now().UnixMilli(), saved.UpdatedAtUnixMs)
	}
	if eff2.ApprovalMode != ApprovalModeAutonomous || eff2.InheritsApproval {
		t.Fatalf("expected overridden autonomous approval, got %+v", eff2)
	}
	if eff2.QuotaStrategy != QuotaStrategySameEngineResume || !eff2.InheritsQuotaStrategy {
		t.Fatalf("expected inherited same_engine_resume, got %+v", eff2)
	}
	if eff2.TargetFailoverEngine != "codex" || !eff2.HasSessionOverride {
		t.Fatalf("expected targetFailoverEngine=codex, got %+v", eff2)
	}

	// Global defaults update reflects automatically on inherited fields only.
	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{
		ApprovalMode:  ApprovalModeStrict,
		QuotaStrategy: QuotaStrategyFailoverChain,
		DefaultEngine: "gemini",
	}); err != nil {
		t.Fatalf("SetGlobalDefaults: %v", err)
	}
	_, eff3, err := sched.SessionPolicy("sess-1")
	if err != nil {
		t.Fatalf("SessionPolicy after global update: %v", err)
	}
	if eff3.ApprovalMode != ApprovalModeAutonomous || eff3.QuotaStrategy != QuotaStrategyFailoverChain || eff3.PreferredEngine != "gemini" {
		t.Fatalf("unexpected merged policy: %+v", eff3)
	}

	// Delete restores full inheritance.
	deleted, eff4, err := sched.DeleteSessionPolicy("sess-1")
	if err != nil || !deleted {
		t.Fatalf("DeleteSessionPolicy: deleted=%t err=%v", deleted, err)
	}
	if eff4.ApprovalMode != ApprovalModeStrict || !eff4.InheritsApproval || eff4.HasSessionOverride || eff4.TargetFailoverEngine != "" {
		t.Fatalf("expected full inheritance after delete, got %+v", eff4)
	}
}

func TestResumeSchedulerSameEngineDefaultJitterAndDedup(t *testing.T) {
	baseTime := time.UnixMilli(1_765_000_000_000)
	clk := newFakeClock(baseTime)
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		DisableTicker: true,
		NowFunc:       clk.Now,
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	resetMs := baseTime.Add(45 * time.Minute).UnixMilli()
	task1, ev1, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-dedup",
		NodeID:        "node-mac",
		Engine:        "claude",
		TaskGoal:      "Refactor SSH pool",
		CurrentStep:   "step 1: split transport",
		WorkspaceDir:  "/Users/dev/repo",
		Reason:        QuotaReasonFiveHourLimit,
		ResetAtUnixMs: resetMs,
	}, []string{"codex", "gemini"}) // ignored because default strategy is same_engine_resume!
	if err != nil {
		t.Fatalf("RecordQuotaExhausted: %v", err)
	}
	if ev1 != nil {
		t.Fatalf("expected no immediate failover under default same_engine_resume, got %+v", ev1)
	}
	if task1.Status != ResumeStatusQueued || task1.Engine != "claude" {
		t.Fatalf("expected queued claude task, got %+v", task1)
	}
	jitter := task1.ResumeAtUnixMs - resetMs
	if jitter < MinResumeJitterMs || jitter > MaxResumeJitterMs {
		t.Fatalf("expected jitter in [%d..%d], got %d", MinResumeJitterMs, MaxResumeJitterMs, jitter)
	}

	// Duplicate report for same sessionId while queued updates existing task in place.
	clk.Advance(10 * time.Second)
	newResetMs := baseTime.Add(50 * time.Minute).UnixMilli()
	task2, ev2, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-dedup",
		Engine:        "claude",
		TaskGoal:      "Refactor SSH pool",
		CurrentStep:   "step 2: update unit tests",
		Reason:        QuotaReasonFiveHourLimit,
		ResetAtUnixMs: newResetMs,
	}, nil)
	if err != nil || ev2 != nil {
		t.Fatalf("duplicate RecordQuotaExhausted: ev=%v err=%v", ev2, err)
	}
	if task2.ID != task1.ID {
		t.Fatalf("expected duplicate report to reuse task ID %q, got %q", task1.ID, task2.ID)
	}
	if task2.CurrentStep != "step 2: update unit tests" {
		t.Fatalf("expected updated currentStep, got %q", task2.CurrentStep)
	}
	if got := sched.ListTasks(ResumeTaskFilter{SessionID: "sess-dedup"}); len(got) != 1 {
		t.Fatalf("expected exactly 1 coalesced task, got %d", len(got))
	}

	// When resetAtUnixMs <= now, uses fallbackBackoffSec * 1000.
	tBackoff, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-backoff",
		Engine:        "codex",
		TaskGoal:      "Run benchmarks",
		ResetAtUnixMs: 0,
	}, nil)
	if err != nil {
		t.Fatalf("fallback backoff RecordQuotaExhausted: %v", err)
	}
	expectedBackoff := clk.Now().UnixMilli() + int64(DefaultFallbackBackoffSec)*1000
	if tBackoff.ResumeAtUnixMs != expectedBackoff {
		t.Fatalf("expected fallback resumeAt=%d, got %d", expectedBackoff, tBackoff.ResumeAtUnixMs)
	}
}

func TestResumeSchedulerManualStrategyNeverAutoFires(t *testing.T) {
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	var fired atomic.Int32
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		PollInterval: 10 * time.Millisecond,
		NowFunc:      clk.Now,
		OnDispatch:   func(ResumeDispatchEvent) { fired.Add(1) },
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	manual := QuotaStrategyManual
	if _, _, err := sched.SetSessionPolicy(SessionAutonomyPolicy{
		SessionID:     "sess-manual",
		QuotaStrategy: &manual,
	}); err != nil {
		t.Fatalf("SetSessionPolicy: %v", err)
	}

	task, ev, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-manual",
		Engine:        "claude",
		TaskGoal:      "Deploy staging migration",
		ResetAtUnixMs: clk.Now().Add(time.Minute).UnixMilli(),
	}, []string{"codex", "gemini"})
	if err != nil || ev != nil {
		t.Fatalf("expected paused_manual with no dispatch, ev=%v err=%v", ev, err)
	}
	if task.Status != ResumeStatusPausedManual || task.ResumeAtUnixMs != 0 {
		t.Fatalf("expected paused_manual with resumeAt=0, got %+v", task)
	}

	// Jump clock 24 hours ahead and wait several poll ticks: MUST NOT auto-fire.
	clk.Advance(24 * time.Hour)
	time.Sleep(50 * time.Millisecond)
	if events := sched.SweepDue(); len(events) != 0 || fired.Load() != 0 {
		t.Fatalf("manual task auto-fired! events=%d fired=%d", len(events), fired.Load())
	}

	// Explicit operator TriggerNow succeeds.
	triggered, tev, err := sched.TriggerNow(task.ID)
	if err != nil {
		t.Fatalf("TriggerNow: %v", err)
	}
	if triggered.Status != ResumeStatusDispatched || tev.Trigger != "manual_trigger" || fired.Load() != 1 {
		t.Fatalf("unexpected manual trigger outcome: task=%+v ev=%+v fired=%d", triggered, tev, fired.Load())
	}
}

func TestResumeSchedulerFailoverChainAndAllExhaustedFallback(t *testing.T) {
	baseTime := time.UnixMilli(1_765_000_000_000)
	clk := newFakeClock(baseTime)
	var dispatched []ResumeDispatchEvent
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		DisableTicker: true,
		NowFunc:       clk.Now,
		JitterFunc:    func(string) int64 { return 20_000 },
		OnDispatch:    func(ev ResumeDispatchEvent) { dispatched = append(dispatched, ev) },
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	if _, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{
		QuotaStrategy: QuotaStrategyFailoverChain,
		FallbackOrder: []string{"claude", "codex", "gemini"},
	}); err != nil {
		t.Fatalf("SetGlobalDefaults: %v", err)
	}

	// 1. claude exhausted while codex & gemini healthy -> selects codex per fallbackOrder.
	t1, ev1, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:    "sess-fo-1",
		Engine:       "claude",
		TaskGoal:     "Implement quota bar",
		CurrentStep:  "Wire SwiftUI sparkline",
		WorkspaceDir: "/Users/dev/sshmon",
		Reason:       QuotaReasonFiveHourLimit,
	}, []string{"gemini", "codex"})
	if err != nil || ev1 == nil {
		t.Fatalf("expected immediate failover dispatch, ev=%v err=%v", ev1, err)
	}
	if t1.Status != ResumeStatusDispatched || t1.Engine != "codex" || t1.FailoverFromEngine != "claude" || t1.AttemptCount != 1 {
		t.Fatalf("unexpected failover task: %+v", t1)
	}
	if ev1.Trigger != "auto_failover" {
		t.Fatalf("expected trigger=auto_failover, got %q", ev1.Trigger)
	}
	for _, needle := range []string{"Implement quota bar", "Wire SwiftUI sparkline", "/Users/dev/sshmon", "git status", "git diff", "claude", "codex"} {
		if !strings.Contains(ev1.HandoffPrompt, needle) {
			t.Fatalf("handoffPrompt missing %q:\n%s", needle, ev1.HandoffPrompt)
		}
	}

	// 2. Explicit per-session targetFailoverEngine overrides fallbackOrder even under same_engine_resume default.
	same := QuotaStrategySameEngineResume
	target := "gemini"
	if _, _, err := sched.SetSessionPolicy(SessionAutonomyPolicy{
		SessionID:            "sess-fo-target",
		QuotaStrategy:        &same,
		TargetFailoverEngine: &target,
	}); err != nil {
		t.Fatalf("SetSessionPolicy: %v", err)
	}
	t2, ev2, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID: "sess-fo-target",
		Engine:    "claude",
		TaskGoal:  "Audit shader pipeline",
	}, []string{"codex", "gemini"})
	if err != nil || ev2 == nil || t2.Engine != "gemini" || t2.FailoverFromEngine != "claude" {
		t.Fatalf("expected explicit targetFailoverEngine=gemini dispatch, task=%+v ev=%v err=%v", t2, ev2, err)
	}

	// 3. ALL engines exhausted (only exhausted engine or empty list) -> falls back to queued at earliest reset + jitter.
	earliest := baseTime.Add(12 * time.Minute).UnixMilli()
	later := baseTime.Add(60 * time.Minute).UnixMilli()
	t3, ev3, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:             "sess-fo-all-out",
		Engine:                "claude",
		TaskGoal:              "Complete integration tests",
		Reason:                QuotaReasonWeeklyLimit,
		ResetAtUnixMs:         later,
		EarliestResetAtUnixMs: earliest,
	}, []string{"claude"})
	if err != nil || ev3 != nil {
		t.Fatalf("expected queued fallback when all alternates exhausted, ev=%v err=%v", ev3, err)
	}
	if t3.Status != ResumeStatusQueued || t3.ResumeAtUnixMs != earliest+20_000 {
		t.Fatalf("expected queued at %d, got %+v", earliest+20_000, t3)
	}
	if len(dispatched) != 2 {
		t.Fatalf("expected 2 dispatch callbacks, got %d", len(dispatched))
	}
}

func TestResumeSchedulerWallClockSleepWakeCompensation(t *testing.T) {
	baseTime := time.UnixMilli(1_765_000_000_000)
	clk := newFakeClock(baseTime)
	dispatchedCh := make(chan ResumeDispatchEvent, 2)

	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		PollInterval: 10 * time.Millisecond,
		NowFunc:      clk.Now,
		JitterFunc:   func(string) int64 { return 15_000 },
		OnDispatch:   func(ev ResumeDispatchEvent) { dispatchedCh <- ev },
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	resetMs := baseTime.Add(2 * time.Hour).UnixMilli()
	task, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-sleep",
		Engine:        "claude",
		TaskGoal:      "Finish overnight migration",
		CurrentStep:   "Verify schema checksum",
		WorkspaceDir:  "/tmp/ws",
		ResetAtUnixMs: resetMs,
	}, nil)
	if err != nil {
		t.Fatalf("RecordQuotaExhausted: %v", err)
	}

	// Ensure it does NOT fire early.
	select {
	case ev := <-dispatchedCh:
		t.Fatalf("dispatched prematurely before wall-clock reset: %+v", ev)
	case <-time.After(40 * time.Millisecond):
	}

	// Simulate macOS wake where wall clock jumped 2h + 20s ahead.
	clk.Set(baseTime.Add(2*time.Hour + 20*time.Second))

	select {
	case ev := <-dispatchedCh:
		if ev.Task.ID != task.ID || ev.Trigger != "auto_reset" || ev.Task.Status != ResumeStatusDispatched || ev.Task.AttemptCount != 1 {
			t.Fatalf("unexpected sleep/wake dispatch event: %+v", ev)
		}
		if !strings.Contains(ev.HandoffPrompt, "git status") {
			t.Fatalf("missing git status instruction in handoff prompt: %s", ev.HandoffPrompt)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for overdue task dispatch after wall-clock wake jump")
	}
}

func TestResumeSchedulerAtomic0600PersistenceReloadAndSymlinkReject(t *testing.T) {
	dir := t.TempDir()
	statePath := filepath.Join(dir, AutonomyStateFileName)
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))

	sched1, err := NewResumeScheduler(ResumeSchedulerConfig{
		StatePath:     statePath,
		DisableTicker: true,
		NowFunc:       clk.Now,
		JitterFunc:    func(string) int64 { return 18_000 },
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler(1): %v", err)
	}
	if _, err := sched1.SetGlobalDefaults(GlobalAutonomyDefaults{
		ApprovalMode:       ApprovalModeAutonomous,
		QuotaStrategy:      QuotaStrategySameEngineResume,
		DefaultEngine:      "codex",
		FallbackOrder:      []string{"codex", "claude", "gemini"},
		MaxAutoRetries:     7,
		FallbackBackoffSec: 600,
	}); err != nil {
		t.Fatalf("SetGlobalDefaults: %v", err)
	}
	strict := ApprovalModeStrict
	if _, _, err := sched1.SetSessionPolicy(SessionAutonomyPolicy{
		SessionID:    "sess-persist",
		ApprovalMode: &strict,
	}); err != nil {
		t.Fatalf("SetSessionPolicy: %v", err)
	}
	created, _, err := sched1.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-persist",
		Engine:        "claude",
		TaskGoal:      "Survive daemon restart",
		ResetAtUnixMs: clk.Now().Add(30 * time.Minute).UnixMilli(),
	}, nil)
	if err != nil {
		t.Fatalf("RecordQuotaExhausted: %v", err)
	}
	if err := sched1.Close(); err != nil {
		t.Fatalf("Close(1): %v", err)
	}

	// Verify 0600 permissions and no leftover temp files.
	info, err := os.Stat(statePath)
	if err != nil {
		t.Fatalf("Stat(%s): %v", statePath, err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected autonomy_state.json mode 0600, got %04o", perm)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("ReadDir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != AutonomyStateFileName {
		t.Fatalf("unexpected leftover files in state dir: %v", entries)
	}

	// Reload into a brand-new scheduler instance.
	sched2, err := NewResumeScheduler(ResumeSchedulerConfig{
		StatePath:     statePath,
		DisableTicker: true,
		NowFunc:       clk.Now,
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler(2): %v", err)
	}
	defer sched2.Close()

	if got := sched2.GlobalDefaults(); got.ApprovalMode != ApprovalModeAutonomous || got.MaxAutoRetries != 7 || got.FallbackBackoffSec != 600 {
		t.Fatalf("reloaded defaults mismatch: %+v", got)
	}
	ov, eff, err := sched2.SessionPolicy("sess-persist")
	if err != nil || ov == nil || eff.ApprovalMode != ApprovalModeStrict {
		t.Fatalf("reloaded session policy mismatch: ov=%+v eff=%+v err=%v", ov, eff, err)
	}
	reloadedTask, ok := sched2.GetTask(created.ID)
	if !ok || reloadedTask.TaskGoal != "Survive daemon restart" || reloadedTask.ResumeAtUnixMs != created.ResumeAtUnixMs {
		t.Fatalf("reloaded task mismatch: ok=%t task=%+v", ok, reloadedTask)
	}

	// Symlinked state file MUST be rejected fail-closed.
	symDir := t.TempDir()
	realTarget := filepath.Join(symDir, "real.json")
	if err := os.WriteFile(realTarget, []byte(`{}`), 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	symPath := filepath.Join(symDir, AutonomyStateFileName)
	if err := os.Symlink(realTarget, symPath); err != nil {
		t.Fatalf("Symlink: %v", err)
	}
	if _, err := NewResumeScheduler(ResumeSchedulerConfig{StatePath: symPath, DisableTicker: true}); err == nil {
		t.Fatal("expected symlinked autonomy_state.json to be rejected")
	}
}

func TestResumeSchedulerManualOverridesLifecycleAndNoGoroutineLeak(t *testing.T) {
	before := runtime.NumGoroutine()
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	var completedCount, failedCount atomic.Int32

	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		PollInterval: 10 * time.Millisecond,
		NowFunc:      clk.Now,
		OnComplete:   func(ScheduledResumeTask) { completedCount.Add(1) },
		OnFail:       func(ScheduledResumeTask) { failedCount.Add(1) },
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}

	t1, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-a",
		Engine:        "claude",
		TaskGoal:      "Goal A",
		ResetAtUnixMs: clk.Now().Add(time.Hour).UnixMilli(),
	}, nil)
	if err != nil {
		t.Fatalf("RecordQuotaExhausted(a): %v", err)
	}
	// Reject switching to same engine.
	if _, _, err := sched.SwitchEngineNow(t1.ID, "claude"); !errors.Is(err, ErrInvalidAutonomyInput) {
		t.Fatalf("expected error switching to same engine, got %v", err)
	}
	switched, sev, err := sched.SwitchEngineNow(t1.ID, "codex")
	if err != nil {
		t.Fatalf("SwitchEngineNow: %v", err)
	}
	if switched.Engine != "codex" || switched.FailoverFromEngine != "claude" || sev.Trigger != "manual_switch" {
		t.Fatalf("unexpected switch result: task=%+v ev=%+v", switched, sev)
	}
	// Triggering already dispatched task returns ErrInvalidTaskTransition.
	if _, _, err := sched.TriggerNow(t1.ID); !errors.Is(err, ErrInvalidTaskTransition) {
		t.Fatalf("expected ErrInvalidTaskTransition triggering dispatched task, got %v", err)
	}
	done, err := sched.CompleteTask(t1.ID, TaskCompletionSummary{
		ChangedFiles: []string{"mesh/agent/policy.go"},
		TestsPassed:  true,
		Summary:      "All unit tests passed",
	})
	if err != nil {
		t.Fatalf("CompleteTask: %v", err)
	}
	if done.Status != ResumeStatusCompleted || done.CompletionSummary == nil || !done.CompletionSummary.TestsPassed || completedCount.Load() != 1 {
		t.Fatalf("unexpected completion state: %+v count=%d", done, completedCount.Load())
	}
	// Terminal task cannot be cancelled or switched.
	if _, err := sched.CancelTask(t1.ID); !errors.Is(err, ErrInvalidTaskTransition) {
		t.Fatalf("expected ErrInvalidTaskTransition cancelling completed task, got %v", err)
	}

	// Cancel & fail paths.
	t2, _, _ := sched.RecordQuotaExhausted(QuotaExhaustedRequest{SessionID: "sess-b", Engine: "gemini", TaskGoal: "Goal B"}, nil)
	if cancelled, err := sched.CancelTask(t2.ID); err != nil || cancelled.Status != ResumeStatusCancelled {
		t.Fatalf("CancelTask: %+v err=%v", cancelled, err)
	}
	t3, _, _ := sched.RecordQuotaExhausted(QuotaExhaustedRequest{SessionID: "sess-c", Engine: "codex", TaskGoal: "Goal C"}, nil)
	if failed, err := sched.FailTask(t3.ID, "quota endpoint HTTP 503"); err != nil || failed.Status != ResumeStatusFailed || failedCount.Load() != 1 {
		t.Fatalf("FailTask: %+v err=%v", failed, err)
	}
	// Close idempotently & verify goroutines return to baseline.
	_ = sched.Close()
	_ = sched.Close()

	if _, err := sched.CancelTask("any"); !errors.Is(err, ErrSchedulerClosed) {
		t.Fatalf("expected ErrSchedulerClosed after Close, got %v", err)
	}
	deadline := time.Now().Add(time.Second)
	for runtime.NumGoroutine() > before+1 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if after := runtime.NumGoroutine(); after > before+1 {
		t.Fatalf("possible goroutine leak: before=%d after=%d", before, after)
	}
}

func TestResumeSchedulerSanitizationAndQueueCaps(t *testing.T) {
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		DisableTicker: true,
		NowFunc:       clk.Now,
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	defer sched.Close()

	huge := strings.Repeat("a", MaxAutonomyFieldBytes+1)
	badReqs := []QuotaExhaustedRequest{
		{SessionID: "", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "../escape", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "a/b", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "bad\x00id", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "bad\nid", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "ok", NodeID: "bad\x1bnode", Engine: "claude", TaskGoal: "ok"},
		{SessionID: "ok", Engine: "bad\neng", TaskGoal: "ok"},
		{SessionID: "ok", Engine: "claude", TaskGoal: "bad\x00goal"},
		{SessionID: "ok", Engine: "claude", TaskGoal: "bad\ngoal"},
		{SessionID: "ok", Engine: "claude", TaskGoal: huge},
		{SessionID: "ok", Engine: "claude", TaskGoal: "ok", WorkspaceDir: "bad\rpath"},
		{SessionID: "ok", Engine: "claude", TaskGoal: string([]byte{0xff, 0xfe})},
	}
	for i, req := range badReqs {
		if _, _, err := sched.RecordQuotaExhausted(req, nil); !errors.Is(err, ErrInvalidAutonomyInput) {
			t.Errorf("case %d: expected ErrInvalidAutonomyInput, got %v (req=%+v)", i, err, req)
		}
	}

	// Fill active queued queue to MaxActiveQueuedResumeTasks (256).
	for i := 0; i < MaxActiveQueuedResumeTasks; i++ {
		if _, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
			SessionID: fmt.Sprintf("sess-cap-%d", i),
			Engine:    "claude",
			TaskGoal:  "Queued task",
		}, nil); err != nil {
			t.Fatalf("enqueue %d failed: %v", i, err)
		}
	}
	// 257th distinct session MUST fail with ErrQueueFull.
	if _, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID: "sess-cap-overflow",
		Engine:    "claude",
		TaskGoal:  "Overflow",
	}, nil); !errors.Is(err, ErrQueueFull) {
		t.Fatalf("expected ErrQueueFull at cap, got %v", err)
	}
	// Updating an existing queued session in place still succeeds at cap.
	if _, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:   "sess-cap-0",
		Engine:      "claude",
		TaskGoal:    "Updated queued task",
		CurrentStep: "coalesced",
	}, nil); err != nil {
		t.Fatalf("in-place dedup update should succeed at cap, got %v", err)
	}

	// Verify terminal history pruning to MaxRetainedTerminalResumeTasks (512).
	sched2, _ := NewResumeScheduler(ResumeSchedulerConfig{DisableTicker: true, NowFunc: clk.Now})
	defer sched2.Close()
	for i := 0; i < MaxRetainedTerminalResumeTasks+25; i++ {
		clk.Advance(time.Millisecond)
		tk, _, err := sched2.RecordQuotaExhausted(QuotaExhaustedRequest{
			SessionID: fmt.Sprintf("term-%d", i),
			Engine:    "codex",
			TaskGoal:  "Done task",
		}, nil)
		if err != nil {
			t.Fatalf("enqueue terminal %d: %v", i, err)
		}
		if _, err := sched2.CancelTask(tk.ID); err != nil {
			t.Fatalf("cancel terminal %d: %v", i, err)
		}
	}
	if all := sched2.ListTasks(ResumeTaskFilter{}); len(all) != MaxRetainedTerminalResumeTasks {
		t.Fatalf("expected terminal history pruned to %d, got %d", MaxRetainedTerminalResumeTasks, len(all))
	}
}

func TestResumeSchedulerConcurrentRaceSafety(t *testing.T) {
	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		StatePath:    filepath.Join(t.TempDir(), AutonomyStateFileName),
		PollInterval: 5 * time.Millisecond,
		NowFunc:      clk.Now,
		JitterFunc:   func(string) int64 { return 15_000 },
		OnDispatch:   func(ResumeDispatchEvent) {},
	})
	if err != nil {
		t.Fatalf("NewResumeScheduler: %v", err)
	}
	var wg sync.WaitGroup
	for g := 0; g < 6; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 15; i++ {
				sid := fmt.Sprintf("race-sess-%d", id)
				mode := ApprovalModeAutonomous
				_, _, _ = sched.SetSessionPolicy(SessionAutonomyPolicy{SessionID: sid, ApprovalMode: &mode})
				tk, _, rerr := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
					SessionID:     sid,
					Engine:        "claude",
					TaskGoal:      fmt.Sprintf("goal-%d-%d", id, i),
					ResetAtUnixMs: clk.Now().Add(time.Second).UnixMilli(),
				}, nil)
				if rerr == nil && i%3 == 0 {
					_, _ = sched.CompleteTask(tk.ID, TaskCompletionSummary{TestsPassed: true, Summary: "ok"})
				}
				_ = sched.ListTasks(ResumeTaskFilter{ActiveOnly: true})
				clk.Advance(20 * time.Second)
			}
		}(g)
	}
	wg.Wait()
	_ = sched.Close()
}

func TestResumeSchedulerFiveEngineAllowlistAndLegacyCompat(t *testing.T) {
	stateDir := t.TempDir()
	statePath := filepath.Join(stateDir, AutonomyStateFileName)
	legacy := `{"version":1,"defaults":{"approvalMode":"balanced","quotaStrategy":"failover_chain","defaultEngine":"auto","fallbackOrder":["claude","codex","gemini"],"maxAutoRetries":5,"fallbackBackoffSec":900},"sessionPolicies":{},"tasks":[]}`
	if err := os.WriteFile(statePath, []byte(legacy), 0o600); err != nil {
		t.Fatal(err)
	}

	clk := newFakeClock(time.UnixMilli(1_765_000_000_000))
	sched, err := NewResumeScheduler(ResumeSchedulerConfig{
		StatePath:     statePath,
		DisableTicker: true,
		NowFunc:       clk.Now,
	})
	if err != nil {
		t.Fatalf("load legacy 3-engine state: %v", err)
	}
	defer sched.Close()
	if got := strings.Join(sched.GlobalDefaults().FallbackOrder, ","); got != "claude,codex,gemini" {
		t.Fatalf("legacy 3-engine fallbackOrder = %q, want claude,codex,gemini", got)
	}

	// All 5 engines accepted in global defaults, session policy, exhaustion report, failover, and switch-engine.
	updated, err := sched.SetGlobalDefaults(GlobalAutonomyDefaults{
		QuotaStrategy: QuotaStrategyFailoverChain,
		DefaultEngine: "AGY",
		FallbackOrder: []string{"opencode", "agy", "claude", "codex", "gemini"},
	})
	if err != nil {
		t.Fatalf("SetGlobalDefaults 5 engines: %v", err)
	}
	if updated.DefaultEngine != EngineAgy || strings.Join(updated.FallbackOrder, ",") != "opencode,agy,claude,codex,gemini" {
		t.Fatalf("unexpected 5-engine defaults: %+v", updated)
	}

	pref := "opencode"
	target := "agy"
	_, eff, err := sched.SetSessionPolicy(SessionAutonomyPolicy{
		SessionID:            "sess-5e",
		PreferredEngine:      &pref,
		TargetFailoverEngine: &target,
	})
	if err != nil || eff.PreferredEngine != EngineOpenCode || eff.TargetFailoverEngine != EngineAgy {
		t.Fatalf("unexpected 5-engine session policy: eff=%+v err=%v", eff, err)
	}

	tk, ev, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID: "sess-5e",
		Engine:    "opencode",
		TaskGoal:  "Verify 5-engine failover",
	}, []string{"agy"})
	if err != nil || ev == nil || tk.Engine != EngineAgy || tk.FailoverFromEngine != EngineOpenCode {
		t.Fatalf("expected failover opencode -> agy, got task=%+v ev=%v err=%v", tk, ev, err)
	}

	tk2, _, err := sched.RecordQuotaExhausted(QuotaExhaustedRequest{
		SessionID:     "sess-5e-manual",
		Engine:        "agy",
		TaskGoal:      "Manual switch to opencode",
		ResetAtUnixMs: clk.Now().Add(time.Hour).UnixMilli(),
	}, []string{"agy"})
	if err != nil {
		t.Fatalf("RecordQuotaExhausted agy: %v", err)
	}
	switched, _, err := sched.SwitchEngineNow(tk2.ID, "opencode")
	if err != nil || switched.Engine != EngineOpenCode {
		t.Fatalf("SwitchEngineNow to opencode failed: task=%+v err=%v", switched, err)
	}
}
