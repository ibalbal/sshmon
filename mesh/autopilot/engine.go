package autopilot

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	maxHandoffSummaryRunes = 400
	maxHandoffDiffRefRunes = 120
	maxHandoffFileRunes    = 200
	maxHandoffFiles        = 64
	maxHandoffTestRunes    = 280
	maxFailureDigestRunes  = 240
	maxFailureTailInput    = 2000
	maxFailureTailRunes    = 600
)

// RunStatus represents the overall lifecycle outcome of an Autopilot Lite run.
type RunStatus string

const (
	RunPending          RunStatus = "pending"
	RunAwaitingApproval RunStatus = "awaiting_approval"
	RunRunning          RunStatus = "running"
	RunSucceeded        RunStatus = "succeeded"
	RunNeedsAttention   RunStatus = "needs_attention"
	RunCanceled         RunStatus = "canceled"
	RunTimedOut         RunStatus = "timed_out"
)

// SubtaskStatus represents the execution state of an individual subtask.
type SubtaskStatus string

const (
	SubtaskPending        SubtaskStatus = "pending"
	SubtaskRunning        SubtaskStatus = "running"
	SubtaskRetrying       SubtaskStatus = "retrying"
	SubtaskPassed         SubtaskStatus = "passed"
	SubtaskNeedsAttention SubtaskStatus = "needs_attention"
	SubtaskSkipped        SubtaskStatus = "skipped"
	SubtaskCanceled       SubtaskStatus = "canceled"
)

// UpstreamHandoff is the redacted context bundle automatically extracted from a
// completed upstream subtask and injected into downstream workers' prompts.
type UpstreamHandoff struct {
	SubtaskID         string   `json:"subtaskId"`
	Title             string   `json:"title"`
	ConclusionSummary string   `json:"conclusionSummary"`
	DiffRef           string   `json:"diffRef,omitempty"`
	FilesChanged      []string `json:"filesChanged,omitempty"`
	TestSummary       string   `json:"testSummary,omitempty"`
}

// BuildUpstreamHandoff extracts and redacts all upstream handoff fields via proto.RedactPreview.
func BuildUpstreamHandoff(spec SubtaskSpec, out StepOutput) UpstreamHandoff {
	var files []string
	seen := make(map[string]struct{}, len(out.FilesChanged))
	for _, f := range out.FilesChanged {
		clean := proto.RedactPreview(f, maxHandoffFileRunes)
		if clean == "" {
			continue
		}
		if _, dup := seen[clean]; dup {
			continue
		}
		seen[clean] = struct{}{}
		files = append(files, clean)
		if len(files) >= maxHandoffFiles {
			break
		}
	}
	return UpstreamHandoff{
		SubtaskID:         spec.ID,
		Title:             proto.RedactPreview(spec.Title, 120),
		ConclusionSummary: proto.RedactPreview(out.ConclusionSummary, maxHandoffSummaryRunes),
		DiffRef:           proto.RedactPreview(out.DiffRef, maxHandoffDiffRefRunes),
		FilesChanged:      files,
		TestSummary:       proto.RedactPreview(out.TestSummary, maxHandoffTestRunes),
	}
}

// FormatHandoffPromptContext formats redacted upstream handoffs for injection into a worker prompt.
func FormatHandoffPromptContext(handoffs []UpstreamHandoff) string {
	if len(handoffs) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("[AirTTY Upstream Context Handoff]\n")
	for _, h := range handoffs {
		fmt.Fprintf(&b, "- %s (%s):\n", h.SubtaskID, h.Title)
		if h.ConclusionSummary != "" {
			fmt.Fprintf(&b, "  conclusion: %s\n", h.ConclusionSummary)
		}
		if h.DiffRef != "" {
			fmt.Fprintf(&b, "  diffRef: %s\n", h.DiffRef)
		}
		if len(h.FilesChanged) > 0 {
			fmt.Fprintf(&b, "  filesChanged: %s\n", strings.Join(h.FilesChanged, ", "))
		}
		if h.TestSummary != "" {
			fmt.Fprintf(&b, "  testSummary: %s\n", h.TestSummary)
		}
	}
	return strings.TrimRight(b.String(), "\n")
}

