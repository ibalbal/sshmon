package dispatch

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	runStoreVersion = 1

	// GateDecisionDomainPrefix domain-separates Ed25519 DecisionGate signatures.
	GateDecisionDomainPrefix = "airtty-gate-v1:"

	DefaultGateTimeoutSec int64 = 30 * 60 // 30 minutes
	MaxGateTimeoutSec     int64 = 24 * 60 * 60

	DefaultMaxRetries    = 3
	MaxRetriesCap        = 5
	DefaultMaxRunMinutes = 45
	MaxRunMinutesCap     = 1440

	MaxRunsInStore      = 200
	MaxNodesPerRun      = 64
	MaxGatesPerRun      = 64
	MaxLineagePerRun    = 128
	MaxGateOptions      = 16
	MaxFilesChanged     = 256
	MaxIdentifierBytes  = 128
	MaxGoalBytes        = 8192
	MaxPromptBytes      = 16384
	MaxStoreFileBytes   = 8 * 1024 * 1024
	maxSummaryRunes     = 400
	maxGateContextRunes = 1024
)

var (
	ErrRunNotFound         = errors.New("dag run not found")
	ErrRunExists           = errors.New("dag run id already exists")
	ErrNodeNotFound        = errors.New("dag node not found")
	ErrNodeExists          = errors.New("dag node id already exists")
	ErrGateNotFound        = errors.New("decision gate not found")
	ErrGateExists          = errors.New("decision gate id already exists")
	ErrGateAlreadyResolved = errors.New("decision gate already resolved")
	ErrGateExpired         = errors.New("decision gate expired")
	ErrRunCanceled         = errors.New("dag run is canceled")
	ErrInvalidDAG          = errors.New("invalid dag specification")
	ErrCycleDetected       = errors.New("dag dependency cycle detected")
	ErrSymlinkForbidden    = errors.New("symlink is forbidden for dispatch store")
	ErrStoreLimitReached   = errors.New("dispatch store limit reached")
	ErrInvalidPath         = errors.New("invalid path")

	safeIDRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)
)

// DAGRunStrategy enumerates supported run orchestration strategies.
type DAGRunStrategy string

const (
	StrategyAutopilot DAGRunStrategy = "autopilot"
	StrategyDAG       DAGRunStrategy = "dag"
	StrategyRace      DAGRunStrategy = "race"
)

// Valid reports whether s is a supported DAGRunStrategy.
func (s DAGRunStrategy) Valid() bool {
	return s == StrategyAutopilot || s == StrategyDAG || s == StrategyRace
}

// DAGNodeStatus enumerates canonical lifecycle states for one DAG node.
type DAGNodeStatus string

const (
	NodePending        DAGNodeStatus = "pending"
	NodeQueued         DAGNodeStatus = "queued"
	NodeRunning        DAGNodeStatus = "running"
	NodeWaitingGate    DAGNodeStatus = "waiting_gate"
	NodePassed         DAGNodeStatus = "passed"
	NodeFailed         DAGNodeStatus = "failed"
	NodeSkipped        DAGNodeStatus = "skipped"
	NodeNeedsAttention DAGNodeStatus = "needs_attention"
)

// Valid reports whether s is a supported DAGNodeStatus.
func (s DAGNodeStatus) Valid() bool {
	switch s {
	case NodePending, NodeQueued, NodeRunning, NodeWaitingGate, NodePassed, NodeFailed, NodeSkipped, NodeNeedsAttention:
		return true
	default:
		return false
	}
}

// DAGRunStatus enumerates canonical lifecycle states for an orchestration run.
type DAGRunStatus string

const (
	RunPending        DAGRunStatus = "pending"
	RunRunning        DAGRunStatus = "running"
	RunWaitingGate    DAGRunStatus = "waiting_gate"
	RunPassed         DAGRunStatus = "passed"
	RunFailed         DAGRunStatus = "failed"
	RunNeedsAttention DAGRunStatus = "needs_attention"
	RunCanceled       DAGRunStatus = "canceled"
)

// DecisionGateStatus enumerates fail-closed human decision gate states.
type DecisionGateStatus string

const (
	GatePending  DecisionGateStatus = "pending"
	GateApproved DecisionGateStatus = "approved"
	GateRejected DecisionGateStatus = "rejected"
	GateExpired  DecisionGateStatus = "expired"
)

// DAGNodeSpec declares one node when creating a DAG run.
type DAGNodeSpec struct {
	ID                string   `json:"id"`
	Title             string   `json:"title,omitempty"`
	Prompt            string   `json:"prompt,omitempty"`
	TargetNode        string   `json:"targetNode,omitempty"`
	AgentKind         string   `json:"agentKind,omitempty"`
	DependsOn         []string `json:"dependsOn,omitempty"`
	WorkspaceID       string   `json:"workspaceId,omitempty"`
	ParentWorkspaceID string   `json:"parentWorkspaceId,omitempty"`
	Branch            string   `json:"branch,omitempty"`
	RequireGPU        bool     `json:"requireGpu,omitempty"`
}

// DAGNodeRecord stores persisted execution state for one node in a cross-machine DAG.
type DAGNodeRecord struct {
	ID                string        `json:"id"`
	Title             string        `json:"title,omitempty"`
	Prompt            string        `json:"prompt,omitempty"`
	TargetNode        string        `json:"targetNode,omitempty"`
	AssignedNode      string        `json:"assignedNode,omitempty"`
	AgentKind         string        `json:"agentKind,omitempty"`
	DependsOn         []string      `json:"dependsOn"`
	Status            DAGNodeStatus `json:"status"`
	WorkspaceID       string        `json:"workspaceId,omitempty"`
	ParentWorkspaceID string        `json:"parentWorkspaceId,omitempty"`
	Branch            string        `json:"branch,omitempty"`
	SummaryRedacted   string        `json:"summaryRedacted,omitempty"`
	DiffStat          string        `json:"diffStat,omitempty"`
	FilesChanged      []string      `json:"filesChanged"`
	Error             string        `json:"error,omitempty"`
	GateID            string        `json:"gateId,omitempty"`
	RequireGPU        bool          `json:"requireGpu,omitempty"`
	Retries           int           `json:"retries,omitempty"`
	StartedAtUnixMs   int64         `json:"startedAtUnixMs,omitempty"`
	FinishedAtUnixMs  int64         `json:"finishedAtUnixMs,omitempty"`
}

// DAGEdge represents a directed dependency edge (from -> to).
type DAGEdge struct {
	From string `json:"from"`
	To   string `json:"to"`
}

// WorktreeLineageEntry captures parent-child Git worktree derivation within a run.
type WorktreeLineageEntry struct {
	WorkspaceID       string `json:"workspaceId"`
	ParentWorkspaceID string `json:"parentWorkspaceId,omitempty"`
	Branch            string `json:"branch,omitempty"`
	NodeID            string `json:"nodeId,omitempty"`
	Label             string `json:"label,omitempty"`
	Depth             int    `json:"depth"`
}

