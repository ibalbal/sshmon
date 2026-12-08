package agent

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Autonomy & auto-resume scheduler bounds and locked defaults.
const (
	AutonomyStateFileName      = "autonomy_state.json"
	autonomyStateSchemaVersion = 1

	DefaultMaxAutoRetries     = 5
	MinMaxAutoRetries         = 1
	MaxMaxAutoRetries         = 20
	DefaultFallbackBackoffSec = 900
	MinFallbackBackoffSec     = 30
	MaxFallbackBackoffSec     = 86400

	DefaultResumePollInterval = 5 * time.Second
	MinResumeJitterMs         = int64(15_000)
	MaxResumeJitterMs         = int64(30_000)

	MaxAutonomyIDBytes             = 128
	MaxAutonomyFieldBytes          = 16 * 1024
	MaxActiveQueuedResumeTasks     = 256
	MaxActiveTotalResumeTasks      = 512
	MaxRetainedTerminalResumeTasks = 512
	MaxSessionAutonomyPolicies     = 4096
	MaxCompletionChangedFiles      = 256
	MaxCompletionFilePathBytes     = 1024
	MaxAutonomyStateFileBytes      = 8 * 1024 * 1024
)

// Sentinel errors returned by ResumeScheduler operations.
var (
	ErrInvalidAutonomyInput  = errors.New("invalid autonomy input")
	ErrResumeTaskNotFound    = errors.New("resume task not found")
	ErrInvalidTaskTransition = errors.New("invalid resume task state transition")
	ErrQueueFull             = errors.New("resume task queue capacity reached")
	ErrSchedulerClosed       = errors.New("resume scheduler closed")
)

// ApprovalMode governs auto-approval strictness globally and per session.
// Locked default is ApprovalModeBalanced (Tier B requires human approval).
type ApprovalMode string

const (
	ApprovalModeBalanced   ApprovalMode = "balanced"
	ApprovalModeAutonomous ApprovalMode = "autonomous"
	ApprovalModeStrict     ApprovalMode = "strict"
)

// Valid reports whether m is one of the canonical approval modes.
func (m ApprovalMode) Valid() bool {
	switch m {
	case ApprovalModeBalanced, ApprovalModeAutonomous, ApprovalModeStrict:
		return true
	default:
		return false
	}
}

// QuotaStrategy governs behavior when an agent session hits a quota/rate limit.
// Locked default is QuotaStrategySameEngineResume (auto-resume on reset).
type QuotaStrategy string

const (
	QuotaStrategySameEngineResume QuotaStrategy = "same_engine_resume"
	QuotaStrategyFailoverChain    QuotaStrategy = "failover_chain"
	QuotaStrategyManual           QuotaStrategy = "manual"
)

// Valid reports whether s is one of the canonical quota strategies.
func (s QuotaStrategy) Valid() bool {
	switch s {
	case QuotaStrategySameEngineResume, QuotaStrategyFailoverChain, QuotaStrategyManual:
		return true
	default:
		return false
	}
}

// QuotaExhaustedReason classifies why a session hit a quota/rate boundary.
type QuotaExhaustedReason string

const (
	QuotaReasonFiveHourLimit QuotaExhaustedReason = "five_hour_limit"
	QuotaReasonWeeklyLimit   QuotaExhaustedReason = "weekly_limit"
	QuotaReasonRateLimit     QuotaExhaustedReason = "rate_limit"
)

// Valid reports whether r is a recognized quota-exhaustion reason.
func (r QuotaExhaustedReason) Valid() bool {
	switch r {
	case QuotaReasonFiveHourLimit, QuotaReasonWeeklyLimit, QuotaReasonRateLimit:
		return true
	default:
		return false
	}
}

// ResumeTaskStatus tracks the lifecycle of a ScheduledResumeTask.
type ResumeTaskStatus string

const (
	ResumeStatusQueued       ResumeTaskStatus = "queued"
	ResumeStatusPausedManual ResumeTaskStatus = "paused_manual"
	ResumeStatusDispatched   ResumeTaskStatus = "dispatched"
	ResumeStatusCompleted    ResumeTaskStatus = "completed"
	ResumeStatusCancelled    ResumeTaskStatus = "cancelled"
	ResumeStatusFailed       ResumeTaskStatus = "failed"
)

// Valid reports whether st is a recognized ResumeTaskStatus.
func (st ResumeTaskStatus) Valid() bool {
	switch st {
	case ResumeStatusQueued,
		ResumeStatusPausedManual,
		ResumeStatusDispatched,
		ResumeStatusCompleted,
		ResumeStatusCancelled,
		ResumeStatusFailed:
		return true
	default:
		return false
	}
}

// IsTerminal reports whether the task has finished permanently.
func (st ResumeTaskStatus) IsTerminal() bool {
	switch st {
	case ResumeStatusCompleted, ResumeStatusCancelled, ResumeStatusFailed:
		return true
	default:
		return false
	}
}

// IsPending reports whether the task is awaiting resume or manual action.
func (st ResumeTaskStatus) IsPending() bool {
	return st == ResumeStatusQueued || st == ResumeStatusPausedManual
}

// Supported engine identifiers for default/fallback ordering and failover.
const (
	EngineAuto     = "auto"
	EngineClaude   = "claude"
	EngineCodex    = "codex"
	EngineGemini   = "gemini"
	EngineAgy      = "agy"
	EngineOpenCode = "opencode"
)

func isConcreteEngine(raw string) bool {
	switch raw {
	case EngineClaude, EngineCodex, EngineGemini, EngineAgy, EngineOpenCode:
		return true
	default:
		return false
	}
}

func normalizeConcreteEngine(raw, field string) (string, error) {
	if err := validateSingleLineText(raw, field, MaxAutonomyIDBytes, true); err != nil {
		return "", err
	}
	low := strings.ToLower(strings.TrimSpace(raw))
	if !isConcreteEngine(low) {
		return "", fmt.Errorf("%w: unsupported %s %q (allowed: claude, codex, gemini, agy, opencode)", ErrInvalidAutonomyInput, field, raw)
	}
	return low, nil
}

func normalizeSelectableEngine(raw, field string) (string, error) {
	if err := validateSingleLineText(raw, field, MaxAutonomyIDBytes, true); err != nil {
		return "", err
	}
	low := strings.ToLower(strings.TrimSpace(raw))
	if low != EngineAuto && !isConcreteEngine(low) {
		return "", fmt.Errorf("%w: unsupported %s %q (allowed: auto, claude, codex, gemini, agy, opencode)", ErrInvalidAutonomyInput, field, raw)
	}
	return low, nil
}

// GlobalAutonomyDefaults stores user-level autonomy and auto-resume defaults.
type GlobalAutonomyDefaults struct {
	ApprovalMode       ApprovalMode  `json:"approvalMode"`
	QuotaStrategy      QuotaStrategy `json:"quotaStrategy"`
	DefaultEngine      string        `json:"defaultEngine"`
	FallbackOrder      []string      `json:"fallbackOrder"`
	MaxAutoRetries     int           `json:"maxAutoRetries"`
	FallbackBackoffSec int           `json:"fallbackBackoffSec"`
}

// GlobalAutonomyDefaultsInput accepts optional JSON fields so HTTP PUT can
// distinguish omitted numeric fields (defaulted) from explicit zero (clamped).
type GlobalAutonomyDefaultsInput struct {
	ApprovalMode       *ApprovalMode  `json:"approvalMode,omitempty"`
	QuotaStrategy      *QuotaStrategy `json:"quotaStrategy,omitempty"`
	DefaultEngine      *string        `json:"defaultEngine,omitempty"`
	FallbackOrder      *[]string      `json:"fallbackOrder,omitempty"`
	MaxAutoRetries     *int           `json:"maxAutoRetries,omitempty"`
	FallbackBackoffSec *int           `json:"fallbackBackoffSec,omitempty"`
}