// RetryFeedback records a redacted failure digest and trimmed error tail fed back into the next attempt.
type RetryFeedback struct {
	Attempt       int    `json:"attempt"`
	FailureDigest string `json:"failureDigest"`
	ErrorTail     string `json:"errorTail,omitempty"`
}

// StepRequest is delivered to StepExecutor for each subtask attempt.
type StepRequest struct {
	RunID            string            `json:"runId"`
	Goal             string            `json:"goal"`
	RepoRoot         string            `json:"repoRoot,omitempty"`
	Subtask          SubtaskSpec       `json:"subtask"`
	Attempt          int               `json:"attempt"`     // 1-based attempt number
	MaxAttempts      int               `json:"maxAttempts"` // 1 + effective MaxRetries
	EffectivePrompt  string            `json:"effectivePrompt"`
	UpstreamHandoffs []UpstreamHandoff `json:"upstreamHandoffs,omitempty"`
	PreviousFailures []RetryFeedback   `json:"previousFailures,omitempty"`
}

// StepOutput captures the outcome of a single subtask execution attempt.
type StepOutput struct {
	ConclusionSummary string   `json:"conclusionSummary"`
	DiffRef           string   `json:"diffRef,omitempty"`
	DiffStat          string   `json:"diffStat,omitempty"`
	FilesChanged      []string `json:"filesChanged,omitempty"`
	TestSummary       string   `json:"testSummary,omitempty"`
	KeyDecisions      []string `json:"keyDecisions,omitempty"`
	AutoApprovedCount int      `json:"autoApprovedCount,omitempty"`
	VerifyPassed      bool     `json:"verifyPassed"`
	VerifyError       string   `json:"verifyError,omitempty"`
	VerifyOutputTail  string   `json:"verifyOutputTail,omitempty"`
}

// StepExecutor runs a single subtask attempt (injected for deterministic offline tests).
type StepExecutor interface {
	ExecuteStep(ctx context.Context, req StepRequest) (StepOutput, error)
}

// StepExecutorFunc adapts a plain function to StepExecutor.
type StepExecutorFunc func(ctx context.Context, req StepRequest) (StepOutput, error)

// ExecuteStep invokes f(ctx, req).
func (f StepExecutorFunc) ExecuteStep(ctx context.Context, req StepRequest) (StepOutput, error) {
	return f(ctx, req)
}

type nonRetryableError struct {
	err error
}

func (e nonRetryableError) Error() string { return e.err.Error() }
func (e nonRetryableError) Unwrap() error { return e.err }

// MarkNonRetryable wraps err so the Engine escalates directly to needs_attention without retrying.
func MarkNonRetryable(err error) error {
	if err == nil {
		return nil
	}
	return nonRetryableError{err: err}
}

func isNonRetryable(err error) bool {
	var nr nonRetryableError
	return errors.As(err, &nr)
}

// SubtaskResult captures final execution metrics and redacted artifacts for one subtask.
type SubtaskResult struct {
	SubtaskID         string           `json:"subtaskId"`
	Title             string           `json:"title"`
	TargetNode        string           `json:"targetNode"`
	Status            SubtaskStatus    `json:"status"`
	Attempts          int              `json:"attempts"`
	SelfHealAttempts  int              `json:"selfHealAttempts"`
	AutoApprovedCount int              `json:"autoApprovedCount"`
	Handoff           *UpstreamHandoff `json:"handoff,omitempty"`
	DiffStat          string           `json:"diffStat,omitempty"`
	KeyDecisions      []string         `json:"keyDecisions,omitempty"`
	Failures          []RetryFeedback  `json:"failures,omitempty"`
	LastError         string           `json:"lastError,omitempty"`
	StartedAtUnixMs   int64            `json:"startedAtUnixMs,omitempty"`
	FinishedAtUnixMs  int64            `json:"finishedAtUnixMs,omitempty"`
}

// RunResult is the complete outcome of an Autopilot Lite execution.
type RunResult struct {
	RunID            string                   `json:"runId"`
	Goal             string                   `json:"goal"`
	Status           RunStatus                `json:"status"`
	RequiresApproval bool                     `json:"requiresApproval,omitempty"`
	Subtasks         map[string]SubtaskResult `json:"subtasks"`
	Order            []string                 `json:"order"`
	Summary          AcceptanceSummary        `json:"summary"`
	StartedAtUnixMs  int64                    `json:"startedAtUnixMs"`
	FinishedAtUnixMs int64                    `json:"finishedAtUnixMs"`
	Error            string                   `json:"error,omitempty"`
}