// DecisionGateRecord persists a fail-closed human approval/decision checkpoint.
type DecisionGateRecord struct {
	ID                string             `json:"id"`
	RunID             string             `json:"runId"`
	NodeID            string             `json:"nodeId,omitempty"`
	Question          string             `json:"question"`
	ContextRedacted   string             `json:"contextRedacted,omitempty"`
	Options           []string           `json:"options"`
	Nonce             string             `json:"nonce"`
	Status            DecisionGateStatus `json:"status"`
	SelectedOption    string             `json:"selectedOption,omitempty"`
	Reason            string             `json:"reason,omitempty"`
	TimeoutSec        int64              `json:"timeoutSec"`
	CreatedAtUnixMs   int64              `json:"createdAtUnixMs"`
	ExpiresAtUnixMs   int64              `json:"expiresAtUnixMs"`
	DecidedAtUnixMs   int64              `json:"decidedAtUnixMs,omitempty"`
	ActorDeviceID     string             `json:"actorDeviceId,omitempty"`
	DecisionSignature string             `json:"decisionSignature,omitempty"`
}

// DAGRunRecord stores the complete state of an orchestrated cross-machine DAG run.
type DAGRunRecord struct {
	ID              string                 `json:"id"`
	Goal            string                 `json:"goal"`
	Strategy        DAGRunStrategy         `json:"strategy"`
	Status          DAGRunStatus           `json:"status"`
	PreferredNode   string                 `json:"preferredNode,omitempty"`
	RequireGPU      bool                   `json:"requireGpu,omitempty"`
	MaxRetries      int                    `json:"maxRetries"`
	MaxRunMinutes   int                    `json:"maxRunMinutes"`
	Nodes           []DAGNodeRecord        `json:"nodes"`
	Edges           []DAGEdge              `json:"edges"`
	Lineage         []WorktreeLineageEntry `json:"lineage"`
	Gates           []DecisionGateRecord   `json:"gates"`
	CreatedAtUnixMs int64                  `json:"createdAtUnixMs"`
	UpdatedAtUnixMs int64                  `json:"updatedAtUnixMs"`
}

// CreateRunRequest parameterizes POST /v1/runs.
type CreateRunRequest struct {
	ID            string                 `json:"id,omitempty"`
	Goal          string                 `json:"goal"`
	Strategy      DAGRunStrategy         `json:"strategy"`
	PreferredNode string                 `json:"preferredNode,omitempty"`
	RequireGPU    bool                   `json:"requireGpu,omitempty"`
	MaxRetries    int                    `json:"maxRetries,omitempty"`
	MaxRunMinutes int                    `json:"maxRunMinutes,omitempty"`
	Nodes         []DAGNodeSpec          `json:"nodes"`
	Lineage       []WorktreeLineageEntry `json:"lineage,omitempty"`
}

// DispatchNodeRequest parameterizes POST /v1/runs/dispatch.
type DispatchNodeRequest struct {
	RunID             string   `json:"runId"`
	NodeID            string   `json:"nodeId,omitempty"`
	Title             string   `json:"title,omitempty"`
	TargetNode        string   `json:"targetNode,omitempty"`
	AgentKind         string   `json:"agentKind,omitempty"`
	DependsOn         []string `json:"dependsOn,omitempty"`
	Prompt            string   `json:"prompt,omitempty"`
	ParentWorkspaceID string   `json:"parentWorkspaceId,omitempty"`
	WorkspaceID       string   `json:"workspaceId,omitempty"`
	Branch            string   `json:"branch,omitempty"`
	RequireGPU        bool     `json:"requireGpu,omitempty"`
}

// CompleteNodeRequest parameterizes POST /v1/runs/dispatch/done.
type CompleteNodeRequest struct {
	RunID        string        `json:"runId"`
	NodeID       string        `json:"nodeId"`
	Status       DAGNodeStatus `json:"status"`
	Summary      string        `json:"summary,omitempty"`
	DiffStat     string        `json:"diffStat,omitempty"`
	FilesChanged []string      `json:"filesChanged,omitempty"`
	Error        string        `json:"error,omitempty"`
}

// AskGateRequest parameterizes POST /v1/gates/ask.
type AskGateRequest struct {
	ID              string   `json:"id,omitempty"`
	RunID           string   `json:"runId"`
	NodeID          string   `json:"nodeId,omitempty"`
	Question        string   `json:"question"`
	ContextRedacted string   `json:"contextRedacted,omitempty"`
	Options         []string `json:"options,omitempty"`
	TimeoutSec      int64    `json:"timeoutSec,omitempty"`
}

// ResolveGateRequest parameterizes POST /v1/gates/resolve.
type ResolveGateRequest struct {
	GateID            string `json:"gateId"`
	Allow             bool   `json:"allow"`
	SelectedOption    string `json:"selectedOption,omitempty"`
	Reason            string `json:"reason,omitempty"`
	ActorDeviceID     string `json:"actorDeviceId,omitempty"`
	DecidedAtUnixMs   int64  `json:"decidedAtUnixMs,omitempty"`
	DecisionSignature string `json:"decisionSignature,omitempty"`
}

// IsForbiddenSigningControlRune reports whether r is a C0, DEL, C1, or Unicode line separator control rune.
func IsForbiddenSigningControlRune(r rune) bool {
	return r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) || r == '\u2028' || r == '\u2029'
}

// HasForbiddenControlRunes reports whether s is invalid UTF-8 or contains any C0/DEL/C1/U+2028/U+2029 rune.
func HasForbiddenControlRunes(s string) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if IsForbiddenSigningControlRune(r) {
			return true
		}
	}
	return false
}

// BuildGateDecisionSigningMessage validates framing safety (rejecting empty/whitespace-padded id or nonce,
// non-positive tsMs, and any C0/DEL/C1/U+2028/U+2029 control rune in id/option/nonce) and returns the canonical
// Ed25519 signing payload: "airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>".
func BuildGateDecisionSigningMessage(id string, allow bool, option, nonce string, tsMs int64) (string, error) {
	if id == "" || strings.TrimSpace(id) != id {
		return "", fmt.Errorf("%w: gate id must be non-empty without leading or trailing whitespace", ErrInvalidDAG)
	}
	if nonce == "" || strings.TrimSpace(nonce) != nonce {
		return "", fmt.Errorf("%w: gate nonce must be non-empty without leading or trailing whitespace", ErrInvalidDAG)
	}
	if tsMs <= 0 {
		return "", fmt.Errorf("%w: decidedAtUnixMs must be positive", ErrInvalidDAG)
	}
	if HasForbiddenControlRunes(id) || HasForbiddenControlRunes(option) || HasForbiddenControlRunes(nonce) {
		return "", fmt.Errorf("%w: gate signing fields must not contain control or line-separator characters", ErrInvalidDAG)
	}
	return GateDecisionSigningMessage(id, allow, option, nonce, tsMs), nil
}

// GateDecisionSigningMessage returns the canonical Ed25519 signing payload shared byte-for-byte
// with SSHMonKit and mesh/server:
// "airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>".
func GateDecisionSigningMessage(id string, allow bool, option, nonce string, tsMs int64) string {
	allowStr := "false"
	if allow {
		allowStr = "true"
	}
	return GateDecisionDomainPrefix + "\n" +
		id + "\n" +
		allowStr + "\n" +
		option + "\n" +
		nonce + "\n" +
		strconv.FormatInt(tsMs, 10)
}