// DefaultGlobalAutonomyDefaults returns the locked user default policy:
// approvalMode="balanced", quotaStrategy="same_engine_resume", defaultEngine="auto",
// fallbackOrder=["claude","codex","gemini","agy","opencode"], maxAutoRetries=5, fallbackBackoffSec=900.
func DefaultGlobalAutonomyDefaults() GlobalAutonomyDefaults {
	return GlobalAutonomyDefaults{
		ApprovalMode:       ApprovalModeBalanced,
		QuotaStrategy:      QuotaStrategySameEngineResume,
		DefaultEngine:      EngineAuto,
		FallbackOrder:      []string{EngineClaude, EngineCodex, EngineGemini, EngineAgy, EngineOpenCode},
		MaxAutoRetries:     DefaultMaxAutoRetries,
		FallbackBackoffSec: DefaultFallbackBackoffSec,
	}
}

// Clone returns a deep copy of d.
func (d GlobalAutonomyDefaults) Clone() GlobalAutonomyDefaults {
	cp := d
	cp.FallbackOrder = append([]string(nil), d.FallbackOrder...)
	return cp
}

// NormalizeAndValidate validates enum/engine values and clamps numeric bounds.
// Zero values for ApprovalMode, QuotaStrategy, DefaultEngine, FallbackOrder,
// MaxAutoRetries, and FallbackBackoffSec inherit locked defaults; negative or
// out-of-range numeric values are clamped to [1..20] and [30..86400].
func (d GlobalAutonomyDefaults) NormalizeAndValidate() (GlobalAutonomyDefaults, error) {
	out := DefaultGlobalAutonomyDefaults()

	if strings.TrimSpace(string(d.ApprovalMode)) != "" {
		mode := ApprovalMode(strings.ToLower(strings.TrimSpace(string(d.ApprovalMode))))
		if !mode.Valid() {
			return GlobalAutonomyDefaults{}, fmt.Errorf("%w: invalid approvalMode %q", ErrInvalidAutonomyInput, d.ApprovalMode)
		}
		out.ApprovalMode = mode
	}
	if strings.TrimSpace(string(d.QuotaStrategy)) != "" {
		strat := QuotaStrategy(strings.ToLower(strings.TrimSpace(string(d.QuotaStrategy))))
		if !strat.Valid() {
			return GlobalAutonomyDefaults{}, fmt.Errorf("%w: invalid quotaStrategy %q", ErrInvalidAutonomyInput, d.QuotaStrategy)
		}
		out.QuotaStrategy = strat
	}
	if strings.TrimSpace(d.DefaultEngine) != "" {
		eng, err := normalizeSelectableEngine(d.DefaultEngine, "defaultEngine")
		if err != nil {
			return GlobalAutonomyDefaults{}, err
		}
		out.DefaultEngine = eng
	}
	if len(d.FallbackOrder) > 0 {
		if len(d.FallbackOrder) > 16 {
			return GlobalAutonomyDefaults{}, fmt.Errorf("%w: fallbackOrder has too many entries", ErrInvalidAutonomyInput)
		}
		seen := make(map[string]bool, len(d.FallbackOrder))
		order := make([]string, 0, len(d.FallbackOrder))
		for _, raw := range d.FallbackOrder {
			eng, err := normalizeConcreteEngine(raw, "fallbackOrder entry")
			if err != nil {
				return GlobalAutonomyDefaults{}, err
			}
			if !seen[eng] {
				seen[eng] = true
				order = append(order, eng)
			}
		}
		out.FallbackOrder = order
	}
	if d.MaxAutoRetries != 0 {
		out.MaxAutoRetries = clampIntRange(d.MaxAutoRetries, MinMaxAutoRetries, MaxMaxAutoRetries)
	}
	if d.FallbackBackoffSec != 0 {
		out.FallbackBackoffSec = clampIntRange(d.FallbackBackoffSec, MinFallbackBackoffSec, MaxFallbackBackoffSec)
	}
	return out, nil
}

// Resolve converts an optional-field HTTP PUT payload into a validated GlobalAutonomyDefaults,
// clamping explicit zero values (e.g. maxAutoRetries: 0 -> 1) while defaulting omitted fields.
func (in GlobalAutonomyDefaultsInput) Resolve() (GlobalAutonomyDefaults, error) {
	cand := DefaultGlobalAutonomyDefaults()
	if in.ApprovalMode != nil {
		cand.ApprovalMode = *in.ApprovalMode
	}
	if in.QuotaStrategy != nil {
		cand.QuotaStrategy = *in.QuotaStrategy
	}
	if in.DefaultEngine != nil {
		cand.DefaultEngine = *in.DefaultEngine
	}
	if in.FallbackOrder != nil {
		cand.FallbackOrder = *in.FallbackOrder
	}
	out, err := cand.NormalizeAndValidate()
	if err != nil {
		return GlobalAutonomyDefaults{}, err
	}
	if in.MaxAutoRetries != nil {
		out.MaxAutoRetries = clampIntRange(*in.MaxAutoRetries, MinMaxAutoRetries, MaxMaxAutoRetries)
	}
	if in.FallbackBackoffSec != nil {
		out.FallbackBackoffSec = clampIntRange(*in.FallbackBackoffSec, MinFallbackBackoffSec, MaxFallbackBackoffSec)
	}
	return out, nil
}

// SessionAutonomyPolicy represents optional per-session overrides layered over GlobalAutonomyDefaults.
type SessionAutonomyPolicy struct {
	SessionID            string         `json:"sessionId"`
	ApprovalMode         *ApprovalMode  `json:"approvalMode,omitempty"`
	QuotaStrategy        *QuotaStrategy `json:"quotaStrategy,omitempty"`
	PreferredEngine      *string        `json:"preferredEngine,omitempty"`
	TargetFailoverEngine *string        `json:"targetFailoverEngine,omitempty"`
	UpdatedAtUnixMs      int64          `json:"updatedAtUnixMs"`
}

// Clone returns a deep copy of p (or nil when p == nil).
func (p *SessionAutonomyPolicy) Clone() *SessionAutonomyPolicy {
	if p == nil {
		return nil
	}
	cp := &SessionAutonomyPolicy{
		SessionID:       p.SessionID,
		UpdatedAtUnixMs: p.UpdatedAtUnixMs,
	}
	if p.ApprovalMode != nil {
		v := *p.ApprovalMode
		cp.ApprovalMode = &v
	}
	if p.QuotaStrategy != nil {
		v := *p.QuotaStrategy
		cp.QuotaStrategy = &v
	}
	if p.PreferredEngine != nil {
		v := *p.PreferredEngine
		cp.PreferredEngine = &v
	}
	if p.TargetFailoverEngine != nil {
		v := *p.TargetFailoverEngine
		cp.TargetFailoverEngine = &v
	}
	return cp
}

// EffectiveSessionPolicy is the resolved non-optional view for a session.
type EffectiveSessionPolicy struct {
	SessionID               string        `json:"sessionId"`
	ApprovalMode            ApprovalMode  `json:"approvalMode"`
	QuotaStrategy           QuotaStrategy `json:"quotaStrategy"`
	PreferredEngine         string        `json:"preferredEngine"`
	TargetFailoverEngine    string        `json:"targetFailoverEngine,omitempty"`
	FallbackOrder           []string      `json:"fallbackOrder"`
	MaxAutoRetries          int           `json:"maxAutoRetries"`
	FallbackBackoffSec      int           `json:"fallbackBackoffSec"`
	InheritsApproval        bool          `json:"inheritsApproval"`
	InheritsQuotaStrategy   bool          `json:"inheritsQuotaStrategy"`
	InheritsPreferredEngine bool          `json:"inheritsPreferredEngine"`
	HasSessionOverride      bool          `json:"hasSessionOverride"`
}