// RunEvent reports non-blocking progress transitions during Execute.
type RunEvent struct {
	RunID     string        `json:"runId"`
	SubtaskID string        `json:"subtaskId,omitempty"`
	Status    SubtaskStatus `json:"status,omitempty"`
	Attempt   int           `json:"attempt,omitempty"`
	Message   string        `json:"message,omitempty"`
	AtUnixMs  int64         `json:"atUnixMs"`
}

// EngineOption configures an Autopilot Lite Engine.
type EngineOption func(*Engine)

// WithClock overrides the clock used for timestamps.
func WithClock(now func() time.Time) EngineOption {
	return func(e *Engine) {
		if now != nil {
			e.now = now
		}
	}
}

// WithMaxConcurrency caps concurrent subtasks dispatched by the Engine.
func WithMaxConcurrency(n int) EngineOption {
	return func(e *Engine) {
		if n > 0 {
			e.maxConcurrency = n
		}
	}
}

// WithEventSink installs a thread-safe progress callback invoked on subtask transitions.
func WithEventSink(fn func(RunEvent)) EngineOption {
	return func(e *Engine) {
		e.onEvent = fn
	}
}

// Engine executes validated RunPlans with bounded parallel dispatch, automatic
// redacted upstream handoff injection, and bounded self-healing retries.
type Engine struct {
	executor       StepExecutor
	maxConcurrency int
	now            func() time.Time
	onEvent        func(RunEvent)
}

// NewEngine constructs an Engine backed by executor.
func NewEngine(executor StepExecutor, opts ...EngineOption) *Engine {
	e := &Engine{
		executor: executor,
		now:      time.Now,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(e)
		}
	}
	return e
}

