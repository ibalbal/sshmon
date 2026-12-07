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
	MaxHandoffContextRunes = 8192
	maxFailureDigestRunes  = 240
	maxRedactChunkBytes    = 64 * 1024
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

// FormatHandoffPromptContext formats and redacts upstream handoffs for injection
// into a worker prompt, enforcing an aggregate rune ceiling (MaxHandoffContextRunes)
// so large fan-in DAGs cannot bloat downstream prompts.
func FormatHandoffPromptContext(handoffs []UpstreamHandoff) string {
	if len(handoffs) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("[AirTTY Upstream Context Handoff]\n")
	for _, h := range handoffs {
		id := proto.RedactPreview(h.SubtaskID, 64)
		title := proto.RedactPreview(h.Title, 120)
		conclusion := proto.RedactPreview(h.ConclusionSummary, maxHandoffSummaryRunes)
		diffRef := proto.RedactPreview(h.DiffRef, maxHandoffDiffRefRunes)
		testSum := proto.RedactPreview(h.TestSummary, maxHandoffTestRunes)
		var files []string
		for _, f := range h.FilesChanged {
			if clean := proto.RedactPreview(f, maxHandoffFileRunes); clean != "" {
				files = append(files, clean)
				if len(files) >= maxHandoffFiles {
					break
				}
			}
		}
		var entry strings.Builder
		fmt.Fprintf(&entry, "- %s (%s):\n", id, title)
		if conclusion != "" {
			fmt.Fprintf(&entry, "  conclusion: %s\n", conclusion)
		}
		if diffRef != "" {
			fmt.Fprintf(&entry, "  diffRef: %s\n", diffRef)
		}
		if len(files) > 0 {
			fmt.Fprintf(&entry, "  filesChanged: %s\n", strings.Join(files, ", "))
		}
		if testSum != "" {
			fmt.Fprintf(&entry, "  testSummary: %s\n", testSum)
		}
		const truncMarker = "\n[... upstream handoff context truncated ...]"
		curRunes := utf8.RuneCountInString(b.String())
		entryRunes := utf8.RuneCountInString(entry.String())
		markerRunes := utf8.RuneCountInString(truncMarker)
		if curRunes+entryRunes > MaxHandoffContextRunes {
			avail := MaxHandoffContextRunes - curRunes - markerRunes
			if avail > 0 {
				er := []rune(entry.String())
				if avail < len(er) {
					b.WriteString(string(er[:avail]))
				}
			}
			b.WriteString(strings.TrimPrefix(truncMarker, "\n"))
			return strings.TrimRight(b.String(), "\n")
		}
		b.WriteString(entry.String())
	}
	return strings.TrimRight(b.String(), "\n")
}

func cloneUpstreamHandoffs(in []UpstreamHandoff) []UpstreamHandoff {
	if len(in) == 0 {
		return nil
	}
	out := make([]UpstreamHandoff, len(in))
	for i, h := range in {
		cp := h
		if len(h.FilesChanged) > 0 {
			cp.FilesChanged = append([]string(nil), h.FilesChanged...)
		}
		out[i] = cp
	}
	return out
}

func cloneSubtaskSpec(st SubtaskSpec) SubtaskSpec {
	cp := st
	if len(st.DependsOn) > 0 {
		cp.DependsOn = append([]string(nil), st.DependsOn...)
	}
	return cp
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
				h := *depRes.Handoff
				if len(h.FilesChanged) > 0 {
					h.FilesChanged = append([]string(nil), h.FilesChanged...)
				}
				handoffs = append(handoffs, h)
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
			Subtask:          cloneSubtaskSpec(st),
			Attempt:          attempt,
			MaxAttempts:      maxAttempts,
			EffectivePrompt:  buildEffectivePrompt(st.Prompt, handoffs, failures),
			UpstreamHandoffs: cloneUpstreamHandoffs(handoffs),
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
			ErrorTail:     redactTail(out.VerifyOutputTail, maxFailureTailRunes),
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

// redactTail redacts secrets BEFORE slicing the trailing maxRunes runes so
// secret prefixes (e.g. "password=", PEM headers) are never severed prior to
// redaction AND the actual end of a long failure log is preserved.
func redactTail(raw string, maxRunes int) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || maxRunes <= 0 {
		return ""
	}
	chunk := trimmed
	if len(chunk) > maxRedactChunkBytes {
		const pemHeader = "-----BEGIN PRIVATE KEY-----\n"
		// Leave headroom for synthetic PEM header if a multi-line PEM block spans the cut.
		cut := len(chunk) - (maxRedactChunkBytes - len(pemHeader))
		for cut < len(chunk) && !utf8.RuneStart(chunk[cut]) {
			cut++
		}
		prefix := chunk[:cut]
		chunk = chunk[cut:]
		// If we cut in the middle of a token/line (e.g. mid "password=secret"), advance
		// to the next line break when available so key=value redaction remains intact.
		if nl := strings.IndexByte(chunk, '\n'); nl >= 0 && nl < len(chunk)-1 {
			prefix += chunk[:nl+1]
			chunk = chunk[nl+1:]
		}
		lastBegin := strings.LastIndex(prefix, "-----BEGIN ")
		lastEnd := strings.LastIndex(prefix, "-----END ")
		if lastBegin > lastEnd && strings.Contains(prefix[lastBegin:], "PRIVATE KEY-----") {
			chunk = pemHeader + chunk
		}
	}

	fullRunes := utf8.RuneCountInString(chunk) + 64
	redacted := proto.RedactPreview(chunk, fullRunes)
	runes := []rune(redacted)
	if len(runes) <= maxRunes {
		return redacted
	}
	tail := string(runes[len(runes)-maxRunes:])
	// Avoid returning a severed partial "[REDACTED]" marker at the start of tail.
	const redTok = "[REDACTED]"
	if idx := strings.IndexByte(tail, ']'); idx >= 0 && idx < len(redTok) {
		prefixPart := tail[:idx+1]
		if strings.HasSuffix(redTok, prefixPart) && !strings.HasPrefix(tail, redTok) {
			tail = strings.TrimLeft(tail[idx+1:], " ")
			if len([]rune(redTok+" "+tail)) <= maxRunes {
				tail = redTok + " " + tail
			}
		}
	}
	return strings.TrimSpace(tail)
}

func computeRunStatus(parentCtx, runCtx context.Context, results map[string]SubtaskResult, order []string) RunStatus {
	allPassed := len(order) > 0
	hasCanceled := false
	for _, id := range order {
		switch results[id].Status {
		case SubtaskPassed:
		case SubtaskCanceled:
			allPassed = false
			hasCanceled = true
		default:
			allPassed = false
		}
	}
	// Check 100% completion before deadline/cancel so a finished run is never
	// reclassified as timed_out if MaxRunDuration fires after the last subtask passed.
	if allPassed {
		return RunSucceeded
	}
	if parentCtx.Err() != nil || hasCanceled {
		return RunCanceled
	}
	if errors.Is(runCtx.Err(), context.DeadlineExceeded) {
		return RunTimedOut
	}
	return RunNeedsAttention
}