// ResolveEffectivePolicy merges an optional SessionAutonomyPolicy over GlobalAutonomyDefaults.
func ResolveEffectivePolicy(sessionID string, defaults GlobalAutonomyDefaults, override *SessionAutonomyPolicy) EffectiveSessionPolicy {
	norm, err := defaults.NormalizeAndValidate()
	if err != nil {
		norm = DefaultGlobalAutonomyDefaults()
	}
	eff := EffectiveSessionPolicy{
		SessionID:               strings.TrimSpace(sessionID),
		ApprovalMode:            norm.ApprovalMode,
		QuotaStrategy:           norm.QuotaStrategy,
		PreferredEngine:         norm.DefaultEngine,
		FallbackOrder:           append([]string(nil), norm.FallbackOrder...),
		MaxAutoRetries:          norm.MaxAutoRetries,
		FallbackBackoffSec:      norm.FallbackBackoffSec,
		InheritsApproval:        true,
		InheritsQuotaStrategy:   true,
		InheritsPreferredEngine: true,
	}
	if override == nil {
		return eff
	}
	if override.ApprovalMode != nil && override.ApprovalMode.Valid() {
		eff.ApprovalMode = *override.ApprovalMode
		eff.InheritsApproval = false
		eff.HasSessionOverride = true
	}
	if override.QuotaStrategy != nil && override.QuotaStrategy.Valid() {
		eff.QuotaStrategy = *override.QuotaStrategy
		eff.InheritsQuotaStrategy = false
		eff.HasSessionOverride = true
	}
	if override.PreferredEngine != nil {
		eng := strings.ToLower(strings.TrimSpace(*override.PreferredEngine))
		if eng == EngineAuto || isConcreteEngine(eng) {
			eff.PreferredEngine = eng
			eff.InheritsPreferredEngine = false
			eff.HasSessionOverride = true
		}
	}
	if override.TargetFailoverEngine != nil {
		eng := strings.ToLower(strings.TrimSpace(*override.TargetFailoverEngine))
		if isConcreteEngine(eng) {
			eff.TargetFailoverEngine = eng
			eff.HasSessionOverride = true
		}
	}
	return eff
}

// TaskCompletionSummary records the structured outcome attached on CompleteTask.
type TaskCompletionSummary struct {
	ChangedFiles      []string `json:"changedFiles,omitempty"`
	TestsPassed       bool     `json:"testsPassed"`
	Summary           string   `json:"summary"`
	CompletedAtUnixMs int64    `json:"completedAtUnixMs"`
}

func (c *TaskCompletionSummary) clone() *TaskCompletionSummary {
	if c == nil {
		return nil
	}
	cp := *c
	if c.ChangedFiles != nil {
		cp.ChangedFiles = append([]string(nil), c.ChangedFiles...)
	}
	return &cp
}

// ScheduledResumeTask represents a persisted auto-resume or engine-failover task.
type ScheduledResumeTask struct {
	ID                 string                 `json:"id"`
	SessionID          string                 `json:"sessionId"`
	NodeID             string                 `json:"nodeId,omitempty"`
	Engine             string                 `json:"engine"`
	TaskGoal           string                 `json:"taskGoal"`
	CurrentStep        string                 `json:"currentStep,omitempty"`
	ResumePrompt       string                 `json:"resumePrompt,omitempty"`
	ResumeCommand      string                 `json:"resumeCommand,omitempty"`
	WorkspaceDir       string                 `json:"workspaceDir,omitempty"`
	Reason             QuotaExhaustedReason   `json:"reason"`
	Status             ResumeTaskStatus       `json:"status"`
	ResumeAtUnixMs     int64                  `json:"resumeAtUnixMs"`
	CreatedAtUnixMs    int64                  `json:"createdAtUnixMs"`
	UpdatedAtUnixMs    int64                  `json:"updatedAtUnixMs"`
	AttemptCount       int                    `json:"attemptCount"`
	MaxAttempts        int                    `json:"maxAttempts"`
	FailoverFromEngine string                 `json:"failoverFromEngine,omitempty"`
	LastError          string                 `json:"lastError,omitempty"`
	CompletionSummary  *TaskCompletionSummary `json:"completionSummary,omitempty"`
}

func (t ScheduledResumeTask) clone() ScheduledResumeTask {
	cp := t
	cp.CompletionSummary = t.CompletionSummary.clone()
	return cp
}

// ResumeDispatchEvent is emitted when a task fires for auto-resume, immediate
// engine failover, or manual operator trigger/switch.
type ResumeDispatchEvent struct {
	Task               ScheduledResumeTask `json:"task"`
	Trigger            string              `json:"trigger"` // auto_reset | auto_failover | manual_trigger | manual_switch
	HandoffPrompt      string              `json:"handoffPrompt"`
	DispatchedAtUnixMs int64               `json:"dispatchedAtUnixMs"`
}

// QuotaExhaustedRequest reports that a session reached a quota or rate limit.
type QuotaExhaustedRequest struct {
	SessionID             string               `json:"sessionId"`
	NodeID                string               `json:"nodeId,omitempty"`
	Engine                string               `json:"engine"`
	TaskGoal              string               `json:"taskGoal"`
	CurrentStep           string               `json:"currentStep,omitempty"`
	ResumePrompt          string               `json:"resumePrompt,omitempty"`
	ResumeCommand         string               `json:"resumeCommand,omitempty"`
	WorkspaceDir          string               `json:"workspaceDir,omitempty"`
	Reason                QuotaExhaustedReason `json:"reason,omitempty"`
	ResetAtUnixMs         int64                `json:"resetAtUnixMs,omitempty"`
	EarliestResetAtUnixMs int64                `json:"earliestResetAtUnixMs,omitempty"`
	HealthyEngines        []string             `json:"healthyEngines,omitempty"`
}

// ResumeTaskFilter filters results from ListTasks.
type ResumeTaskFilter struct {
	SessionID  string
	Status     ResumeTaskStatus
	ActiveOnly bool
}

// ResumeSchedulerConfig configures a persistent ResumeScheduler.
type ResumeSchedulerConfig struct {
	StatePath     string
	PollInterval  time.Duration
	DisableTicker bool
	NowFunc       func() time.Time
	JitterFunc    func(key string) int64
	OnDispatch    func(ResumeDispatchEvent)
	OnComplete    func(ScheduledResumeTask)
	OnFail        func(ScheduledResumeTask)
}

type persistedAutonomyState struct {
	Version         int                               `json:"version"`
	Defaults        GlobalAutonomyDefaults            `json:"defaults"`
	SessionPolicies map[string]*SessionAutonomyPolicy `json:"sessionPolicies,omitempty"`
	Tasks           []ScheduledResumeTask             `json:"tasks,omitempty"`
}

// ResumeScheduler manages global and per-session autonomy policies plus a
// persistent, sleep/wake-safe quota-exhausted auto-resume and engine-failover queue.
type ResumeScheduler struct {
	statePath    string
	pollInterval time.Duration
	nowFunc      func() time.Time
	jitterFunc   func(key string) int64
	onDispatch   func(ResumeDispatchEvent)
	onComplete   func(ScheduledResumeTask)
	onFail       func(ScheduledResumeTask)

	mu       sync.RWMutex
	closed   bool
	defaults GlobalAutonomyDefaults
	policies map[string]*SessionAutonomyPolicy
	tasks    map[string]ScheduledResumeTask
	nextSeq  uint64

	stopCh    chan struct{}
	wg        sync.WaitGroup
	closeOnce sync.Once
}

// NewResumeScheduler loads persisted state (if StatePath exists) and starts
// the wall-clock sleep/wake compensation ticker unless DisableTicker is true.
func NewResumeScheduler(cfg ResumeSchedulerConfig) (*ResumeScheduler, error) {
	poll := cfg.PollInterval
	if poll <= 0 {
		poll = DefaultResumePollInterval
	}
	nowFn := cfg.NowFunc
	if nowFn == nil {
		nowFn = time.Now
	}
	jitterFn := cfg.JitterFunc
	if jitterFn == nil {
		jitterFn = deterministicResumeJitterMs
	}
	s := &ResumeScheduler{
		statePath:    strings.TrimSpace(cfg.StatePath),
		pollInterval: poll,
		nowFunc:      nowFn,
		jitterFunc:   jitterFn,
		onDispatch:   cfg.OnDispatch,
		onComplete:   cfg.OnComplete,
		onFail:       cfg.OnFail,
		defaults:     DefaultGlobalAutonomyDefaults(),
		policies:     make(map[string]*SessionAutonomyPolicy),
		tasks:        make(map[string]ScheduledResumeTask),
		stopCh:       make(chan struct{}),
	}
	if s.statePath != "" {
		if err := s.loadState(); err != nil {
			return nil, err
		}
	}
	if !cfg.DisableTicker {
		s.wg.Add(1)
		go s.runTickerLoop()
	}
	return s, nil
}