// Execute runs plan end-to-end and always returns a populated AcceptanceSummary
// once execution begins (or RunAwaitingApproval if explicit approval is required).
func (e *Engine) Execute(ctx context.Context, plan RunPlan) (RunResult, error) {
	if e == nil || e.executor == nil {
		return RunResult{}, errors.New("step executor is required")
	}
	ordered, err := plan.TopologicalSort()
	if err != nil {
		return RunResult{}, err
	}
	if err := plan.Spec.Validate(); err != nil {
		return RunResult{}, err
	}

	normSpec := plan.Spec.Normalize()
	startTime := e.now()
	orderIDs := make([]string, len(ordered))
	results := make(map[string]SubtaskResult, len(ordered))
	byID := make(map[string]SubtaskSpec, len(ordered))
	dependents := make(map[string][]string, len(ordered))
	pendingDeps := make(map[string]int, len(ordered))

	for i, st := range ordered {
		orderIDs[i] = st.ID
		byID[st.ID] = st
		pendingDeps[st.ID] = len(st.DependsOn)
		for _, dep := range st.DependsOn {
			dependents[dep] = append(dependents[dep], st.ID)
		}
		results[st.ID] = SubtaskResult{
			SubtaskID:  st.ID,
			Title:      proto.RedactPreview(st.Title, 120),
			TargetNode: st.TargetNode,
			Status:     SubtaskPending,
		}
	}

	res := RunResult{
		RunID:           normSpec.RunID,
		Goal:            proto.RedactPreview(normSpec.Goal, proto.DefaultMaxSummaryRunes),
		Status:          RunRunning,
		Subtasks:        results,
		Order:           orderIDs,
		StartedAtUnixMs: startTime.UnixMilli(),
	}

	if plan.NeedsPlanApproval() {
		res.Status = RunAwaitingApproval
		res.RequiresApproval = true
		res.FinishedAtUnixMs = e.now().UnixMilli()
		res.Error = ErrPlanApprovalRequired.Error()
		res.Summary = GenerateAcceptanceSummary(res)
		return res, ErrPlanApprovalRequired
	}

	limit := normSpec.EffectiveMaxConcurrency()
	if e.maxConcurrency > 0 && e.maxConcurrency < limit {
		limit = e.maxConcurrency
	}
	if limit <= 0 {
		limit = DefaultMaxConcurrency
	}

	maxRetries := normSpec.EffectiveMaxRetries()
	maxAttempts := 1 + maxRetries
	runDuration := normSpec.EffectiveMaxRunDuration()

	runCtx, cancel := context.WithTimeout(ctx, runDuration)
	defer cancel()

	type completion struct {
		id  string
		res SubtaskResult
	}
	doneCh := make(chan completion, len(ordered))
	var wg sync.WaitGroup
	var emitMu sync.Mutex
	safeEmit := func(ev RunEvent) {
		if e.onEvent == nil {
			return
		}
		emitMu.Lock()
		defer emitMu.Unlock()
		e.onEvent(ev)
	}

	var readyQueue []string
	for _, st := range ordered {
		if pendingDeps[st.ID] == 0 {
			readyQueue = append(readyQueue, st.ID)
		}
	}

	inFlight := 0
	terminalCount := 0
	var skipDescendants func(failedID, rootCauseID string)
	skipDescendants = func(failedID, rootCauseID string) {
		for _, childID := range dependents[failedID] {
			cur := results[childID]
			if cur.Status != SubtaskPending {
				continue
			}
			cur.Status = SubtaskSkipped
			cur.LastError = fmt.Sprintf("skipped because upstream subtask %q did not pass", rootCauseID)
			cur.FinishedAtUnixMs = e.now().UnixMilli()
			results[childID] = cur
			terminalCount++
			safeEmit(RunEvent{
				RunID:     normSpec.RunID,
				SubtaskID: childID,
				Status:    SubtaskSkipped,
				Message:   cur.LastError,
				AtUnixMs:  cur.FinishedAtUnixMs,
			})
			skipDescendants(childID, rootCauseID)
		}
	}

	dispatch := func(id string) {
		spec := byID[id]
		handoffs := make([]UpstreamHandoff, 0, len(spec.DependsOn))
		for _, depID := range spec.DependsOn {
			depRes := results[depID]
			if depRes.Handoff != nil {
				handoffs = append(handoffs, *depRes.Handoff)
			}
		}
		cur := results[id]
		cur.Status = SubtaskRunning
		cur.StartedAtUnixMs = e.now().UnixMilli()
		results[id] = cur
		inFlight++

		wg.Add(1)
		go func(st SubtaskSpec, up []UpstreamHandoff, startedMs int64) {
			defer wg.Done()
			sr := e.runSubtaskWithRetries(runCtx, ctx, normSpec, st, up, maxAttempts, startedMs, safeEmit)
			doneCh <- completion{id: st.ID, res: sr}
		}(spec, handoffs, cur.StartedAtUnixMs)
	}

	for terminalCount < len(ordered) {
		// Launch ready subtasks up to bounded concurrency unless context already terminated.
		for inFlight < limit && len(readyQueue) > 0 && runCtx.Err() == nil {
			nextID := readyQueue[0]
			readyQueue = readyQueue[1:]
			if results[nextID].Status != SubtaskPending {
				continue
			}
			dispatch(nextID)
		}

		// If context ended and nothing is running, finalize remaining pending subtasks.
		if runCtx.Err() != nil && inFlight == 0 {
			finStatus := SubtaskCanceled
			finErr := "canceled"
			if ctx.Err() == nil && errors.Is(runCtx.Err(), context.DeadlineExceeded) {
				finStatus = SubtaskNeedsAttention
				finErr = fmt.Sprintf("run exceeded max duration (%s)", runDuration)
			}
			nowMs := e.now().UnixMilli()
			for _, id := range orderIDs {
				cur := results[id]
				if cur.Status == SubtaskPending {
					cur.Status = finStatus
					cur.LastError = finErr
					cur.FinishedAtUnixMs = nowMs
					results[id] = cur
					terminalCount++
				}
			}
			break
		}

		if inFlight == 0 {
			// All remaining pending nodes unreachable (defensive guard).
			break
		}

		comp := <-doneCh
		inFlight--
		results[comp.id] = comp.res
		terminalCount++

		if comp.res.Status == SubtaskPassed {
			for _, childID := range dependents[comp.id] {
				if results[childID].Status != SubtaskPending {
					continue
				}
				pendingDeps[childID]--
				if pendingDeps[childID] == 0 {
					readyQueue = append(readyQueue, childID)
				}
			}
		} else {
			skipDescendants(comp.id, comp.id)
		}
	}

	wg.Wait()

	res.FinishedAtUnixMs = e.now().UnixMilli()
	res.Status = computeRunStatus(ctx, runCtx, results, orderIDs)
	switch res.Status {
	case RunTimedOut:
		res.Error = fmt.Sprintf("run timed out after %s", runDuration)
	case RunCanceled:
		res.Error = "run canceled"
	case RunNeedsAttention:
		res.Error = "one or more subtasks exhausted self-heal retries and require attention"
	}
	res.Summary = GenerateAcceptanceSummary(res)

	if res.Status == RunCanceled {
		return res, ctx.Err()
	}
	if res.Status == RunTimedOut {
		return res, context.DeadlineExceeded
	}
	return res, nil
}