// ValidateAndTopoSort validates DAG node IDs, dependency references, and acyclicity using
// deterministic Kahn topological sorting, returning layered execution waves and canonical edges.
func ValidateAndTopoSort(nodes []DAGNodeRecord) ([][]string, []DAGEdge, error) {
	if len(nodes) > MaxNodesPerRun {
		return nil, nil, fmt.Errorf("%w: node count %d exceeds limit %d", ErrInvalidDAG, len(nodes), MaxNodesPerRun)
	}
	if len(nodes) == 0 {
		return [][]string{}, []DAGEdge{}, nil
	}

	seen := make(map[string]struct{}, len(nodes))
	inDegree := make(map[string]int, len(nodes))
	adj := make(map[string][]string, len(nodes))
	edges := make([]DAGEdge, 0, len(nodes))

	for _, n := range nodes {
		if _, err := validateSafeID(n.ID, "node.id", true); err != nil {
			return nil, nil, err
		}
		if _, dup := seen[n.ID]; dup {
			return nil, nil, fmt.Errorf("%w: duplicate node id %q", ErrInvalidDAG, n.ID)
		}
		seen[n.ID] = struct{}{}
		inDegree[n.ID] = 0
	}

	for _, n := range nodes {
		depSeen := make(map[string]struct{}, len(n.DependsOn))
		for _, dep := range n.DependsOn {
			if dep == n.ID {
				return nil, nil, fmt.Errorf("%w: node %q depends on itself", ErrCycleDetected, n.ID)
			}
			if _, ok := seen[dep]; !ok {
				return nil, nil, fmt.Errorf("%w: node %q references missing dependency %q", ErrInvalidDAG, n.ID, dep)
			}
			if _, dup := depSeen[dep]; dup {
				continue
			}
			depSeen[dep] = struct{}{}
			adj[dep] = append(adj[dep], n.ID)
			inDegree[n.ID]++
			edges = append(edges, DAGEdge{From: dep, To: n.ID})
		}
	}

	sort.Slice(edges, func(i, j int) bool {
		if edges[i].From != edges[j].From {
			return edges[i].From < edges[j].From
		}
		return edges[i].To < edges[j].To
	})

	ready := make([]string, 0, len(nodes))
	for id, deg := range inDegree {
		if deg == 0 {
			ready = append(ready, id)
		}
	}
	sort.Strings(ready)

	waves := make([][]string, 0, len(nodes))
	visited := 0
	for len(ready) > 0 {
		wave := append([]string(nil), ready...)
		waves = append(waves, wave)
		nextReady := make([]string, 0)
		for _, id := range wave {
			visited++
			children := adj[id]
			sort.Strings(children)
			for _, child := range children {
				inDegree[child]--
				if inDegree[child] == 0 {
					nextReady = append(nextReady, child)
				}
			}
		}
		sort.Strings(nextReady)
		ready = nextReady
	}

	if visited != len(nodes) {
		return nil, nil, fmt.Errorf("%w: %d of %d nodes unreachable due to cycle", ErrCycleDetected, len(nodes)-visited, len(nodes))
	}
	return waves, edges, nil
}

type runStoreFile struct {
	Version int            `json:"version"`
	Runs    []DAGRunRecord `json:"runs"`
}

// RunStore persists DAGRunRecord and DecisionGateRecord state atomically (0600 temp+Sync+Rename)
// inside a verified non-symlink parent directory using O_NOFOLLOW reads.
type RunStore struct {
	mu   sync.Mutex
	path string
	now  func() time.Time
}

// NewRunStore creates a RunStore backed by filePath.
func NewRunStore(filePath string) *RunStore {
	return &RunStore{
		path: strings.TrimSpace(filePath),
		now:  func() time.Time { return time.Now().UTC() },
	}
}

// SetClockForTest overrides the store's clock (passing nil restores time.Now().UTC()).
func (s *RunStore) SetClockForTest(fn func() time.Time) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if fn != nil {
		s.now = fn
	} else {
		s.now = func() time.Time { return time.Now().UTC() }
	}
	s.mu.Unlock()
}

// Path returns the backing store path.
func (s *RunStore) Path() string {
	if s == nil {
		return ""
	}
	return s.path
}