// Close stops the background poll goroutine and waits for clean exit.
func (s *ResumeScheduler) Close() error {
	if s == nil {
		return nil
	}
	s.closeOnce.Do(func() {
		s.mu.Lock()
		s.closed = true
		s.mu.Unlock()
		close(s.stopCh)
		s.wg.Wait()
	})
	return nil
}

func (s *ResumeScheduler) runTickerLoop() {
	defer s.wg.Done()
	ticker := time.NewTicker(s.pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			s.SweepDue()
		case <-s.stopCh:
			return
		}
	}
}

// SweepDue checks wall-clock time (Unix milliseconds) against every queued task's
// ResumeAtUnixMs so tasks whose deadline elapsed during macOS sleep dispatch immediately.
func (s *ResumeScheduler) SweepDue() []ResumeDispatchEvent {
	nowMs := s.nowFunc().UnixMilli()
	var events []ResumeDispatchEvent
	var failedTasks []ScheduledResumeTask

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	dueIDs := make([]string, 0)
	for id, task := range s.tasks {
		if task.Status == ResumeStatusQueued && task.ResumeAtUnixMs > 0 && nowMs >= task.ResumeAtUnixMs {
			dueIDs = append(dueIDs, id)
		}
	}
	if len(dueIDs) == 0 {
		s.mu.Unlock()
		return nil
	}
	sort.Slice(dueIDs, func(i, j int) bool {
		a, b := s.tasks[dueIDs[i]], s.tasks[dueIDs[j]]
		if a.ResumeAtUnixMs != b.ResumeAtUnixMs {
			return a.ResumeAtUnixMs < b.ResumeAtUnixMs
		}
		if a.CreatedAtUnixMs != b.CreatedAtUnixMs {
			return a.CreatedAtUnixMs < b.CreatedAtUnixMs
		}
		return a.ID < b.ID
	})

	prevTasks := make(map[string]ScheduledResumeTask, len(dueIDs))
	for _, id := range dueIDs {
		task := s.tasks[id]
		prevTasks[id] = task.clone()
		maxAtt := task.MaxAttempts
		if maxAtt <= 0 {
			maxAtt = s.defaults.MaxAutoRetries
		}
		if task.AttemptCount >= maxAtt {
			task.Status = ResumeStatusFailed
			task.LastError = "max auto-resume attempts reached"
			task.UpdatedAtUnixMs = nowMs
			s.tasks[id] = task
			failedTasks = append(failedTasks, task.clone())
			continue
		}
		task.AttemptCount++
		task.Status = ResumeStatusDispatched
		task.UpdatedAtUnixMs = nowMs
		s.tasks[id] = task
		taskCopy := task.clone()
		events = append(events, ResumeDispatchEvent{
			Task:               taskCopy,
			Trigger:            "auto_reset",
			HandoffPrompt:      BuildHandoffPrompt(taskCopy),
			DispatchedAtUnixMs: nowMs,
		})
	}
	s.pruneTerminalTasksLocked()
	if err := s.persistLocked(); err != nil {
		for id, orig := range prevTasks {
			s.tasks[id] = orig
		}
		s.mu.Unlock()
		return nil
	}
	onDispatch := s.onDispatch
	onFail := s.onFail
	s.mu.Unlock()

	if onDispatch != nil {
		for _, ev := range events {
			onDispatch(ev)
		}
	}
	if onFail != nil {
		for _, ft := range failedTasks {
			onFail(ft)
		}
	}
	return events
}

// GlobalDefaults returns a deep copy of the current global defaults.
func (s *ResumeScheduler) GlobalDefaults() GlobalAutonomyDefaults {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.defaults.Clone()
}

// SetGlobalDefaults validates, normalizes, and atomically persists global defaults.
func (s *ResumeScheduler) SetGlobalDefaults(in GlobalAutonomyDefaults) (GlobalAutonomyDefaults, error) {
	norm, err := in.NormalizeAndValidate()
	if err != nil {
		return GlobalAutonomyDefaults{}, err
	}
	return s.applyNormalizedDefaults(norm)
}

// SetGlobalDefaultsInput validates an optional-field input payload and persists global defaults.
func (s *ResumeScheduler) SetGlobalDefaultsInput(in GlobalAutonomyDefaultsInput) (GlobalAutonomyDefaults, error) {
	norm, err := in.Resolve()
	if err != nil {
		return GlobalAutonomyDefaults{}, err
	}
	return s.applyNormalizedDefaults(norm)
}

func (s *ResumeScheduler) applyNormalizedDefaults(norm GlobalAutonomyDefaults) (GlobalAutonomyDefaults, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return GlobalAutonomyDefaults{}, ErrSchedulerClosed
	}
	prev := s.defaults.Clone()
	s.defaults = norm
	if err := s.persistLocked(); err != nil {
		s.defaults = prev
		return GlobalAutonomyDefaults{}, err
	}
	return s.defaults.Clone(), nil
}