func (e *Engine) runSubtaskWithRetries(
	runCtx context.Context,
	parentCtx context.Context,
	spec RunSpec,
	st SubtaskSpec,
	handoffs []UpstreamHandoff,
	maxAttempts int,
	startedMs int64,
	emit func(RunEvent),
) SubtaskResult {
	sr := SubtaskResult{
		SubtaskID:       st.ID,
		Title:           proto.RedactPreview(st.Title, 120),
		TargetNode:      st.TargetNode,
		Status:          SubtaskRunning,
		StartedAtUnixMs: startedMs,
	}

	var failures []RetryFeedback
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if runCtx.Err() != nil {
			sr.FinishedAtUnixMs = e.now().UnixMilli()
			if parentCtx.Err() != nil {
				sr.Status = SubtaskCanceled
				sr.LastError = "canceled"
			} else {
				sr.Status = SubtaskNeedsAttention
				sr.LastError = fmt.Sprintf("deadline exceeded before attempt %d", attempt)
			}
			sr.Failures = failures
			emit(RunEvent{
				RunID:     spec.RunID,
				SubtaskID: st.ID,
				Status:    sr.Status,
				Attempt:   attempt,
				Message:   sr.LastError,
				AtUnixMs:  sr.FinishedAtUnixMs,
			})
			return sr
		}

		status := SubtaskRunning
		if attempt > 1 {
			status = SubtaskRetrying
		}
		emit(RunEvent{
			RunID:     spec.RunID,
			SubtaskID: st.ID,
			Status:    status,
			Attempt:   attempt,
			AtUnixMs:  e.now().UnixMilli(),
		})

		req := StepRequest{
			RunID:            spec.RunID,
			Goal:             spec.Goal,
			RepoRoot:         spec.RepoRoot,
			Subtask:          st,
			Attempt:          attempt,
			MaxAttempts:      maxAttempts,
			EffectivePrompt:  buildEffectivePrompt(st.Prompt, handoffs, failures),
			UpstreamHandoffs: append([]UpstreamHandoff(nil), handoffs...),
			PreviousFailures: append([]RetryFeedback(nil), failures...),
		}

		out, err := e.executor.ExecuteStep(runCtx, req)
		sr.Attempts = attempt
		if attempt > 1 {
			sr.SelfHealAttempts = attempt - 1
		}
		if out.AutoApprovedCount > 0 {
			sr.AutoApprovedCount += out.AutoApprovedCount
		}

		if runCtx.Err() != nil {
			sr.FinishedAtUnixMs = e.now().UnixMilli()
			if parentCtx.Err() != nil {
				sr.Status = SubtaskCanceled
				sr.LastError = "canceled"
			} else {
				sr.Status = SubtaskNeedsAttention
				sr.LastError = "run deadline exceeded"
			}
			sr.Failures = failures
			emit(RunEvent{
				RunID:     spec.RunID,
				SubtaskID: st.ID,
				Status:    sr.Status,
				Attempt:   attempt,
				Message:   sr.LastError,
				AtUnixMs:  sr.FinishedAtUnixMs,
			})
			return sr
		}

		verifyFailed := err == nil && !out.VerifyPassed && (st.VerifyCmd != "" || strings.TrimSpace(out.VerifyError) != "" || strings.TrimSpace(out.VerifyOutputTail) != "")
		if err == nil && !verifyFailed {
			h := BuildUpstreamHandoff(st, out)
			sr.Status = SubtaskPassed
			sr.Handoff = &h
			sr.DiffStat = proto.RedactPreview(out.DiffStat, 160)
			for _, d := range out.KeyDecisions {
				if clean := proto.RedactPreview(d, 180); clean != "" {
					sr.KeyDecisions = append(sr.KeyDecisions, clean)
				}
			}
			sr.Failures = failures
			sr.LastError = ""
			sr.FinishedAtUnixMs = e.now().UnixMilli()
			emit(RunEvent{
				RunID:     spec.RunID,
				SubtaskID: st.ID,
				Status:    SubtaskPassed,
				Attempt:   attempt,
				Message:   h.ConclusionSummary,
				AtUnixMs:  sr.FinishedAtUnixMs,
			})
			return sr
		}

		digestRaw := ""
		if err != nil {
			digestRaw = err.Error()
		} else if strings.TrimSpace(out.VerifyError) != "" {
			digestRaw = out.VerifyError
		} else {
			digestRaw = "verification command failed"
		}
		fb := RetryFeedback{
			Attempt:       attempt,
			FailureDigest: proto.RedactPreview(digestRaw, maxFailureDigestRunes),
			ErrorTail:     redactTail(out.VerifyOutputTail, maxFailureTailInput, maxFailureTailRunes),
		}
		failures = append(failures, fb)
		sr.LastError = fb.FailureDigest
		sr.Failures = failures

		if isNonRetryable(err) {
			break
		}
	}

	sr.Status = SubtaskNeedsAttention
	sr.FinishedAtUnixMs = e.now().UnixMilli()
	emit(RunEvent{
		RunID:     spec.RunID,
		SubtaskID: st.ID,
		Status:    SubtaskNeedsAttention,
		Attempt:   sr.Attempts,
		Message:   sr.LastError,
		AtUnixMs:  sr.FinishedAtUnixMs,
	})
	return sr
}

