package autopilot

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

const (
	DefaultMaxRetries     = 3
	MaxRetriesCap         = 5
	DefaultMaxRunDuration = 45 * time.Minute
	DefaultMaxConcurrency = 4
	MaxSubtasksPerPlan    = 32
	TargetNodeAuto        = "auto"
	APNsCategorySummary   = "AUTOPILOT_SUMMARY"
)

var (
	// ErrEmptyPlan indicates a RunPlan has no subtasks.
	ErrEmptyPlan = errors.New("run plan must contain at least one subtask")
	// ErrDuplicateSubtaskID indicates two subtasks share the same ID.
	ErrDuplicateSubtaskID = errors.New("duplicate subtask id")
	// ErrMissingDependency indicates a subtask references an unknown upstream ID.
	ErrMissingDependency = errors.New("missing upstream dependency")
	// ErrCycleDetected indicates the subtask dependency graph contains a cycle.
	ErrCycleDetected = errors.New("dependency cycle detected")
	// ErrPlanApprovalRequired indicates a plan requires explicit ApprovePlan before execution.
	ErrPlanApprovalRequired = errors.New("multi-module run plan requires approval before execution")

	subtaskIDRegex    = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$`)
	seqClauseSepRegex = regexp.MustCompile(`(?i)\s+(?:and\s+then|then)\s+`)
)

// RunSpec declares top-level inputs and guardrails for an Autopilot Lite run.
type RunSpec struct {
	RunID           string        `json:"runId"`
	Goal            string        `json:"goal"`
	RepoRoot        string        `json:"repoRoot,omitempty"`
	PreferredNode   string        `json:"preferredNode,omitempty"`
	AutoStartSimple bool          `json:"autoStartSimple"`
	AutoStartMulti  bool          `json:"autoStartMulti"`
	MaxRetries      int           `json:"maxRetries"`
	DisableRetry    bool          `json:"disableRetry,omitempty"`
	MaxRunDuration  time.Duration `json:"maxRunDuration"`
	MaxConcurrency  int           `json:"maxConcurrency,omitempty"`
}

// EffectiveMaxRetries returns the normalized retry limit (default 3, capped at 5, or 0 when DisableRetry is set).
func (s RunSpec) EffectiveMaxRetries() int {
	if s.DisableRetry {
		return 0
	}
	if s.MaxRetries <= 0 {
		return DefaultMaxRetries
	}
	if s.MaxRetries > MaxRetriesCap {
		return MaxRetriesCap
	}
	return s.MaxRetries
}

// EffectiveMaxRunDuration returns the normalized run deadline (default 45m).
func (s RunSpec) EffectiveMaxRunDuration() time.Duration {
	if s.MaxRunDuration <= 0 {
		return DefaultMaxRunDuration
	}
	return s.MaxRunDuration
}

// EffectiveMaxConcurrency returns the normalized parallel worker cap (default 4).
func (s RunSpec) EffectiveMaxConcurrency() int {
	if s.MaxConcurrency <= 0 {
		return DefaultMaxConcurrency
	}
	return s.MaxConcurrency
}

// Normalize fills defaults and clamps MaxRetries to MaxRetriesCap.
func (s RunSpec) Normalize() RunSpec {
	out := s
	out.RunID = strings.TrimSpace(out.RunID)
	out.Goal = strings.TrimSpace(out.Goal)
	out.RepoRoot = strings.TrimSpace(out.RepoRoot)
	out.PreferredNode = strings.TrimSpace(out.PreferredNode)
	if out.PreferredNode == "" {
		out.PreferredNode = TargetNodeAuto
	}
	if out.DisableRetry {
		out.MaxRetries = 0
	} else if out.MaxRetries == 0 {
		out.MaxRetries = DefaultMaxRetries
	} else if out.MaxRetries > MaxRetriesCap {
		out.MaxRetries = MaxRetriesCap
	}
	if out.MaxRunDuration == 0 {
		out.MaxRunDuration = DefaultMaxRunDuration
	}
	if out.MaxConcurrency <= 0 {
		out.MaxConcurrency = DefaultMaxConcurrency
	}
	return out
}

// Validate verifies required RunSpec fields and non-negative bounds.
func (s RunSpec) Validate() error {
	if strings.TrimSpace(s.RunID) == "" {
		return errors.New("runId is required")
	}
	if strings.ContainsAny(s.RunID, "\x00\r\n") {
		return errors.New("runId contains invalid control characters")
	}
	if strings.TrimSpace(s.Goal) == "" {
		return errors.New("goal is required")
	}
	if strings.ContainsAny(s.PreferredNode, "\x00\r\n \t") {
		return fmt.Errorf("invalid preferredNode %q", s.PreferredNode)
	}
	if s.MaxRetries < 0 {
		return fmt.Errorf("maxRetries must be non-negative, got %d", s.MaxRetries)
	}
	if s.MaxRunDuration < 0 {
		return fmt.Errorf("maxRunDuration must be non-negative, got %s", s.MaxRunDuration)
	}
	if s.MaxConcurrency < 0 {
		return fmt.Errorf("maxConcurrency must be non-negative, got %d", s.MaxConcurrency)
	}
	return nil
}

// SubtaskSpec defines a single node in an Autopilot Lite DAG.
type SubtaskSpec struct {
	ID         string          `json:"id"`
	Title      string          `json:"title"`
	Prompt     string          `json:"prompt"`
	TargetNode string          `json:"targetNode"` // "auto" or explicit nodeID
	AgentKind  proto.AgentKind `json:"agentKind,omitempty"`
	DependsOn  []string        `json:"dependsOn,omitempty"`
	VerifyCmd  string          `json:"verifyCmd,omitempty"`
}

// RunPlan holds a validated, compact execution plan and approval state.
type RunPlan struct {
	Spec             RunSpec       `json:"spec"`
	Subtasks         []SubtaskSpec `json:"subtasks"`
	RequiresApproval bool          `json:"requiresApproval"`
	Approved         bool          `json:"approved"`
	ApprovedDigest   string        `json:"approvedDigest,omitempty"`
	ApprovedAtUnixMs int64         `json:"approvedAtUnixMs,omitempty"`
	ApprovedBy       string        `json:"approvedBy,omitempty"`
	CreatedAtUnixMs  int64         `json:"createdAtUnixMs"`
}

// PlanCardItem summarizes one subtask inside a compact UI/CLI plan card.
type PlanCardItem struct {
	ID         string          `json:"id"`
	Title      string          `json:"title"`
	TargetNode string          `json:"targetNode"`
	AgentKind  proto.AgentKind `json:"agentKind,omitempty"`
	DependsOn  []string        `json:"dependsOn,omitempty"`
	VerifyCmd  string          `json:"verifyCmd,omitempty"`
}

// PlanCard is the compact 1-card summary presented before starting a multi-module run.
type PlanCard struct {
	RunID            string           `json:"runId"`
	Goal             string           `json:"goal"`
	Mode             string           `json:"mode"` // "simple" | "multi"
	RequiresApproval bool             `json:"requiresApproval"`
	Approved         bool             `json:"approved"`
	SubtaskCount     int              `json:"subtaskCount"`
	MaxRetries       int              `json:"maxRetries"`
	MaxRunMinutes    int              `json:"maxRunMinutes"`
	Waves            [][]PlanCardItem `json:"waves"`
}

// NewRunPlan constructs, normalizes, and validates a RunPlan.
func NewRunPlan(spec RunSpec, subtasks []SubtaskSpec, now time.Time) (RunPlan, error) {
	normSpec := spec.Normalize()
	if normSpec.RunID == "" {
		normSpec.RunID = generateRunID()
	}
	if now.IsZero() {
		now = time.Now()
	}
	copied := make([]SubtaskSpec, len(subtasks))
	for i, st := range subtasks {
		st.ID = strings.TrimSpace(st.ID)
		st.Title = strings.TrimSpace(st.Title)
		st.Prompt = strings.TrimSpace(st.Prompt)
		st.TargetNode = strings.TrimSpace(st.TargetNode)
		if st.TargetNode == "" {
			st.TargetNode = normSpec.PreferredNode
		}
		st.VerifyCmd = strings.TrimSpace(st.VerifyCmd)
		st.DependsOn = dedupeStrings(st.DependsOn)
		copied[i] = st
	}
	plan := RunPlan{
		Spec:            normSpec,
		Subtasks:        copied,
		CreatedAtUnixMs: now.UnixMilli(),
	}
	if err := plan.Validate(); err != nil {
		return RunPlan{}, err
	}
	plan.RequiresApproval = plan.NeedsPlanApproval()
	return plan, nil
}

// IsSimple reports whether the plan qualifies for the single-task fast path.
func (p RunPlan) IsSimple() bool {
	return len(p.Subtasks) == 1 && len(p.Subtasks[0].DependsOn) == 0
}

// Digest returns a deterministic SHA-256 hex digest binding Spec and Subtasks
// so any post-approval plan mutation invalidates ApprovedDigest.
func (p RunPlan) Digest() string {
	payload := struct {
		Spec     RunSpec       `json:"spec"`
		Subtasks []SubtaskSpec `json:"subtasks"`
	}{
		Spec:     p.Spec,
		Subtasks: p.Subtasks,
	}
	raw, _ := json.Marshal(payload)
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

// NeedsPlanApproval reports whether Engine.Execute must wait for explicit ApprovePlan.
// Simple tasks skip approval when Spec.AutoStartSimple is true; multi-subtask
// plans require 1-click ApprovePlan unless Spec.AutoStartMulti is true.
// If ApprovedDigest is set, any mutation to Spec or Subtasks invalidates approval.
func (p RunPlan) NeedsPlanApproval() bool {
	if p.Approved {
		if p.ApprovedDigest != "" {
			cur := p.Digest()
			if len(cur) != len(p.ApprovedDigest) || subtle.ConstantTimeCompare([]byte(cur), []byte(p.ApprovedDigest)) != 1 {
				return true
			}
		}
		return false
	}
	if p.IsSimple() {
		return !p.Spec.AutoStartSimple
	}
	return !p.Spec.AutoStartMulti
}

// ApprovePlan marks a compact multi-module plan approved and binds ApprovedDigest
// to the current Spec and Subtasks.
func (p *RunPlan) ApprovePlan(actor string, now time.Time) {
	if p == nil {
		return
	}
	if now.IsZero() {
		now = time.Now()
	}
	p.Approved = true
	p.ApprovedDigest = p.Digest()
	p.RequiresApproval = false
	p.ApprovedBy = strings.TrimSpace(actor)
	p.ApprovedAtUnixMs = now.UnixMilli()
}

// Validate checks RunSpec, subtask fields, duplicate IDs, missing dependencies, and cycles.
func (p RunPlan) Validate() error {
	if err := p.Spec.Validate(); err != nil {
		return fmt.Errorf("spec: %w", err)
	}
	_, err := p.TopologicalSort()
	return err
}

// TopologicalSort validates the subtask DAG and returns subtasks in a deterministic
// topological execution order (preserving input order among ready nodes).
func (p RunPlan) TopologicalSort() ([]SubtaskSpec, error) {
	waves, err := p.ExecutionWaves()
	if err != nil {
		return nil, err
	}
	out := make([]SubtaskSpec, 0, len(p.Subtasks))
	for _, w := range waves {
		out = append(out, w...)
	}
	return out, nil
}

// ExecutionWaves validates the DAG and groups subtasks into parallelizable waves.
func (p RunPlan) ExecutionWaves() ([][]SubtaskSpec, error) {
	if len(p.Subtasks) == 0 {
		return nil, ErrEmptyPlan
	}
	if len(p.Subtasks) > MaxSubtasksPerPlan {
		return nil, fmt.Errorf("plan has %d subtasks (max %d)", len(p.Subtasks), MaxSubtasksPerPlan)
	}

	byID := make(map[string]SubtaskSpec, len(p.Subtasks))
	indexOf := make(map[string]int, len(p.Subtasks))
	for i, raw := range p.Subtasks {
		st := raw
		st.ID = strings.TrimSpace(st.ID)
		st.Title = strings.TrimSpace(st.Title)
		st.Prompt = strings.TrimSpace(st.Prompt)
		st.TargetNode = strings.TrimSpace(st.TargetNode)
		if st.TargetNode == "" {
			st.TargetNode = p.Spec.PreferredNode
			if st.TargetNode == "" {
				st.TargetNode = TargetNodeAuto
			}
		}
		if !subtaskIDRegex.MatchString(st.ID) {
			return nil, fmt.Errorf("invalid subtask id %q", raw.ID)
		}
		if _, dup := byID[st.ID]; dup {
			return nil, fmt.Errorf("%w: %s", ErrDuplicateSubtaskID, st.ID)
		}
		if st.Title == "" {
			return nil, fmt.Errorf("subtask %q: title is required", st.ID)
		}
		if st.Prompt == "" {
			return nil, fmt.Errorf("subtask %q: prompt is required", st.ID)
		}
		if strings.ContainsAny(st.TargetNode, "\x00\r\n \t") {
			return nil, fmt.Errorf("subtask %q: invalid targetNode %q", st.ID, st.TargetNode)
		}
		if st.AgentKind != "" && !st.AgentKind.Valid() {
			return nil, fmt.Errorf("subtask %q: invalid agentKind %q", st.ID, st.AgentKind)
		}
		st.DependsOn = dedupeStrings(st.DependsOn)
		byID[st.ID] = st
		indexOf[st.ID] = i
	}

	inDegree := make(map[string]int, len(byID))
	dependents := make(map[string][]string, len(byID))
	for _, raw := range p.Subtasks {
		id := strings.TrimSpace(raw.ID)
		st := byID[id]
		for _, dep := range st.DependsOn {
			if dep == id {
				return nil, fmt.Errorf("%w: subtask %q depends on itself", ErrCycleDetected, id)
			}
			if _, ok := byID[dep]; !ok {
				return nil, fmt.Errorf("%w: subtask %q depends on unknown subtask %q", ErrMissingDependency, id, dep)
			}
			inDegree[id]++
			dependents[dep] = append(dependents[dep], id)
		}
	}

	var ready []string
	for _, raw := range p.Subtasks {
		id := strings.TrimSpace(raw.ID)
		if inDegree[id] == 0 {
			ready = append(ready, id)
		}
	}

	var waves [][]SubtaskSpec
	visited := 0
	for len(ready) > 0 {
		sort.Slice(ready, func(i, j int) bool {
			return indexOf[ready[i]] < indexOf[ready[j]]
		})
		wave := make([]SubtaskSpec, 0, len(ready))
		var next []string
		for _, id := range ready {
			wave = append(wave, byID[id])
			visited++
			for _, child := range dependents[id] {
				inDegree[child]--
				if inDegree[child] == 0 {
					next = append(next, child)
				}
			}
		}
		waves = append(waves, wave)
		ready = next
	}

	if visited < len(byID) {
		var stuck []string
		for id, deg := range inDegree {
			if deg > 0 {
				stuck = append(stuck, id)
			}
		}
		sort.Strings(stuck)
		return nil, fmt.Errorf("%w: involved subtasks %v", ErrCycleDetected, stuck)
	}
	return waves, nil
}

// PlanCard returns the compact single-card representation of the RunPlan.
func (p RunPlan) PlanCard() (PlanCard, error) {
	waves, err := p.ExecutionWaves()
	if err != nil {
		return PlanCard{}, err
	}
	mode := "multi"
	if p.IsSimple() {
		mode = "simple"
	}
	cardWaves := make([][]PlanCardItem, len(waves))
	for i, w := range waves {
		items := make([]PlanCardItem, len(w))
		for j, st := range w {
			items[j] = PlanCardItem{
				ID:         st.ID,
				Title:      proto.RedactPreview(st.Title, 120),
				TargetNode: st.TargetNode,
				AgentKind:  st.AgentKind,
				DependsOn:  append([]string(nil), st.DependsOn...),
				VerifyCmd:  proto.RedactPreview(st.VerifyCmd, 160),
			}
		}
		cardWaves[i] = items
	}
	mins := int(p.Spec.EffectiveMaxRunDuration() / time.Minute)
	if mins <= 0 {
		mins = 1
	}
	return PlanCard{
		RunID:            p.Spec.RunID,
		Goal:             proto.RedactPreview(p.Spec.Goal, proto.DefaultMaxSummaryRunes),
		Mode:             mode,
		RequiresApproval: p.NeedsPlanApproval(),
		Approved:         p.Approved,
		SubtaskCount:     len(p.Subtasks),
		MaxRetries:       p.Spec.EffectiveMaxRetries(),
		MaxRunMinutes:    mins,
		Waves:            cardWaves,
	}, nil
}

// BuildHeuristicPlan turns a one-sentence goal into a deterministic offline RunPlan.
// Single-focus goals produce a single-subtask fast-path plan; multi-step goals
// (separated by ';' or " then ", or spanning multiple components) produce a
// parallel + serial verification DAG.
func BuildHeuristicPlan(spec RunSpec, defaultAgent proto.AgentKind, now time.Time) (RunPlan, error) {
	norm := spec.Normalize()
	if norm.RunID == "" {
		norm.RunID = generateRunID()
	}
	if norm.Goal == "" {
		return RunPlan{}, errors.New("goal is required")
	}
	if defaultAgent == "" {
		defaultAgent = proto.AgentKindClaude
	}
	if !defaultAgent.Valid() {
		return RunPlan{}, fmt.Errorf("invalid defaultAgent %q", defaultAgent)
	}

	clauses := splitSequentialClauses(norm.Goal)
	if len(clauses) > 1 {
		subtasks := make([]SubtaskSpec, 0, len(clauses))
		for i, cl := range clauses {
			id := fmt.Sprintf("step-%d", i+1)
			var deps []string
			if i > 0 {
				deps = []string{fmt.Sprintf("step-%d", i)}
			}
			subtasks = append(subtasks, SubtaskSpec{
				ID:         id,
				Title:      proto.RedactPreview(cl, 72),
				Prompt:     cl,
				TargetNode: norm.PreferredNode,
				AgentKind:  defaultAgent,
				DependsOn:  deps,
			})
		}
		return NewRunPlan(norm, subtasks, now)
	}

	domains := detectGoalDomains(norm.Goal)
	if len(domains) >= 2 {
		subtasks := make([]SubtaskSpec, 0, len(domains)+1)
		var implIDs []string
		for _, d := range domains {
			subtasks = append(subtasks, SubtaskSpec{
				ID:         d.id,
				Title:      d.title,
				Prompt:     fmt.Sprintf("%s (scope: %s)", norm.Goal, d.title),
				TargetNode: norm.PreferredNode,
				AgentKind:  defaultAgent,
			})
			implIDs = append(implIDs, d.id)
		}
		subtasks = append(subtasks, SubtaskSpec{
			ID:         "verify",
			Title:      "Integrate & verify changes",
			Prompt:     fmt.Sprintf("Integrate upstream outputs and verify tests/build for goal: %s", norm.Goal),
			TargetNode: norm.PreferredNode,
			AgentKind:  defaultAgent,
			DependsOn:  implIDs,
		})
		return NewRunPlan(norm, subtasks, now)
	}

	return NewRunPlan(norm, []SubtaskSpec{
		{
			ID:         "task-1",
			Title:      proto.RedactPreview(norm.Goal, 72),
			Prompt:     norm.Goal,
			TargetNode: norm.PreferredNode,
			AgentKind:  defaultAgent,
		},
	}, now)
}

type goalDomain struct {
	id       string
	title    string
	keywords []string
}

var knownGoalDomains = []goalDomain{
	{id: "backend", title: "Backend / API changes", keywords: []string{"backend", "server", "api", "daemon", "netd", "database", "sql"}},
	{id: "frontend", title: "Client / UI changes", keywords: []string{"frontend", "ui", "ios", "macos", "swift", "web", "cockpit"}},
	{id: "cli", title: "CLI changes", keywords: []string{"cli", "command line", "subcommand"}},
	{id: "docs", title: "Documentation updates", keywords: []string{"docs", "documentation", "readme", "changelog"}},
}

func detectGoalDomains(goal string) []goalDomain {
	lower := " " + strings.ToLower(goal) + " "
	var matched []goalDomain
	for _, d := range knownGoalDomains {
		for _, kw := range d.keywords {
			if containsWord(lower, kw) {
				matched = append(matched, d)
				break
			}
		}
	}
	return matched
}

func containsWord(haystack, needle string) bool {
	idx := 0
	for {
		pos := strings.Index(haystack[idx:], needle)
		if pos < 0 {
			return false
		}
		start := idx + pos
		end := start + len(needle)
		leftOK := start == 0 || !isWordChar(haystack[start-1])
		rightOK := end >= len(haystack) || !isWordChar(haystack[end])
		if leftOK && rightOK {
			return true
		}
		idx = start + 1
	}
}

func isWordChar(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_'
}

func splitSequentialClauses(goal string) []string {
	var raw []string
	if strings.Contains(goal, ";") {
		raw = strings.Split(goal, ";")
	} else {
		raw = seqClauseSepRegex.Split(goal, -1)
	}
	var out []string
	for _, part := range raw {
		p := strings.TrimSpace(part)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func dedupeStrings(in []string) []string {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, s := range in {
		t := strings.TrimSpace(s)
		if t == "" {
			continue
		}
		if _, ok := seen[t]; ok {
			continue
		}
		seen[t] = struct{}{}
		out = append(out, t)
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func generateRunID() string {
	var b [6]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("run-%d", time.Now().UnixNano())
	}
	return "run-" + hex.EncodeToString(b[:])
}