// SessionPolicy returns the optional per-session override (nil if inheriting all)
// alongside the resolved EffectiveSessionPolicy.
func (s *ResumeScheduler) SessionPolicy(sessionID string) (*SessionAutonomyPolicy, EffectiveSessionPolicy, error) {
	sid, err := validateSessionID(sessionID)
	if err != nil {
		return nil, EffectiveSessionPolicy{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	override := s.policies[sid].Clone()
	eff := ResolveEffectivePolicy(sid, s.defaults, override)
	return override, eff, nil
}

// EffectiveSessionPolicy returns only the resolved policy for sessionID.
func (s *ResumeScheduler) EffectiveSessionPolicy(sessionID string) (EffectiveSessionPolicy, error) {
	_, eff, err := s.SessionPolicy(sessionID)
	return eff, err
}

// SetSessionPolicy validates and atomically persists a per-session override.
func (s *ResumeScheduler) SetSessionPolicy(in SessionAutonomyPolicy) (SessionAutonomyPolicy, EffectiveSessionPolicy, error) {
	norm, err := normalizeSessionPolicy(in, s.nowFunc().UnixMilli())
	if err != nil {
		return SessionAutonomyPolicy{}, EffectiveSessionPolicy{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return SessionAutonomyPolicy{}, EffectiveSessionPolicy{}, ErrSchedulerClosed
	}
	prev, existed := s.policies[norm.SessionID]
	if !existed && len(s.policies) >= MaxSessionAutonomyPolicies {
		return SessionAutonomyPolicy{}, EffectiveSessionPolicy{}, fmt.Errorf("%w: max session policies (%d) exceeded", ErrQueueFull, MaxSessionAutonomyPolicies)
	}
	s.policies[norm.SessionID] = norm.Clone()
	if err := s.persistLocked(); err != nil {
		if existed {
			s.policies[norm.SessionID] = prev
		} else {
			delete(s.policies, norm.SessionID)
		}
		return SessionAutonomyPolicy{}, EffectiveSessionPolicy{}, err
	}
	saved := *s.policies[norm.SessionID].Clone()
	eff := ResolveEffectivePolicy(norm.SessionID, s.defaults, &saved)
	return saved, eff, nil
}

// DeleteSessionPolicy removes a per-session override so it inherits global defaults.
func (s *ResumeScheduler) DeleteSessionPolicy(sessionID string) (bool, EffectiveSessionPolicy, error) {
	sid, err := validateSessionID(sessionID)
	if err != nil {
		return false, EffectiveSessionPolicy{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return false, EffectiveSessionPolicy{}, ErrSchedulerClosed
	}
	prev, existed := s.policies[sid]
	if existed {
		delete(s.policies, sid)
		if err := s.persistLocked(); err != nil {
			s.policies[sid] = prev
			return false, EffectiveSessionPolicy{}, err
		}
	}
	eff := ResolveEffectivePolicy(sid, s.defaults, nil)
	return existed, eff, nil
}

// RecordQuotaExhausted resolves the session's effective policy and either:
//   - records a paused_manual task when strategy is "manual",
//   - immediately dispatches to an alternate healthy engine when strategy is
//     "failover_chain" (or explicit targetFailoverEngine is set) and a healthy
//     alternate exists (falling back to queued at earliest reset if all exhausted), or
//   - persists a queued same-engine task scheduled for resetAtUnixMs + jitter
//     (or now + fallbackBackoffSec * 1000 when resetAtUnixMs <= now).
//
// Duplicate quota-exhaustion reports for a session with an existing pending
// (queued / paused_manual) task update that task in place rather than duplicating.
func (s *ResumeScheduler) RecordQuotaExhausted(req QuotaExhaustedRequest, healthyEngines []string) (ScheduledResumeTask, *ResumeDispatchEvent, error) {
	sid, err := validateSessionID(req.SessionID)
	if err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateSingleLineText(req.NodeID, "nodeId", MaxAutonomyIDBytes, false); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	engine, err := normalizeConcreteEngine(req.Engine, "engine")
	if err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateSingleLineText(req.TaskGoal, "taskGoal", MaxAutonomyFieldBytes, true); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateMultiLineText(req.CurrentStep, "currentStep", MaxAutonomyFieldBytes); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateMultiLineText(req.ResumePrompt, "resumePrompt", MaxAutonomyFieldBytes); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateSingleLineText(req.ResumeCommand, "resumeCommand", MaxAutonomyFieldBytes, false); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	if err := validateSingleLineText(req.WorkspaceDir, "workspaceDir", MaxAutonomyFieldBytes, false); err != nil {
		return ScheduledResumeTask{}, nil, err
	}
	reason := QuotaExhaustedReason(strings.ToLower(strings.TrimSpace(string(req.Reason))))
	if reason == "" {
		reason = QuotaReasonRateLimit
	}
	if !reason.Valid() {
		return ScheduledResumeTask{}, nil, fmt.Errorf("%w: invalid reason %q", ErrInvalidAutonomyInput, req.Reason)
	}
	if req.ResetAtUnixMs < 0 || req.EarliestResetAtUnixMs < 0 {
		return ScheduledResumeTask{}, nil, fmt.Errorf("%w: reset timestamps must be non-negative", ErrInvalidAutonomyInput)
	}

	healthyInput := healthyEngines
	if len(healthyInput) == 0 && len(req.HealthyEngines) > 0 {
		healthyInput = req.HealthyEngines
	}
	normHealthy := make([]string, 0, len(healthyInput))
	healthySeen := make(map[string]bool, len(healthyInput))
	for _, raw := range healthyInput {
		if strings.TrimSpace(raw) == "" {
			continue
		}
		h, herr := normalizeConcreteEngine(raw, "healthyEngines entry")
		if herr != nil {
			return ScheduledResumeTask{}, nil, herr
		}
		if !healthySeen[h] {
			healthySeen[h] = true
			normHealthy = append(normHealthy, h)
		}
	}

	nowMs := s.nowFunc().UnixMilli()
	var dispatchEv *ResumeDispatchEvent

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, nil, ErrSchedulerClosed
	}

	eff := ResolveEffectivePolicy(sid, s.defaults, s.policies[sid])

	var existingID string
	var prevTask ScheduledResumeTask
	var hadExisting bool
	for id, t := range s.tasks {
		if t.SessionID == sid && t.Status.IsPending() {
			if !hadExisting || t.CreatedAtUnixMs < prevTask.CreatedAtUnixMs || (t.CreatedAtUnixMs == prevTask.CreatedAtUnixMs && id < existingID) {
				existingID = id
				prevTask = t.clone()
				hadExisting = true
			}
		}
	}

	var task ScheduledResumeTask
	if hadExisting {
		task = prevTask.clone()
	} else {
		pendingCount, activeCount := s.countActiveLocked()
		if pendingCount >= MaxActiveQueuedResumeTasks || activeCount >= MaxActiveTotalResumeTasks {
			s.mu.Unlock()
			return ScheduledResumeTask{}, nil, fmt.Errorf("%w: active queued task limit (%d) reached", ErrQueueFull, MaxActiveQueuedResumeTasks)
		}
		s.nextSeq++
		task = ScheduledResumeTask{
			ID:              newResumeTaskID(nowMs, s.nextSeq),
			SessionID:       sid,
			CreatedAtUnixMs: nowMs,
			MaxAttempts:     eff.MaxAutoRetries,
		}
	}

	task.NodeID = strings.TrimSpace(req.NodeID)
	task.Engine = engine
	task.TaskGoal = strings.TrimSpace(req.TaskGoal)
	task.CurrentStep = strings.TrimSpace(req.CurrentStep)
	task.ResumePrompt = strings.TrimSpace(req.ResumePrompt)
	task.ResumeCommand = strings.TrimSpace(req.ResumeCommand)
	task.WorkspaceDir = strings.TrimSpace(req.WorkspaceDir)
	task.Reason = reason
	task.UpdatedAtUnixMs = nowMs
	task.FailoverFromEngine = ""
	if task.MaxAttempts <= 0 {
		task.MaxAttempts = eff.MaxAutoRetries
	}

	switch {
	case eff.QuotaStrategy == QuotaStrategyManual:
		task.Status = ResumeStatusPausedManual
		task.ResumeAtUnixMs = 0

	case eff.QuotaStrategy == QuotaStrategyFailoverChain || eff.TargetFailoverEngine != "":
		if nextEngine := selectFailoverEngine(engine, eff, normHealthy); nextEngine != "" {
			if task.AttemptCount >= task.MaxAttempts {
				task.Status = ResumeStatusFailed
				task.LastError = "max auto-resume attempts reached"
				task.ResumeAtUnixMs = 0
			} else {
				task.FailoverFromEngine = engine
				task.Engine = nextEngine
				task.Status = ResumeStatusDispatched
				task.ResumeAtUnixMs = nowMs
				task.AttemptCount++
				task.LastError = ""
				snap := task.clone()
				dispatchEv = &ResumeDispatchEvent{
					Task:               snap,
					Trigger:            "auto_failover",
					HandoffPrompt:      BuildHandoffPrompt(snap),
					DispatchedAtUnixMs: nowMs,
				}
			}
		} else {
			// All alternate engines exhausted: gracefully queue for earliest reset + jitter.
			baseReset := earliestFutureResetMs(nowMs, req.EarliestResetAtUnixMs, req.ResetAtUnixMs)
			task.Status = ResumeStatusQueued
			task.ResumeAtUnixMs = s.computeResumeAtMs(nowMs, baseReset, eff.FallbackBackoffSec, sid, engine)
		}

	default: // QuotaStrategySameEngineResume (locked default)
		task.Status = ResumeStatusQueued
		task.ResumeAtUnixMs = s.computeResumeAtMs(nowMs, req.ResetAtUnixMs, eff.FallbackBackoffSec, sid, engine)
	}

	s.tasks[task.ID] = task
	s.pruneTerminalTasksLocked()
	if err := s.persistLocked(); err != nil {
		if hadExisting {
			s.tasks[existingID] = prevTask
		} else {
			delete(s.tasks, task.ID)
		}
		s.mu.Unlock()
		return ScheduledResumeTask{}, nil, err
	}
	result := task.clone()
	onDispatch := s.onDispatch
	onFail := s.onFail
	s.mu.Unlock()

	if dispatchEv != nil && onDispatch != nil {
		onDispatch(*dispatchEv)
	} else if result.Status == ResumeStatusFailed && onFail != nil {
		onFail(result)
	}
	return result, dispatchEv, nil
}

// TriggerNow immediately dispatches a queued, paused_manual, or failed task.
func (s *ResumeScheduler) TriggerNow(id string) (ScheduledResumeTask, ResumeDispatchEvent, error) {
	tid, err := validateTaskID(id)
	if err != nil {
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, err
	}
	nowMs := s.nowFunc().UnixMilli()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, ErrSchedulerClosed
	}
	task, ok := s.tasks[tid]
	if !ok {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, ErrResumeTaskNotFound
	}
	if task.Status != ResumeStatusQueued && task.Status != ResumeStatusPausedManual && task.Status != ResumeStatusFailed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, fmt.Errorf("%w: cannot trigger task in status %q", ErrInvalidTaskTransition, task.Status)
	}
	prev := task.clone()
	task.Status = ResumeStatusDispatched
	task.ResumeAtUnixMs = nowMs
	task.UpdatedAtUnixMs = nowMs
	task.AttemptCount++
	task.LastError = ""
	s.tasks[tid] = task
	if err := s.persistLocked(); err != nil {
		s.tasks[tid] = prev
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, err
	}
	snap := task.clone()
	ev := ResumeDispatchEvent{
		Task:               snap,
		Trigger:            "manual_trigger",
		HandoffPrompt:      BuildHandoffPrompt(snap),
		DispatchedAtUnixMs: nowMs,
	}
	onDispatch := s.onDispatch
	s.mu.Unlock()

	if onDispatch != nil {
		onDispatch(ev)
	}
	return snap, ev, nil
}

// SwitchEngineNow immediately switches a non-completed/non-cancelled task to targetEngine and dispatches it.
func (s *ResumeScheduler) SwitchEngineNow(id, targetEngine string) (ScheduledResumeTask, ResumeDispatchEvent, error) {
	tid, err := validateTaskID(id)
	if err != nil {
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, err
	}
	nextEngine, err := normalizeConcreteEngine(targetEngine, "targetEngine")
	if err != nil {
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, err
	}
	nowMs := s.nowFunc().UnixMilli()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, ErrSchedulerClosed
	}
	task, ok := s.tasks[tid]
	if !ok {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, ErrResumeTaskNotFound
	}
	if task.Status == ResumeStatusCompleted || task.Status == ResumeStatusCancelled {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, fmt.Errorf("%w: cannot switch engine for task in status %q", ErrInvalidTaskTransition, task.Status)
	}
	if nextEngine == task.Engine {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, fmt.Errorf("%w: targetEngine %q matches current engine", ErrInvalidAutonomyInput, nextEngine)
	}
	prev := task.clone()
	task.FailoverFromEngine = task.Engine
	task.Engine = nextEngine
	task.Status = ResumeStatusDispatched
	task.ResumeAtUnixMs = nowMs
	task.UpdatedAtUnixMs = nowMs
	task.AttemptCount++
	task.LastError = ""
	s.tasks[tid] = task
	if err := s.persistLocked(); err != nil {
		s.tasks[tid] = prev
		s.mu.Unlock()
		return ScheduledResumeTask{}, ResumeDispatchEvent{}, err
	}
	snap := task.clone()
	ev := ResumeDispatchEvent{
		Task:               snap,
		Trigger:            "manual_switch",
		HandoffPrompt:      BuildHandoffPrompt(snap),
		DispatchedAtUnixMs: nowMs,
	}
	onDispatch := s.onDispatch
	s.mu.Unlock()

	if onDispatch != nil {
		onDispatch(ev)
	}
	return snap, ev, nil
}