func buildEffectivePrompt(basePrompt string, handoffs []UpstreamHandoff, failures []RetryFeedback) string {
	var sections []string
	sections = append(sections, strings.TrimSpace(basePrompt))
	if ctxBlock := FormatHandoffPromptContext(handoffs); ctxBlock != "" {
		sections = append(sections, ctxBlock)
	}
	if len(failures) > 0 {
		var b strings.Builder
		b.WriteString("[AirTTY Self-Heal Retry Context]\n")
		for _, f := range failures {
			fmt.Fprintf(&b, "- attempt %d failed: %s\n", f.Attempt, f.FailureDigest)
			if f.ErrorTail != "" {
				fmt.Fprintf(&b, "  errorTail: %s\n", f.ErrorTail)
			}
		}
		b.WriteString("Fix the failure above and re-run verification.")
		sections = append(sections, b.String())
	}
	return strings.Join(sections, "\n\n")
}

// redactTail takes the trailing runes of raw before redacting secrets and
// clamping to maxRunes, ensuring the end of a long failure log is preserved.
func redactTail(raw string, keepTailRunes, maxRunes int) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if keepTailRunes > 0 && utf8.RuneCountInString(trimmed) > keepTailRunes {
		runes := []rune(trimmed)
		trimmed = string(runes[len(runes)-keepTailRunes:])
	}
	return proto.RedactPreview(trimmed, maxRunes)
}

func computeRunStatus(parentCtx, runCtx context.Context, results map[string]SubtaskResult, order []string) RunStatus {
	if parentCtx.Err() != nil {
		return RunCanceled
	}
	if errors.Is(runCtx.Err(), context.DeadlineExceeded) {
		return RunTimedOut
	}
	allPassed := len(order) > 0
	for _, id := range order {
		switch results[id].Status {
		case SubtaskPassed:
		case SubtaskNeedsAttention, SubtaskSkipped:
			allPassed = false
		case SubtaskCanceled:
			return RunCanceled
		default:
			allPassed = false
		}
	}
	if allPassed {
		return RunSucceeded
	}
	return RunNeedsAttention
}