// ListRuns returns all stored DAG runs ordered newest-first, failing closed any expired pending gates.
func (s *RunStore) ListRuns() ([]DAGRunRecord, error) {
	if s == nil || s.path == "" {
		return nil, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return nil, err
	}
	nowMs := s.now().UTC().UnixMilli()
	dirty := false
	for i := range doc.Runs {
		if expireRunGates(&doc.Runs[i], nowMs) {
			dirty = true
		}
	}
	if dirty {
		if err := s.saveLocked(doc); err != nil {
			return nil, err
		}
	}
	out := make([]DAGRunRecord, len(doc.Runs))
	for i := range doc.Runs {
		out[i] = cloneRun(doc.Runs[i])
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAtUnixMs != out[j].CreatedAtUnixMs {
			return out[i].CreatedAtUnixMs > out[j].CreatedAtUnixMs
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

// GetRun returns one run by ID, failing closed any expired pending gates.
func (s *RunStore) GetRun(runID string) (DAGRunRecord, error) {
	if s == nil || s.path == "" {
		return DAGRunRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	cleanID, err := validateSafeID(runID, "runId", true)
	if err != nil {
		return DAGRunRecord{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DAGRunRecord{}, err
	}
	idx := findRunIndex(doc.Runs, cleanID)
	if idx < 0 {
		return DAGRunRecord{}, ErrRunNotFound
	}
	if expireRunGates(&doc.Runs[idx], s.now().UTC().UnixMilli()) {
		if err := s.saveLocked(doc); err != nil {
			return DAGRunRecord{}, err
		}
	}
	return cloneRun(doc.Runs[idx]), nil
}

// CreateRun validates, topo-checks, and atomically persists a new DAGRunRecord.
func (s *RunStore) CreateRun(req CreateRunRequest) (DAGRunRecord, error) {
	if s == nil || s.path == "" {
		return DAGRunRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	runID, err := validateSafeID(req.ID, "id", false)
	if err != nil {
		return DAGRunRecord{}, err
	}
	if runID == "" {
		runID = newRandomID("run")
	}
	goal, err := validateBodyText(req.Goal, "goal", MaxGoalBytes, true)
	if err != nil {
		return DAGRunRecord{}, err
	}
	strategy := req.Strategy
	if strategy == "" {
		strategy = StrategyDAG
	}
	if !strategy.Valid() {
		return DAGRunRecord{}, fmt.Errorf("%w: unsupported strategy %q", ErrInvalidDAG, req.Strategy)
	}
	preferredNode, err := validateSafeID(req.PreferredNode, "preferredNode", false)
	if err != nil {
		return DAGRunRecord{}, err
	}
	maxRetries := req.MaxRetries
	if maxRetries < 0 || maxRetries > MaxRetriesCap {
		return DAGRunRecord{}, fmt.Errorf("%w: maxRetries must be between 0 and %d", ErrInvalidDAG, MaxRetriesCap)
	}
	if maxRetries == 0 {
		maxRetries = DefaultMaxRetries
	}
	maxRunMinutes := req.MaxRunMinutes
	if maxRunMinutes < 0 || maxRunMinutes > MaxRunMinutesCap {
		return DAGRunRecord{}, fmt.Errorf("%w: maxRunMinutes must be between 0 and %d", ErrInvalidDAG, MaxRunMinutesCap)
	}
	if maxRunMinutes == 0 {
		maxRunMinutes = DefaultMaxRunMinutes
	}
	if len(req.Nodes) > MaxNodesPerRun {
		return DAGRunRecord{}, fmt.Errorf("%w: nodes exceed limit %d", ErrInvalidDAG, MaxNodesPerRun)
	}
	if len(req.Lineage) > MaxLineagePerRun {
		return DAGRunRecord{}, fmt.Errorf("%w: lineage exceeds limit %d", ErrInvalidDAG, MaxLineagePerRun)
	}

	nodes := make([]DAGNodeRecord, 0, len(req.Nodes))
	for _, spec := range req.Nodes {
		rec, nerr := buildNodeRecord(spec, preferredNode, req.RequireGPU)
		if nerr != nil {
			return DAGRunRecord{}, nerr
		}
		nodes = append(nodes, rec)
	}
	_, edges, err := ValidateAndTopoSort(nodes)
	if err != nil {
		return DAGRunRecord{}, err
	}
	// Mark root nodes (zero dependencies) as queued immediately for wave 0 execution.
	for i := range nodes {
		if len(nodes[i].DependsOn) == 0 {
			nodes[i].Status = NodeQueued
		}
	}

	lineage, err := sanitizeLineage(req.Lineage)
	if err != nil {
		return DAGRunRecord{}, err
	}
	for _, n := range nodes {
		if n.WorkspaceID != "" {
			lineage = upsertLineageEntry(lineage, WorktreeLineageEntry{
				WorkspaceID:       n.WorkspaceID,
				ParentWorkspaceID: n.ParentWorkspaceID,
				Branch:            n.Branch,
				NodeID:            n.ID,
				Label:             n.Title,
			})
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DAGRunRecord{}, err
	}
	if findRunIndex(doc.Runs, runID) >= 0 {
		return DAGRunRecord{}, fmt.Errorf("%w: %s", ErrRunExists, runID)
	}
	if len(doc.Runs) >= MaxRunsInStore {
		return DAGRunRecord{}, fmt.Errorf("%w: max %d runs reached", ErrStoreLimitReached, MaxRunsInStore)
	}

	nowMs := s.now().UTC().UnixMilli()
	run := DAGRunRecord{
		ID:              runID,
		Goal:            proto.RedactPreview(goal, maxSummaryRunes),
		Strategy:        strategy,
		Status:          RunPending,
		PreferredNode:   preferredNode,
		RequireGPU:      req.RequireGPU,
		MaxRetries:      maxRetries,
		MaxRunMinutes:   maxRunMinutes,
		Nodes:           nodes,
		Edges:           edges,
		Lineage:         lineage,
		Gates:           []DecisionGateRecord{},
		CreatedAtUnixMs: nowMs,
		UpdatedAtUnixMs: nowMs,
	}
	if len(run.Nodes) > 0 {
		run.Status = RunPending
	}
	doc.Runs = append(doc.Runs, run)
	if err := s.saveLocked(doc); err != nil {
		return DAGRunRecord{}, err
	}
	return cloneRun(run), nil
}

// CancelRun transitions a run to canceled and marks any unfinished nodes skipped and pending gates expired.
func (s *RunStore) CancelRun(runID string) (DAGRunRecord, error) {
	if s == nil || s.path == "" {
		return DAGRunRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	cleanID, err := validateSafeID(runID, "runId", true)
	if err != nil {
		return DAGRunRecord{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DAGRunRecord{}, err
	}
	idx := findRunIndex(doc.Runs, cleanID)
	if idx < 0 {
		return DAGRunRecord{}, ErrRunNotFound
	}
	nowMs := s.now().UTC().UnixMilli()
	run := &doc.Runs[idx]
	run.Status = RunCanceled
	run.UpdatedAtUnixMs = nowMs
	for i := range run.Nodes {
		switch run.Nodes[i].Status {
		case NodePending, NodeQueued, NodeRunning, NodeWaitingGate:
			run.Nodes[i].Status = NodeSkipped
			run.Nodes[i].FinishedAtUnixMs = nowMs
		}
	}
	for i := range run.Gates {
		if run.Gates[i].Status == GatePending {
			run.Gates[i].Status = GateExpired
			run.Gates[i].Reason = "run canceled"
			run.Gates[i].DecidedAtUnixMs = nowMs
		}
	}
	if err := s.saveLocked(doc); err != nil {
		return DAGRunRecord{}, err
	}
	return cloneRun(*run), nil
}

// DispatchNode either starts/updates an existing node or appends a new node into runId,
// verifying DAG acyclicity and recording any parent-child worktree lineage.
func (s *RunStore) DispatchNode(req DispatchNodeRequest) (DAGRunRecord, DAGNodeRecord, error) {
	if s == nil || s.path == "" {
		return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	runID, err := validateSafeID(req.RunID, "runId", true)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	nodeID, err := validateSafeID(req.NodeID, "nodeId", false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	targetNode, err := validateSafeID(req.TargetNode, "targetNode", false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	agentKind, err := validateSafeID(req.AgentKind, "agentKind", false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	wsID, err := validateSafeID(req.WorkspaceID, "workspaceId", false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	parentWSID, err := validateSafeID(req.ParentWorkspaceID, "parentWorkspaceId", false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	branch, err := validateOptionalBranchLabel(req.Branch)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	prompt, err := validateBodyText(req.Prompt, "prompt", MaxPromptBytes, false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	title, err := validateBodyText(req.Title, "title", 256, false)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	deps, err := sanitizeIDList(req.DependsOn, "dependsOn")
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	rIdx := findRunIndex(doc.Runs, runID)
	if rIdx < 0 {
		return DAGRunRecord{}, DAGNodeRecord{}, ErrRunNotFound
	}
	run := &doc.Runs[rIdx]
	nowMs := s.now().UTC().UnixMilli()
	expireRunGates(run, nowMs)
	if run.Status == RunCanceled {
		return DAGRunRecord{}, DAGNodeRecord{}, ErrRunCanceled
	}

	nIdx := -1
	if nodeID != "" {
		nIdx = findNodeIndex(run.Nodes, nodeID)
	}
	var updatedNode DAGNodeRecord
	if nIdx >= 0 {
		cand := cloneNode(run.Nodes[nIdx])
		if targetNode != "" {
			cand.TargetNode = targetNode
			cand.AssignedNode = targetNode
		} else if cand.AssignedNode == "" {
			cand.AssignedNode = cand.TargetNode
		}
		if agentKind != "" {
			cand.AgentKind = agentKind
		}
		if prompt != "" {
			cand.Prompt = proto.RedactPreview(prompt, maxSummaryRunes)
		}
		if title != "" {
			cand.Title = proto.RedactPreview(title, 160)
		}
		if req.DependsOn != nil {
			cand.DependsOn = deps
		}
		if wsID != "" {
			cand.WorkspaceID = wsID
		}
		if parentWSID != "" {
			cand.ParentWorkspaceID = parentWSID
		}
		if branch != "" {
			cand.Branch = branch
		}
		if req.RequireGPU {
			cand.RequireGPU = true
		}

		testNodes := make([]DAGNodeRecord, len(run.Nodes))
		copy(testNodes, run.Nodes)
		testNodes[nIdx] = cand
		_, edges, verr := ValidateAndTopoSort(testNodes)
		if verr != nil {
			return DAGRunRecord{}, DAGNodeRecord{}, verr
		}

		if allDepsPassed(testNodes, cand.DependsOn) {
			cand.Status = NodeRunning
			if cand.StartedAtUnixMs == 0 {
				cand.StartedAtUnixMs = nowMs
			}
		} else {
			cand.Status = NodePending
		}
		run.Nodes[nIdx] = cand
		run.Edges = edges
		updatedNode = cand
	} else {
		if len(run.Nodes) >= MaxNodesPerRun {
			return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: max %d nodes per run", ErrInvalidDAG, MaxNodesPerRun)
		}
		if nodeID == "" {
			nodeID = newRandomID("node")
		}
		if targetNode == "" {
			targetNode = run.PreferredNode
			if targetNode == "" {
				targetNode = "auto"
			}
		}
		cand := DAGNodeRecord{
			ID:                nodeID,
			Title:             proto.RedactPreview(title, 160),
			Prompt:            proto.RedactPreview(prompt, maxSummaryRunes),
			TargetNode:        targetNode,
			AssignedNode:      targetNode,
			AgentKind:         agentKind,
			DependsOn:         deps,
			Status:            NodePending,
			WorkspaceID:       wsID,
			ParentWorkspaceID: parentWSID,
			Branch:            branch,
			FilesChanged:      []string{},
			RequireGPU:        req.RequireGPU || run.RequireGPU,
		}
		testNodes := append(append([]DAGNodeRecord(nil), run.Nodes...), cand)
		_, edges, verr := ValidateAndTopoSort(testNodes)
		if verr != nil {
			return DAGRunRecord{}, DAGNodeRecord{}, verr
		}
		if allDepsPassed(testNodes, cand.DependsOn) {
			cand.Status = NodeRunning
			cand.StartedAtUnixMs = nowMs
		}
		run.Nodes = append(run.Nodes, cand)
		run.Edges = edges
		updatedNode = cand
	}

	if updatedNode.WorkspaceID != "" {
		run.Lineage = upsertLineageEntry(run.Lineage, WorktreeLineageEntry{
			WorkspaceID:       updatedNode.WorkspaceID,
			ParentWorkspaceID: updatedNode.ParentWorkspaceID,
			Branch:            updatedNode.Branch,
			NodeID:            updatedNode.ID,
			Label:             updatedNode.Title,
		})
	}
	recomputeRunStatus(run)
	run.UpdatedAtUnixMs = nowMs
	if err := s.saveLocked(doc); err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	return cloneRun(*run), cloneNode(updatedNode), nil
}

// CompleteNode records a terminal node outcome (passed|failed|needs_attention), promotes
// newly unblocked downstream nodes to queued, handles race-winner skipping, and updates run status.
func (s *RunStore) CompleteNode(req CompleteNodeRequest) (DAGRunRecord, DAGNodeRecord, error) {
	if s == nil || s.path == "" {
		return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	runID, err := validateSafeID(req.RunID, "runId", true)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	nodeID, err := validateSafeID(req.NodeID, "nodeId", true)
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	switch req.Status {
	case NodePassed, NodeFailed, NodeNeedsAttention:
	default:
		return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: status must be passed, failed, or needs_attention", ErrInvalidDAG)
	}
	if len(req.FilesChanged) > MaxFilesChanged {
		return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: filesChanged exceeds limit %d", ErrInvalidDAG, MaxFilesChanged)
	}
	files := make([]string, 0, len(req.FilesChanged))
	for _, f := range req.FilesChanged {
		tf := strings.TrimSpace(f)
		if tf == "" {
			continue
		}
		if hasControlChars(tf) || !utf8.ValidString(tf) || len(tf) > 512 {
			return DAGRunRecord{}, DAGNodeRecord{}, fmt.Errorf("%w: invalid filesChanged entry", ErrInvalidDAG)
		}
		files = append(files, tf)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	rIdx := findRunIndex(doc.Runs, runID)
	if rIdx < 0 {
		return DAGRunRecord{}, DAGNodeRecord{}, ErrRunNotFound
	}
	run := &doc.Runs[rIdx]
	nowMs := s.now().UTC().UnixMilli()
	expireRunGates(run, nowMs)
	if run.Status == RunCanceled {
		return DAGRunRecord{}, DAGNodeRecord{}, ErrRunCanceled
	}
	nIdx := findNodeIndex(run.Nodes, nodeID)
	if nIdx < 0 {
		return DAGRunRecord{}, DAGNodeRecord{}, ErrNodeNotFound
	}

	node := &run.Nodes[nIdx]
	node.Status = req.Status
	if node.StartedAtUnixMs == 0 {
		node.StartedAtUnixMs = nowMs
	}
	node.FinishedAtUnixMs = nowMs
	node.SummaryRedacted = proto.RedactPreview(req.Summary, maxSummaryRunes)
	node.DiffStat = proto.RedactPreview(req.DiffStat, 256)
	node.FilesChanged = files
	node.Error = proto.RedactPreview(req.Error, maxSummaryRunes)

	if req.Status == NodePassed {
		if run.Strategy == StrategyRace {
			for i := range run.Nodes {
				if i == nIdx {
					continue
				}
				if run.Nodes[i].Status == NodePending || run.Nodes[i].Status == NodeQueued {
					run.Nodes[i].Status = NodeSkipped
					run.Nodes[i].FinishedAtUnixMs = nowMs
				}
			}
		} else {
			for i := range run.Nodes {
				if run.Nodes[i].Status == NodePending && allDepsPassed(run.Nodes, run.Nodes[i].DependsOn) {
					run.Nodes[i].Status = NodeQueued
				}
			}
		}
	}

	outNode := cloneNode(*node)
	recomputeRunStatus(run)
	run.UpdatedAtUnixMs = nowMs
	if err := s.saveLocked(doc); err != nil {
		return DAGRunRecord{}, DAGNodeRecord{}, err
	}
	return cloneRun(*run), outNode, nil
}

// AskGate opens a new fail-closed DecisionGate (default TTL 30m) linked to runId (and optional nodeId).
func (s *RunStore) AskGate(req AskGateRequest) (DecisionGateRecord, error) {
	if s == nil || s.path == "" {
		return DecisionGateRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	runID, err := validateSafeID(req.RunID, "runId", true)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	nodeID, err := validateSafeID(req.NodeID, "nodeId", false)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	gateID, err := validateSafeID(req.ID, "id", false)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	if gateID == "" {
		gateID = newRandomID("gate")
	}
	question, err := validateBodyText(req.Question, "question", 2048, true)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	if len(req.Options) > MaxGateOptions {
		return DecisionGateRecord{}, fmt.Errorf("%w: options exceed limit %d", ErrInvalidDAG, MaxGateOptions)
	}
	opts := make([]string, 0, len(req.Options))
	for _, opt := range req.Options {
		cleanOpt, oerr := validateBodyText(opt, "option", 128, false)
		if oerr != nil {
			return DecisionGateRecord{}, oerr
		}
		if cleanOpt != "" {
			opts = append(opts, proto.RedactPreview(cleanOpt, 128))
		}
	}
	timeoutSec := req.TimeoutSec
	if timeoutSec < 0 || timeoutSec > MaxGateTimeoutSec {
		return DecisionGateRecord{}, fmt.Errorf("%w: timeoutSec must be between 0 and %d", ErrInvalidDAG, MaxGateTimeoutSec)
	}
	if timeoutSec == 0 {
		timeoutSec = DefaultGateTimeoutSec
	}
	nonce, err := newRandomNonce()
	if err != nil {
		return DecisionGateRecord{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DecisionGateRecord{}, err
	}
	for i := range doc.Runs {
		if findGateIndex(doc.Runs[i].Gates, gateID) >= 0 {
			return DecisionGateRecord{}, fmt.Errorf("%w: %s", ErrGateExists, gateID)
		}
	}
	rIdx := findRunIndex(doc.Runs, runID)
	if rIdx < 0 {
		return DecisionGateRecord{}, ErrRunNotFound
	}
	run := &doc.Runs[rIdx]
	nowMs := s.now().UTC().UnixMilli()
	expireRunGates(run, nowMs)
	if run.Status == RunCanceled {
		return DecisionGateRecord{}, ErrRunCanceled
	}
	if len(run.Gates) >= MaxGatesPerRun {
		return DecisionGateRecord{}, fmt.Errorf("%w: max %d gates per run", ErrStoreLimitReached, MaxGatesPerRun)
	}
	if nodeID != "" {
		nIdx := findNodeIndex(run.Nodes, nodeID)
		if nIdx < 0 {
			return DecisionGateRecord{}, ErrNodeNotFound
		}
		run.Nodes[nIdx].Status = NodeWaitingGate
		run.Nodes[nIdx].GateID = gateID
	}

	gate := DecisionGateRecord{
		ID:              gateID,
		RunID:           runID,
		NodeID:          nodeID,
		Question:        proto.RedactPreview(question, maxSummaryRunes),
		ContextRedacted: proto.RedactPreview(req.ContextRedacted, maxGateContextRunes),
		Options:         opts,
		Nonce:           nonce,
		Status:          GatePending,
		TimeoutSec:      timeoutSec,
		CreatedAtUnixMs: nowMs,
		ExpiresAtUnixMs: nowMs + timeoutSec*1000,
	}
	run.Gates = append(run.Gates, gate)
	recomputeRunStatus(run)
	run.UpdatedAtUnixMs = nowMs
	if err := s.saveLocked(doc); err != nil {
		return DecisionGateRecord{}, err
	}
	return cloneGate(gate), nil
}

// ResolveGate performs an atomic mutex CAS resolving a pending DecisionGate.
// Returns ErrGateExpired (410) when past expiresAtUnixMs (persisting status=expired),
// and ErrGateAlreadyResolved (409) when already approved or rejected.
func (s *RunStore) ResolveGate(req ResolveGateRequest) (DecisionGateRecord, error) {
	if s == nil || s.path == "" {
		return DecisionGateRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	gateID, err := validateSafeID(req.GateID, "gateId", true)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	selectedOpt := req.SelectedOption
	if HasForbiddenControlRunes(selectedOpt) || utf8.RuneCountInString(selectedOpt) > 128 || len(selectedOpt) > 256 {
		return DecisionGateRecord{}, fmt.Errorf("%w: invalid selectedOption (max 128 runes, no control chars)", ErrInvalidDAG)
	}
	decisionSig := strings.TrimSpace(req.DecisionSignature)
	if len(decisionSig) > 512 || HasForbiddenControlRunes(decisionSig) {
		return DecisionGateRecord{}, fmt.Errorf("%w: invalid decisionSignature", ErrInvalidDAG)
	}
	actorID, err := validateSafeID(req.ActorDeviceID, "actorDeviceId", false)
	if err != nil {
		return DecisionGateRecord{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DecisionGateRecord{}, err
	}
	rIdx, gIdx := -1, -1
	for i := range doc.Runs {
		if j := findGateIndex(doc.Runs[i].Gates, gateID); j >= 0 {
			rIdx, gIdx = i, j
			break
		}
	}
	if rIdx < 0 {
		return DecisionGateRecord{}, ErrGateNotFound
	}

	run := &doc.Runs[rIdx]
	gate := &run.Gates[gIdx]
	nowMs := s.now().UTC().UnixMilli()

	if gate.Status == GateExpired || (gate.Status == GatePending && nowMs >= gate.ExpiresAtUnixMs) {
		if gate.Status == GatePending {
			gate.Status = GateExpired
			if gate.NodeID != "" {
				if nIdx := findNodeIndex(run.Nodes, gate.NodeID); nIdx >= 0 && run.Nodes[nIdx].Status == NodeWaitingGate {
					run.Nodes[nIdx].Status = NodeNeedsAttention
					run.Nodes[nIdx].Error = "decision gate expired"
				}
			}
			recomputeRunStatus(run)
			run.UpdatedAtUnixMs = nowMs
			if serr := s.saveLocked(doc); serr != nil {
				return DecisionGateRecord{}, serr
			}
		}
		return cloneGate(*gate), ErrGateExpired
	}
	if gate.Status != GatePending {
		return cloneGate(*gate), ErrGateAlreadyResolved
	}

	decidedAt := req.DecidedAtUnixMs
	if decidedAt <= 0 {
		decidedAt = nowMs
	} else if decidedAt >= gate.ExpiresAtUnixMs {
		return DecisionGateRecord{}, fmt.Errorf("%w: decidedAtUnixMs cannot be at or after gate expiration", ErrInvalidDAG)
	}
	if req.Allow {
		gate.Status = GateApproved
	} else {
		gate.Status = GateRejected
	}
	gate.SelectedOption = selectedOpt
	gate.Reason = proto.RedactPreview(req.Reason, maxSummaryRunes)
	gate.ActorDeviceID = actorID
	gate.DecidedAtUnixMs = decidedAt
	gate.DecisionSignature = decisionSig

	if gate.NodeID != "" {
		if nIdx := findNodeIndex(run.Nodes, gate.NodeID); nIdx >= 0 && run.Nodes[nIdx].Status == NodeWaitingGate {
			if req.Allow {
				run.Nodes[nIdx].Status = NodeRunning
				if run.Nodes[nIdx].StartedAtUnixMs == 0 {
					run.Nodes[nIdx].StartedAtUnixMs = nowMs
				}
			} else {
				run.Nodes[nIdx].Status = NodeFailed
				run.Nodes[nIdx].FinishedAtUnixMs = nowMs
				if gate.Reason != "" {
					run.Nodes[nIdx].Error = gate.Reason
				} else {
					run.Nodes[nIdx].Error = "decision gate rejected"
				}
			}
		}
	}

	out := cloneGate(*gate)
	recomputeRunStatus(run)
	run.UpdatedAtUnixMs = nowMs
	if err := s.saveLocked(doc); err != nil {
		return DecisionGateRecord{}, err
	}
	return out, nil
}

// GetGate fetches a single gate by ID across all runs.
func (s *RunStore) GetGate(gateID string) (DecisionGateRecord, error) {
	if s == nil || s.path == "" {
		return DecisionGateRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidPath)
	}
	cleanID, err := validateSafeID(gateID, "gateId", true)
	if err != nil {
		return DecisionGateRecord{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return DecisionGateRecord{}, err
	}
	nowMs := s.now().UTC().UnixMilli()
	for i := range doc.Runs {
		if j := findGateIndex(doc.Runs[i].Gates, cleanID); j >= 0 {
			if expireRunGates(&doc.Runs[i], nowMs) {
				if serr := s.saveLocked(doc); serr != nil {
					return DecisionGateRecord{}, serr
				}
			}
			return cloneGate(doc.Runs[i].Gates[j]), nil
		}
	}
	return DecisionGateRecord{}, ErrGateNotFound
}

func buildNodeRecord(spec DAGNodeSpec, preferredNode string, runRequireGPU bool) (DAGNodeRecord, error) {
	id, err := validateSafeID(spec.ID, "node.id", true)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	title, err := validateBodyText(spec.Title, "node.title", 256, false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	prompt, err := validateBodyText(spec.Prompt, "node.prompt", MaxPromptBytes, false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	targetNode, err := validateSafeID(spec.TargetNode, "node.targetNode", false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	if targetNode == "" {
		targetNode = preferredNode
		if targetNode == "" {
			targetNode = "auto"
		}
	}
	agentKind, err := validateSafeID(spec.AgentKind, "node.agentKind", false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	wsID, err := validateSafeID(spec.WorkspaceID, "node.workspaceId", false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	parentWSID, err := validateSafeID(spec.ParentWorkspaceID, "node.parentWorkspaceId", false)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	branch, err := validateOptionalBranchLabel(spec.Branch)
	if err != nil {
		return DAGNodeRecord{}, err
	}
	deps, err := sanitizeIDList(spec.DependsOn, "node.dependsOn")
	if err != nil {
		return DAGNodeRecord{}, err
	}
	return DAGNodeRecord{
		ID:                id,
		Title:             proto.RedactPreview(title, 160),
		Prompt:            proto.RedactPreview(prompt, maxSummaryRunes),
		TargetNode:        targetNode,
		AssignedNode:      targetNode,
		AgentKind:         agentKind,
		DependsOn:         deps,
		Status:            NodePending,
		WorkspaceID:       wsID,
		ParentWorkspaceID: parentWSID,
		Branch:            branch,
		FilesChanged:      []string{},
		RequireGPU:        spec.RequireGPU || runRequireGPU,
	}, nil
}

func sanitizeLineage(in []WorktreeLineageEntry) ([]WorktreeLineageEntry, error) {
	out := make([]WorktreeLineageEntry, 0, len(in))
	for _, e := range in {
		wsID, err := validateSafeID(e.WorkspaceID, "lineage.workspaceId", true)
		if err != nil {
			return nil, err
		}
		parentID, err := validateSafeID(e.ParentWorkspaceID, "lineage.parentWorkspaceId", false)
		if err != nil {
			return nil, err
		}
		nodeID, err := validateSafeID(e.NodeID, "lineage.nodeId", false)
		if err != nil {
			return nil, err
		}
		branch, err := validateOptionalBranchLabel(e.Branch)
		if err != nil {
			return nil, err
		}
		depth := e.Depth
		if depth < 0 {
			depth = 0
		}
		out = upsertLineageEntry(out, WorktreeLineageEntry{
			WorkspaceID:       wsID,
			ParentWorkspaceID: parentID,
			Branch:            branch,
			NodeID:            nodeID,
			Label:             proto.RedactPreview(e.Label, 128),
			Depth:             depth,
		})
	}
	return out, nil
}

func upsertLineageEntry(list []WorktreeLineageEntry, entry WorktreeLineageEntry) []WorktreeLineageEntry {
	if entry.WorkspaceID == "" {
		return list
	}
	if entry.Depth == 0 && entry.ParentWorkspaceID != "" {
		for _, ex := range list {
			if ex.WorkspaceID == entry.ParentWorkspaceID {
				entry.Depth = ex.Depth + 1
				break
			}
		}
		if entry.Depth == 0 {
			entry.Depth = 1
		}
	}
	for i := range list {
		if list[i].WorkspaceID == entry.WorkspaceID {
			if entry.ParentWorkspaceID != "" {
				list[i].ParentWorkspaceID = entry.ParentWorkspaceID
			}
			if entry.Branch != "" {
				list[i].Branch = entry.Branch
			}
			if entry.NodeID != "" {
				list[i].NodeID = entry.NodeID
			}
			if entry.Label != "" {
				list[i].Label = entry.Label
			}
			if entry.Depth > list[i].Depth {
				list[i].Depth = entry.Depth
			}
			return list
		}
	}
	if len(list) >= MaxLineagePerRun {
		return list
	}
	return append(list, entry)
}

func expireRunGates(run *DAGRunRecord, nowMs int64) bool {
	changed := false
	for i := range run.Gates {
		if run.Gates[i].Status == GatePending && nowMs >= run.Gates[i].ExpiresAtUnixMs {
			run.Gates[i].Status = GateExpired
			changed = true
			if run.Gates[i].NodeID != "" {
				if nIdx := findNodeIndex(run.Nodes, run.Gates[i].NodeID); nIdx >= 0 && run.Nodes[nIdx].Status == NodeWaitingGate {
					run.Nodes[nIdx].Status = NodeNeedsAttention
					run.Nodes[nIdx].Error = "decision gate expired"
				}
			}
		}
	}
	if changed {
		recomputeRunStatus(run)
		run.UpdatedAtUnixMs = nowMs
	}
	return changed
}

func recomputeRunStatus(run *DAGRunRecord) {
	if run.Status == RunCanceled {
		return
	}
	hasPendingGate := false
	for _, g := range run.Gates {
		if g.Status == GatePending {
			hasPendingGate = true
			break
		}
	}
	if len(run.Nodes) == 0 {
		if hasPendingGate {
			run.Status = RunWaitingGate
		} else {
			run.Status = RunPending
		}
		return
	}

	var hasWaiting, hasRunning, hasFailed, hasNeedsAttn, hasPassed, hasQueued, hasPending bool
	for _, n := range run.Nodes {
		switch n.Status {
		case NodeWaitingGate:
			hasWaiting = true
		case NodeRunning:
			hasRunning = true
		case NodeFailed:
			hasFailed = true
		case NodeNeedsAttention:
			hasNeedsAttn = true
		case NodePassed:
			hasPassed = true
		case NodeQueued:
			hasQueued = true
		case NodePending:
			hasPending = true
		}
	}
	if run.Strategy == StrategyRace && hasPassed {
		run.Status = RunPassed
		return
	}
	switch {
	case hasPendingGate || hasWaiting:
		run.Status = RunWaitingGate
	case hasRunning:
		run.Status = RunRunning
	case !hasFailed && !hasNeedsAttn && !hasQueued && !hasPending && hasPassed:
		run.Status = RunPassed
	case hasNeedsAttn:
		run.Status = RunNeedsAttention
	case hasFailed:
		run.Status = RunFailed
	case hasQueued && hasPassed:
		run.Status = RunRunning
	default:
		run.Status = RunPending
	}
}

func allDepsPassed(nodes []DAGNodeRecord, deps []string) bool {
	if len(deps) == 0 {
		return true
	}
	byID := make(map[string]DAGNodeStatus, len(nodes))
	for _, n := range nodes {
		byID[n.ID] = n.Status
	}
	for _, dep := range deps {
		if byID[dep] != NodePassed {
			return false
		}
	}
	return true
}

func findRunIndex(runs []DAGRunRecord, id string) int {
	for i := range runs {
		if runs[i].ID == id {
			return i
		}
	}
	return -1
}

func findNodeIndex(nodes []DAGNodeRecord, id string) int {
	for i := range nodes {
		if nodes[i].ID == id {
			return i
		}
	}
	return -1
}

func findGateIndex(gates []DecisionGateRecord, id string) int {
	for i := range gates {
		if gates[i].ID == id {
			return i
		}
	}
	return -1
}

func cloneNode(n DAGNodeRecord) DAGNodeRecord {
	out := n
	if n.DependsOn == nil {
		out.DependsOn = []string{}
	} else {
		out.DependsOn = append([]string(nil), n.DependsOn...)
	}
	if n.FilesChanged == nil {
		out.FilesChanged = []string{}
	} else {
		out.FilesChanged = append([]string(nil), n.FilesChanged...)
	}
	return out
}

func cloneGate(g DecisionGateRecord) DecisionGateRecord {
	out := g
	if g.Options == nil {
		out.Options = []string{}
	} else {
		out.Options = append([]string(nil), g.Options...)
	}
	return out
}

func cloneRun(r DAGRunRecord) DAGRunRecord {
	out := r
	out.Nodes = make([]DAGNodeRecord, len(r.Nodes))
	for i := range r.Nodes {
		out.Nodes[i] = cloneNode(r.Nodes[i])
	}
	if r.Edges == nil {
		out.Edges = []DAGEdge{}
	} else {
		out.Edges = append([]DAGEdge(nil), r.Edges...)
	}
	if r.Lineage == nil {
		out.Lineage = []WorktreeLineageEntry{}
	} else {
		out.Lineage = append([]WorktreeLineageEntry(nil), r.Lineage...)
	}
	out.Gates = make([]DecisionGateRecord, len(r.Gates))
	for i := range r.Gates {
		out.Gates[i] = cloneGate(r.Gates[i])
	}
	return out
}

func (s *RunStore) loadLocked() (runStoreFile, error) {
	empty := runStoreFile{
		Version: runStoreVersion,
		Runs:    []DAGRunRecord{},
	}
	if err := verifyNonSymlinkParent(s.path, false); err != nil {
		return empty, err
	}
	f, info, err := openRegularNoFollow(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return empty, nil
		}
		return empty, err
	}
	defer f.Close()
	if info.Size() > MaxStoreFileBytes {
		return empty, fmt.Errorf("%w: store file exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxStoreFileBytes+1))
	if err != nil {
		return empty, err
	}
	if len(data) > MaxStoreFileBytes {
		return empty, fmt.Errorf("%w: store file exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return empty, nil
	}
	var doc runStoreFile
	if err := json.Unmarshal(data, &doc); err != nil {
		return empty, fmt.Errorf("parse dispatch store json: %w", err)
	}
	if doc.Runs == nil {
		doc.Runs = []DAGRunRecord{}
	}
	for i := range doc.Runs {
		doc.Runs[i] = cloneRun(doc.Runs[i])
	}
	if doc.Version == 0 {
		doc.Version = runStoreVersion
	}
	return doc, nil
}

func (s *RunStore) saveLocked(doc runStoreFile) error {
	if err := verifyNonSymlinkParent(s.path, true); err != nil {
		return err
	}
	if info, err := os.Lstat(s.path); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.Base(s.path))
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w: store target is not a regular file", ErrInvalidPath)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	doc.Version = runStoreVersion
	encoded, err := json.Marshal(doc)
	if err != nil {
		return err
	}
	encoded = append(encoded, '\n')
	if len(encoded) > MaxStoreFileBytes {
		return fmt.Errorf("%w: encoded store exceeds %d bytes", ErrStoreLimitReached, MaxStoreFileBytes)
	}
	return writeAtomicFile0600(s.path, encoded)
}

func isAllowedDarwinSystemSymlink(p string) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	cleaned := filepath.Clean(p)
	var wantTarget string
	switch cleaned {
	case "/var":
		wantTarget = "private/var"
	case "/tmp":
		wantTarget = "private/tmp"
	case "/etc":
		wantTarget = "private/etc"
	default:
		return false
	}
	target, err := os.Readlink(cleaned)
	if err != nil {
		return false
	}
	return target == wantTarget || target == "/"+wantTarget
}

func verifyNoSymlinkAncestors(dir string) error {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	cleaned := filepath.Clean(absDir)
	var chain []string
	for cur := cleaned; ; {
		chain = append(chain, cur)
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	for i := len(chain) - 1; i >= 0; i-- {
		seg := chain[i]
		info, lerr := os.Lstat(seg)
		if lerr != nil {
			if errors.Is(lerr, os.ErrNotExist) {
				break
			}
			return lerr
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if isAllowedDarwinSystemSymlink(seg) {
				continue
			}
			return fmt.Errorf("%w: ancestor directory is a symlink", ErrSymlinkForbidden)
		}
		if !info.IsDir() {
			return fmt.Errorf("%w: parent path is not a directory", ErrInvalidPath)
		}
	}
	return nil
}

func verifyNonSymlinkParent(filePath string, create bool) error {
	if hasControlChars(filePath) || !utf8.ValidString(filePath) {
		return fmt.Errorf("%w: invalid store path", ErrInvalidPath)
	}
	dir := filepath.Dir(filePath)
	if dir == "" {
		dir = "."
	}
	if err := verifyNoSymlinkAncestors(dir); err != nil {
		return err
	}
	if create {
		if _, err := os.Lstat(dir); errors.Is(err, os.ErrNotExist) {
			if mkErr := os.MkdirAll(dir, 0o700); mkErr != nil {
				return mkErr
			}
		}
		if err := verifyNoSymlinkAncestors(dir); err != nil {
			return err
		}
	}
	return nil
}

func writeAtomicFile0600(dstPath string, data []byte) error {
	dir := filepath.Dir(dstPath)
	tmp, err := os.CreateTemp(dir, ".airtty-dispatch-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, dstPath); err != nil {
		return err
	}
	keep = true
	return nil
}

func validateSafeID(raw, field string, required bool) (string, error) {
	if hasControlChars(raw) || !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: %s contains control characters or invalid UTF-8", ErrInvalidDAG, field)
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", ErrInvalidDAG, field)
		}
		return "", nil
	}
	if len(trimmed) > MaxIdentifierBytes || !safeIDRegex.MatchString(trimmed) {
		return "", fmt.Errorf("%w: invalid %s %q", ErrInvalidDAG, field, proto.RedactPreview(trimmed, 64))
	}
	return trimmed, nil
}

func sanitizeIDList(in []string, field string) ([]string, error) {
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for _, raw := range in {
		id, err := validateSafeID(raw, field, false)
		if err != nil {
			return nil, err
		}
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

func validateOptionalBranchLabel(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if err := ValidateSafeGitBranchRef(trimmed); err != nil {
		return "", fmt.Errorf("%w: %v", ErrInvalidDAG, err)
	}
	return trimmed, nil
}

func validateBodyText(raw, field string, maxBytes int, required bool) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: %s must be valid UTF-8", ErrInvalidDAG, field)
	}
	for _, r := range raw {
		if r == 0 || (r < 0x20 && r != '\n' && r != '\r' && r != '\t') || r == 0x7f {
			return "", fmt.Errorf("%w: %s contains disallowed control characters", ErrInvalidDAG, field)
		}
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%w: %s is required", ErrInvalidDAG, field)
		}
		return "", nil
	}
	if len(trimmed) > maxBytes {
		return "", fmt.Errorf("%w: %s exceeds %d bytes", ErrInvalidDAG, field, maxBytes)
	}
	return trimmed, nil
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func newRandomID(prefix string) string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err == nil {
		return prefix + "-" + hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("%s-%d", prefix, time.Now().UnixNano())
}

func newRandomNonce() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate decision gate nonce: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(b[:]), nil
}