// CancelTask cancels an active (non-terminal) resume task.
func (s *ResumeScheduler) CancelTask(id string) (ScheduledResumeTask, error) {
	tid, err := validateTaskID(id)
	if err != nil {
		return ScheduledResumeTask{}, err
	}
	nowMs := s.nowFunc().UnixMilli()

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ScheduledResumeTask{}, ErrSchedulerClosed
	}
	task, ok := s.tasks[tid]
	if !ok {
		return ScheduledResumeTask{}, ErrResumeTaskNotFound
	}
	if task.Status.IsTerminal() {
		return ScheduledResumeTask{}, fmt.Errorf("%w: cannot cancel terminal task in status %q", ErrInvalidTaskTransition, task.Status)
	}
	prev := task.clone()
	task.Status = ResumeStatusCancelled
	task.UpdatedAtUnixMs = nowMs
	s.tasks[tid] = task
	s.pruneTerminalTasksLocked()
	if err := s.persistLocked(); err != nil {
		s.tasks[tid] = prev
		return ScheduledResumeTask{}, err
	}
	return task.clone(), nil
}

// CompleteTask marks a task completed with a sanitized completion summary.
func (s *ResumeScheduler) CompleteTask(id string, summary TaskCompletionSummary) (ScheduledResumeTask, error) {
	tid, err := validateTaskID(id)
	if err != nil {
		return ScheduledResumeTask{}, err
	}
	if err := validateMultiLineText(summary.Summary, "summary", MaxAutonomyFieldBytes); err != nil {
		return ScheduledResumeTask{}, err
	}
	if len(summary.ChangedFiles) > MaxCompletionChangedFiles {
		return ScheduledResumeTask{}, fmt.Errorf("%w: changedFiles exceeds limit (%d)", ErrInvalidAutonomyInput, MaxCompletionChangedFiles)
	}
	cleanFiles := make([]string, 0, len(summary.ChangedFiles))
	for _, f := range summary.ChangedFiles {
		if err := validateSingleLineText(f, "changedFiles entry", MaxCompletionFilePathBytes, true); err != nil {
			return ScheduledResumeTask{}, err
		}
		cleanFiles = append(cleanFiles, strings.TrimSpace(f))
	}
	nowMs := s.nowFunc().UnixMilli()
	completedAt := summary.CompletedAtUnixMs
	if completedAt <= 0 {
		completedAt = nowMs
	}
	cleanSummary := &TaskCompletionSummary{
		ChangedFiles:      cleanFiles,
		TestsPassed:       summary.TestsPassed,
		Summary:           strings.TrimSpace(summary.Summary),
		CompletedAtUnixMs: completedAt,
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ErrSchedulerClosed
	}
	task, ok := s.tasks[tid]
	if !ok {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ErrResumeTaskNotFound
	}
	if task.Status == ResumeStatusCompleted || task.Status == ResumeStatusCancelled {
		s.mu.Unlock()
		return ScheduledResumeTask{}, fmt.Errorf("%w: cannot complete task in status %q", ErrInvalidTaskTransition, task.Status)
	}
	prev := task.clone()
	task.Status = ResumeStatusCompleted
	task.CompletionSummary = cleanSummary
	task.LastError = ""
	task.UpdatedAtUnixMs = nowMs
	s.tasks[tid] = task
	s.pruneTerminalTasksLocked()
	if err := s.persistLocked(); err != nil {
		s.tasks[tid] = prev
		s.mu.Unlock()
		return ScheduledResumeTask{}, err
	}
	snap := task.clone()
	onComplete := s.onComplete
	s.mu.Unlock()

	if onComplete != nil {
		onComplete(snap)
	}
	return snap, nil
}

// FailTask marks a non-completed/non-cancelled task failed with an error summary.
func (s *ResumeScheduler) FailTask(id, errMsg string) (ScheduledResumeTask, error) {
	tid, err := validateTaskID(id)
	if err != nil {
		return ScheduledResumeTask{}, err
	}
	if err := validateMultiLineText(errMsg, "lastError", MaxAutonomyFieldBytes); err != nil {
		return ScheduledResumeTask{}, err
	}
	nowMs := s.nowFunc().UnixMilli()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ErrSchedulerClosed
	}
	task, ok := s.tasks[tid]
	if !ok {
		s.mu.Unlock()
		return ScheduledResumeTask{}, ErrResumeTaskNotFound
	}
	if task.Status == ResumeStatusCompleted || task.Status == ResumeStatusCancelled {
		s.mu.Unlock()
		return ScheduledResumeTask{}, fmt.Errorf("%w: cannot fail task in status %q", ErrInvalidTaskTransition, task.Status)
	}
	prev := task.clone()
	task.Status = ResumeStatusFailed
	task.LastError = strings.TrimSpace(errMsg)
	task.UpdatedAtUnixMs = nowMs
	s.tasks[tid] = task
	s.pruneTerminalTasksLocked()
	if err := s.persistLocked(); err != nil {
		s.tasks[tid] = prev
		s.mu.Unlock()
		return ScheduledResumeTask{}, err
	}
	snap := task.clone()
	onFail := s.onFail
	s.mu.Unlock()

	if onFail != nil {
		onFail(snap)
	}
	return snap, nil
}

// GetTask returns a copy of a task by ID.
func (s *ResumeScheduler) GetTask(id string) (ScheduledResumeTask, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	task, ok := s.tasks[strings.TrimSpace(id)]
	if !ok {
		return ScheduledResumeTask{}, false
	}
	return task.clone(), true
}

// ListTasks returns filtered tasks ordered active-first (soonest resumeAt first),
// followed by terminal history ordered newest-updated first.
func (s *ResumeScheduler) ListTasks(filter ResumeTaskFilter) []ScheduledResumeTask {
	sid := strings.TrimSpace(filter.SessionID)
	s.mu.RLock()
	out := make([]ScheduledResumeTask, 0, len(s.tasks))
	for _, t := range s.tasks {
		if sid != "" && t.SessionID != sid {
			continue
		}
		if filter.Status != "" && t.Status != filter.Status {
			continue
		}
		if filter.ActiveOnly && t.Status.IsTerminal() {
			continue
		}
		out = append(out, t.clone())
	}
	s.mu.RUnlock()

	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		aTerm, bTerm := a.Status.IsTerminal(), b.Status.IsTerminal()
		if aTerm != bTerm {
			return !aTerm
		}
		if !aTerm {
			if a.ResumeAtUnixMs != b.ResumeAtUnixMs {
				if a.ResumeAtUnixMs == 0 {
					return false
				}
				if b.ResumeAtUnixMs == 0 {
					return true
				}
				return a.ResumeAtUnixMs < b.ResumeAtUnixMs
			}
		}
		if a.UpdatedAtUnixMs != b.UpdatedAtUnixMs {
			return a.UpdatedAtUnixMs > b.UpdatedAtUnixMs
		}
		return a.ID < b.ID
	})
	return out
}

// BuildHandoffPrompt renders a ready-to-run continuation prompt containing the
// original goal, current step, workspace directory, and explicit git-inspection
// instructions so the resumed or failover engine continues without redoing work.
func BuildHandoffPrompt(task ScheduledResumeTask) string {
	var b strings.Builder
	if task.FailoverFromEngine != "" {
		fmt.Fprintf(&b, "Continue this task after engine failover from %s to %s (reason: %s).\n",
			task.FailoverFromEngine, task.Engine, task.Reason)
	} else {
		fmt.Fprintf(&b, "Resume this task on %s after quota pause (reason: %s).\n",
			task.Engine, task.Reason)
	}
	fmt.Fprintf(&b, "originalGoal: %s\n", task.TaskGoal)
	if task.CurrentStep != "" {
		fmt.Fprintf(&b, "currentStep: %s\n", task.CurrentStep)
	}
	if task.WorkspaceDir != "" {
		fmt.Fprintf(&b, "workspaceDir: %s\n", task.WorkspaceDir)
	}
	if task.ResumePrompt != "" {
		fmt.Fprintf(&b, "additionalInstructions: %s\n", task.ResumePrompt)
	}
	b.WriteString("First inspect `git status` and `git diff` in the workspace to verify what is already finished, then continue from the current step without redoing completed work.")
	return b.String()
}

// --- Internal scheduling, validation, and atomic 0600 persistence helpers ---

func (s *ResumeScheduler) computeResumeAtMs(nowMs, resetAtMs int64, fallbackBackoffSec int, sessionID, engine string) int64 {
	if resetAtMs > nowMs {
		key := fmt.Sprintf("%s|%s|%d", sessionID, engine, resetAtMs)
		jitter := s.jitterFunc(key)
		if jitter < 0 {
			jitter = 0
		} else if jitter > MaxResumeJitterMs {
			jitter = MaxResumeJitterMs
		}
		return resetAtMs + jitter
	}
	return nowMs + int64(fallbackBackoffSec)*1000
}

func deterministicResumeJitterMs(key string) int64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(key))
	span := uint64(MaxResumeJitterMs - MinResumeJitterMs + 1)
	return MinResumeJitterMs + int64(h.Sum64()%span)
}

func earliestFutureResetMs(nowMs, earliestMs, resetMs int64) int64 {
	switch {
	case earliestMs > nowMs && resetMs > nowMs:
		if earliestMs < resetMs {
			return earliestMs
		}
		return resetMs
	case earliestMs > nowMs:
		return earliestMs
	case resetMs > nowMs:
		return resetMs
	default:
		return 0
	}
}

func selectFailoverEngine(current string, eff EffectiveSessionPolicy, healthy []string) string {
	if len(healthy) == 0 {
		return ""
	}
	healthySet := make(map[string]bool, len(healthy))
	for _, h := range healthy {
		if h != current && isConcreteEngine(h) {
			healthySet[h] = true
		}
	}
	if len(healthySet) == 0 {
		return ""
	}
	if eff.TargetFailoverEngine != "" && eff.TargetFailoverEngine != current && healthySet[eff.TargetFailoverEngine] {
		return eff.TargetFailoverEngine
	}
	if eff.QuotaStrategy == QuotaStrategyFailoverChain {
		for _, candidate := range eff.FallbackOrder {
			if candidate != current && healthySet[candidate] {
				return candidate
			}
		}
		for _, candidate := range healthy {
			if candidate != current && healthySet[candidate] {
				return candidate
			}
		}
	}
	return ""
}

func (s *ResumeScheduler) countActiveLocked() (pendingCount, activeCount int) {
	for _, t := range s.tasks {
		if t.Status.IsPending() {
			pendingCount++
			activeCount++
		} else if !t.Status.IsTerminal() {
			activeCount++
		}
	}
	return pendingCount, activeCount
}

func (s *ResumeScheduler) pruneTerminalTasksLocked() {
	var terminal []ScheduledResumeTask
	for _, t := range s.tasks {
		if t.Status.IsTerminal() {
			terminal = append(terminal, t)
		}
	}
	if len(terminal) <= MaxRetainedTerminalResumeTasks {
		return
	}
	sort.Slice(terminal, func(i, j int) bool {
		if terminal[i].UpdatedAtUnixMs != terminal[j].UpdatedAtUnixMs {
			return terminal[i].UpdatedAtUnixMs < terminal[j].UpdatedAtUnixMs
		}
		return terminal[i].ID < terminal[j].ID
	})
	excess := len(terminal) - MaxRetainedTerminalResumeTasks
	for i := 0; i < excess; i++ {
		delete(s.tasks, terminal[i].ID)
	}
}

func (s *ResumeScheduler) loadState() error {
	st, err := os.Lstat(s.statePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("stat autonomy state: %w", err)
	}
	if st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
		return fmt.Errorf("security error: autonomy state path %q must be a regular non-symlink file", s.statePath)
	}
	if st.Size() > MaxAutonomyStateFileBytes {
		return fmt.Errorf("autonomy state file exceeds max size (%d bytes)", MaxAutonomyStateFileBytes)
	}
	raw, err := os.ReadFile(s.statePath)
	if err != nil {
		return fmt.Errorf("read autonomy state: %w", err)
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	var doc persistedAutonomyState
	if err := json.Unmarshal(raw, &doc); err != nil {
		return fmt.Errorf("parse autonomy state: %w", err)
	}
	normDefaults, err := doc.Defaults.NormalizeAndValidate()
	if err != nil {
		return fmt.Errorf("invalid persisted defaults: %w", err)
	}
	s.defaults = normDefaults
	for sid, pol := range doc.SessionPolicies {
		if pol == nil {
			continue
		}
		if pol.SessionID == "" {
			pol.SessionID = sid
		}
		normPol, perr := normalizeSessionPolicy(*pol, pol.UpdatedAtUnixMs)
		if perr != nil {
			return fmt.Errorf("invalid persisted session policy %q: %w", sid, perr)
		}
		s.policies[normPol.SessionID] = normPol.Clone()
		if len(s.policies) >= MaxSessionAutonomyPolicies {
			break
		}
	}
	for _, t := range doc.Tasks {
		if _, err := validateTaskID(t.ID); err != nil {
			continue
		}
		if _, err := validateSessionID(t.SessionID); err != nil {
			continue
		}
		if !t.Status.Valid() || !isConcreteEngine(strings.ToLower(strings.TrimSpace(t.Engine))) {
			continue
		}
		t.Engine = strings.ToLower(strings.TrimSpace(t.Engine))
		if !t.Reason.Valid() {
			t.Reason = QuotaReasonRateLimit
		}
		s.tasks[t.ID] = t.clone()
	}
	s.pruneTerminalTasksLocked()
	return nil
}

func (s *ResumeScheduler) persistLocked() error {
	if s.statePath == "" {
		return nil
	}
	tasks := make([]ScheduledResumeTask, 0, len(s.tasks))
	for _, t := range s.tasks {
		tasks = append(tasks, t.clone())
	}
	sort.Slice(tasks, func(i, j int) bool {
		if tasks[i].CreatedAtUnixMs != tasks[j].CreatedAtUnixMs {
			return tasks[i].CreatedAtUnixMs < tasks[j].CreatedAtUnixMs
		}
		return tasks[i].ID < tasks[j].ID
	})
	doc := persistedAutonomyState{
		Version:         autonomyStateSchemaVersion,
		Defaults:        s.defaults.Clone(),
		SessionPolicies: s.policies,
		Tasks:           tasks,
	}
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal autonomy state: %w", err)
	}
	data = append(data, '\n')
	return writeFileAtomic0600(s.statePath, data)
}

func writeFileAtomic0600(targetPath string, data []byte) error {
	dir := filepath.Dir(targetPath)
	if st, err := os.Lstat(dir); err == nil {
		if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
			return fmt.Errorf("security error: state directory %q is a symlink or not a directory", dir)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("lstat state dir: %w", err)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("mkdir state dir: %w", err)
	}
	if st, err := os.Lstat(dir); err != nil {
		return fmt.Errorf("lstat state dir: %w", err)
	} else if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
		return fmt.Errorf("security error: state directory %q is not a real directory", dir)
	}
	if st, err := os.Lstat(targetPath); err == nil {
		if st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
			return fmt.Errorf("security error: state file %q is a symlink or not a regular file", targetPath)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("lstat state file: %w", err)
	}

	tmp, err := os.CreateTemp(dir, ".autonomy_state-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp state file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp state file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp state file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp state file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp state file: %w", err)
	}
	if err := os.Rename(tmpName, targetPath); err != nil {
		return fmt.Errorf("rename temp state file: %w", err)
	}
	cleanup = false
	return nil
}

func normalizeSessionPolicy(in SessionAutonomyPolicy, updatedAtMs int64) (SessionAutonomyPolicy, error) {
	sid, err := validateSessionID(in.SessionID)
	if err != nil {
		return SessionAutonomyPolicy{}, err
	}
	out := SessionAutonomyPolicy{
		SessionID:       sid,
		UpdatedAtUnixMs: updatedAtMs,
	}
	if in.ApprovalMode != nil {
		raw := strings.ToLower(strings.TrimSpace(string(*in.ApprovalMode)))
		if raw != "" {
			m := ApprovalMode(raw)
			if !m.Valid() {
				return SessionAutonomyPolicy{}, fmt.Errorf("%w: invalid approvalMode %q", ErrInvalidAutonomyInput, *in.ApprovalMode)
			}
			out.ApprovalMode = &m
		}
	}
	if in.QuotaStrategy != nil {
		raw := strings.ToLower(strings.TrimSpace(string(*in.QuotaStrategy)))
		if raw != "" {
			q := QuotaStrategy(raw)
			if !q.Valid() {
				return SessionAutonomyPolicy{}, fmt.Errorf("%w: invalid quotaStrategy %q", ErrInvalidAutonomyInput, *in.QuotaStrategy)
			}
			out.QuotaStrategy = &q
		}
	}
	if in.PreferredEngine != nil && strings.TrimSpace(*in.PreferredEngine) != "" {
		eng, err := normalizeSelectableEngine(*in.PreferredEngine, "preferredEngine")
		if err != nil {
			return SessionAutonomyPolicy{}, err
		}
		out.PreferredEngine = &eng
	}
	if in.TargetFailoverEngine != nil && strings.TrimSpace(*in.TargetFailoverEngine) != "" {
		eng, err := normalizeConcreteEngine(*in.TargetFailoverEngine, "targetFailoverEngine")
		if err != nil {
			return SessionAutonomyPolicy{}, err
		}
		out.TargetFailoverEngine = &eng
	}
	return out, nil
}

func validateSessionID(raw string) (string, error) {
	return validatePathSafeID(raw, "sessionId")
}

func validateTaskID(raw string) (string, error) {
	return validatePathSafeID(raw, "taskId")
}

func validatePathSafeID(raw, field string) (string, error) {
	if err := validateSingleLineText(raw, field, MaxAutonomyIDBytes, true); err != nil {
		return "", err
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "." || trimmed == ".." || strings.Contains(trimmed, "..") ||
		strings.ContainsAny(trimmed, "/\\") {
		return "", fmt.Errorf("%w: %s contains unsafe path characters", ErrInvalidAutonomyInput, field)
	}
	return trimmed, nil
}

func validateSingleLineText(raw, field string, maxBytes int, required bool) error {
	if !utf8.ValidString(raw) {
		return fmt.Errorf("%w: %s must be valid UTF-8", ErrInvalidAutonomyInput, field)
	}
	if len(raw) > maxBytes {
		return fmt.Errorf("%w: %s exceeds %d bytes", ErrInvalidAutonomyInput, field, maxBytes)
	}
	for _, r := range raw {
		if r < 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F) || r == 0x2028 || r == 0x2029 {
			return fmt.Errorf("%w: %s contains forbidden control character", ErrInvalidAutonomyInput, field)
		}
	}
	if required && strings.TrimSpace(raw) == "" {
		return fmt.Errorf("%w: %s is required", ErrInvalidAutonomyInput, field)
	}
	return nil
}

func validateMultiLineText(raw, field string, maxBytes int) error {
	if !utf8.ValidString(raw) {
		return fmt.Errorf("%w: %s must be valid UTF-8", ErrInvalidAutonomyInput, field)
	}
	if len(raw) > maxBytes {
		return fmt.Errorf("%w: %s exceeds %d bytes", ErrInvalidAutonomyInput, field, maxBytes)
	}
	for _, r := range raw {
		if r == '\n' || r == '\t' {
			continue
		}
		if r < 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F) || r == 0x2028 || r == 0x2029 {
			return fmt.Errorf("%w: %s contains forbidden control character", ErrInvalidAutonomyInput, field)
		}
	}
	return nil
}

func clampIntRange(v, minVal, maxVal int) int {
	if v < minVal {
		return minVal
	}
	if v > maxVal {
		return maxVal
	}
	return v
}

func newResumeTaskID(nowMs int64, seq uint64) string {
	var b [4]byte
	if _, err := rand.Read(b[:]); err == nil {
		return fmt.Sprintf("rsm-%d-%d-%s", nowMs, seq, hex.EncodeToString(b[:]))
	}
	return fmt.Sprintf("rsm-%d-%d", nowMs, seq)
}
