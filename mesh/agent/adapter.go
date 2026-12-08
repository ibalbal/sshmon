package agent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"

	"sshmon/mesh/proto"
)

// DefaultL1FailureThreshold is the number of consecutive L1 schema or blocking
// failures after which Registry automatically degrades an adapter to L2/L3.
const DefaultL1FailureThreshold = 3

// CommandRunner abstracts executable discovery and subprocess execution so
// adapter probes can be unit-tested offline without invoking real binaries.
type CommandRunner interface {
	LookPath(file string) (string, error)
	Run(ctx context.Context, name string, args ...string) (stdout []byte, stderr []byte, err error)
}

// ExecRunner implements CommandRunner using os/exec.
type ExecRunner struct{}

// LookPath resolves file using PATH enriched with standard non-system CLI directories.
func (ExecRunner) LookPath(file string) (string, error) {
	return ResolveBinaryPath(file)
}

// Run executes name with args bound to ctx using an enriched PATH (prepending
// filepath.Dir(name) when absolute so #!/usr/bin/env node scripts succeed under
// stripped GUI PATH) and captures stdout/stderr separately.
func (ExecRunner) Run(ctx context.Context, name string, args ...string) ([]byte, []byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = buildExecEnv(os.Environ(), name)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return stdout.Bytes(), stderr.Bytes(), err
}

// InboundKind tags the source channel of a raw vendor payload passed into
// AgentAdapter.TranslateInbound.
type InboundKind string

const (
	InboundSessionStart    InboundKind = "session_start"
	InboundTurnStart       InboundKind = "turn_start"
	InboundToolBefore      InboundKind = "tool_before"
	InboundToolAfter       InboundKind = "tool_after"
	InboundApprovalRequest InboundKind = "approval_request"
	InboundNotification    InboundKind = "notification"
	InboundTurnStop        InboundKind = "turn_stop"
	InboundError           InboundKind = "error"
	InboundSSE             InboundKind = "sse"
	InboundRPC             InboundKind = "rpc"
)

// Valid reports whether k is a known InboundKind.
func (k InboundKind) Valid() bool {
	switch k {
	case InboundSessionStart,
		InboundTurnStart,
		InboundToolBefore,
		InboundToolAfter,
		InboundApprovalRequest,
		InboundNotification,
		InboundTurnStop,
		InboundError,
		InboundSSE,
		InboundRPC:
		return true
	default:
		return false
	}
}

// ProbeResult captures the outcome of probing a host binary against a manifest.
type ProbeResult struct {
	AdapterID       string                `json:"adapterId"`
	BinaryPath      string                `json:"binaryPath,omitempty"`
	Installed       bool                  `json:"installed"`
	Version         string                `json:"version,omitempty"`
	MeetsMinVersion bool                  `json:"meetsMinVersion"`
	L1Available     bool                  `json:"l1Available"`
	L2Available     bool                  `json:"l2Available"`
	SelectedTier    proto.IntegrationTier `json:"selectedTier"`
	Reason          string                `json:"reason,omitempty"`
	Err             error                 `json:"-"`
}

// SessionLaunchSpec describes the session context passed to PrepareSession.
type SessionLaunchSpec struct {
	SessionID          string
	WorkspaceID        string
	NodeID             string
	WorkDir            string
	BrokerEndpoint     string
	HookToken          string
	HookBridgePath     string
	ApprovalTimeoutSec int
	RequestedTier      proto.IntegrationTier
	ExtraEnv           map[string]string
}

// SessionLaunchPatch describes isolated per-session CLI launch adjustments and
// a reversible cleanup hook invoked when the session ends.
type SessionLaunchPatch struct {
	Env       map[string]string
	PreArgs   []string
	PostArgs  []string
	TempPaths []string
	Tier      proto.IntegrationTier
	Cleanup   func() error
}

// SafeCleanup executes Cleanup if non-nil and returns any error.
func (p SessionLaunchPatch) SafeCleanup() error {
	if p.Cleanup == nil {
		return nil
	}
	return p.Cleanup()
}

// ValidateNoProxyMutation enforces the N10 invariant: adapter launch patches
// must never hijack, overwrite, or clear inherited host proxy variables.
func (p SessionLaunchPatch) ValidateNoProxyMutation() error {
	for k := range p.Env {
		switch strings.ToUpper(strings.TrimSpace(k)) {
		case "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY":
			return fmt.Errorf("adapter launch patch must not mutate proxy env var %q (N10 invariant)", k)
		}
	}
	return nil
}

// ComposeCleanup builds an idempotent LIFO cleanup closure executing every
// non-nil cleanup function at most once and combining all errors.
func ComposeCleanup(fns ...func() error) func() error {
	var once sync.Once
	var combined error
	copied := append([]func() error(nil), fns...)
	return func() error {
		once.Do(func() {
			var errs []error
			for i := len(copied) - 1; i >= 0; i-- {
				if copied[i] == nil {
					continue
				}
				if err := copied[i](); err != nil {
					errs = append(errs, err)
				}
			}
			combined = errors.Join(errs...)
		})
		return combined
	}
}

// AgentAdapter is the isolated per-CLI boundary interface (Master Plan N7).
// Implementations translate strictly between vendor-native payloads and the
// canonical AirTTY Agent Protocol v1 types in mesh/proto.
type AgentAdapter interface {
	Manifest() AdapterManifest
	Probe(ctx context.Context, runner CommandRunner) ProbeResult
	PrepareSession(spec SessionLaunchSpec) (SessionLaunchPatch, error)
	TranslateInbound(raw []byte, kind InboundKind) (*proto.AgentEvent, error)
	TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) (body []byte, statusOrExit int, err error)
}

// ProbeManifest performs standard binary lookup, version probing, and semver
// checking against m using runner (defaulting to ExecRunner when nil).
func ProbeManifest(ctx context.Context, m AdapterManifest, runner CommandRunner) ProbeResult {
	res := ProbeResult{
		AdapterID:    m.ID,
		SelectedTier: proto.IntegrationProbeL3,
	}
	if runner == nil {
		runner = ExecRunner{}
	}
	binPath, err := runner.LookPath(m.BinaryName)
	if err != nil {
		res.Reason = fmt.Sprintf("binary %q not found on PATH", m.BinaryName)
		res.Err = err
		return res
	}
	res.Installed = true
	res.BinaryPath = binPath

	args := m.ProbeArgs
	if len(args) == 0 {
		args = []string{"--version"}
	}
	stdout, stderr, runErr := runner.Run(ctx, binPath, args...)
	combined := strings.TrimSpace(string(stdout))
	if combined == "" {
		combined = strings.TrimSpace(string(stderr))
	} else if st := strings.TrimSpace(string(stderr)); st != "" {
		combined = combined + "\n" + st
	}
	if runErr != nil && combined == "" {
		res.Reason = fmt.Sprintf("probe command failed: %v", runErr)
		res.Err = runErr
		return res
	}

	ver, verErr := m.ExtractVersion(combined)
	if verErr != nil {
		if m.MinVersion == "" {
			res.MeetsMinVersion = true
			res.L1Available = m.Capabilities.BlockingApproval
			res.L2Available = m.Capabilities.ReadOnlyEvents
			tier, reason := SelectFallbackTier(m, res, DefaultFallbackOptions())
			res.SelectedTier = tier
			res.Reason = reason
			return res
		}
		res.Reason = fmt.Sprintf("failed to parse version: %v", verErr)
		res.Err = verErr
		if m.Capabilities.ReadOnlyEvents {
			res.L2Available = true
			res.SelectedTier = proto.IntegrationAdapterL2
			res.Reason = fmt.Sprintf("version unparseable (%v); downgraded to L2 readonly events", verErr)
		}
		return res
	}
	res.Version = ver

	ok, cmpErr := VersionAtLeast(ver, m.MinVersion)
	if cmpErr != nil {
		res.Reason = fmt.Sprintf("version check failed: %v", cmpErr)
		res.Err = cmpErr
		return res
	}
	res.MeetsMinVersion = ok
	if ok {
		res.L1Available = m.Capabilities.BlockingApproval
		res.L2Available = m.Capabilities.ReadOnlyEvents
		tier, reason := SelectFallbackTier(m, res, DefaultFallbackOptions())
		res.SelectedTier = tier
		res.Reason = reason
		return res
	}

	// Below minimum version: never enable L1 blocking hooks; allow L2 readonly only if supported.
	res.L1Available = false
	res.L2Available = m.Capabilities.ReadOnlyEvents
	if res.L2Available {
		res.SelectedTier = proto.IntegrationAdapterL2
		res.Reason = fmt.Sprintf("version %s < minVersion %s; downgraded to L2 readonly events", ver, m.MinVersion)
	} else {
		res.SelectedTier = proto.IntegrationProbeL3
		res.Reason = fmt.Sprintf("version %s < minVersion %s; downgraded to L3 screen probe", ver, m.MinVersion)
	}
	return res
}

// FallbackOptions captures runtime policy and transport constraints used by the
// 3-tier fallback selector (L1 blocking -> L2 readonly -> L3 screen probe).
type FallbackOptions struct {
	AllowBlockingL1        bool
	AllowReadOnlyL2        bool
	L1Healthy              bool
	L2Healthy              bool
	ReverseTunnelAvailable bool
}

// DefaultFallbackOptions enables full L1/L2 capabilities assuming healthy transport.
func DefaultFallbackOptions() FallbackOptions {
	return FallbackOptions{
		AllowBlockingL1:        true,
		AllowReadOnlyL2:        true,
		L1Healthy:              true,
		L2Healthy:              true,
		ReverseTunnelAvailable: true,
	}
}

// SelectFallbackTier applies the deterministic 3-tier fallback chain:
// adapter_l1 (blocking API) -> adapter_l2 (readonly events) -> probe_l3 (screen probe).
func SelectFallbackTier(manifest AdapterManifest, probe ProbeResult, opts FallbackOptions) (proto.IntegrationTier, string) {
	if !probe.Installed {
		return proto.IntegrationProbeL3, firstNonEmpty(probe.Reason, "binary not installed; using L3 screen probe")
	}
	if !opts.ReverseTunnelAvailable {
		return proto.IntegrationProbeL3, "hook callback tunnel unavailable; downgraded to L3 screen probe"
	}

	var l1BlockReason string
	switch {
	case !manifest.Capabilities.BlockingApproval:
		l1BlockReason = "adapter does not declare L1 blocking capability"
	case !probe.MeetsMinVersion:
		l1BlockReason = fmt.Sprintf("version %s below minVersion %s", probe.Version, manifest.MinVersion)
	case !probe.L1Available:
		l1BlockReason = firstNonEmpty(probe.Reason, "L1 blocking channel unavailable")
	case !opts.AllowBlockingL1:
		l1BlockReason = "L1 blocking disabled by configuration"
	case !opts.L1Healthy:
		l1BlockReason = "L1 blocking degraded due to recent runtime/schema failures"
	default:
		return proto.IntegrationAdapterL1, "L1 blocking approval API active"
	}

	if manifest.Capabilities.ReadOnlyEvents && probe.L2Available && opts.AllowReadOnlyL2 && opts.L2Healthy {
		return proto.IntegrationAdapterL2, l1BlockReason + "; downgraded to L2 readonly events"
	}

	var l2BlockReason string
	switch {
	case !manifest.Capabilities.ReadOnlyEvents || !probe.L2Available:
		l2BlockReason = "L2 readonly channel unavailable"
	case !opts.AllowReadOnlyL2:
		l2BlockReason = "L2 readonly disabled by configuration"
	case !opts.L2Healthy:
		l2BlockReason = "L2 readonly unhealthy"
	}
	if l2BlockReason != "" {
		return proto.IntegrationProbeL3, l1BlockReason + "; " + l2BlockReason + "; downgraded to L3 screen probe"
	}
	return proto.IntegrationProbeL3, l1BlockReason + "; downgraded to L3 screen probe"
}

// SelectionResult reports the adapter and integration tier chosen by Registry.
type SelectionResult struct {
	Adapter AgentAdapter
	Probe   ProbeResult
	Tier    proto.IntegrationTier
	Reason  string
}

type adapterHealth struct {
	consecutiveL1Failures int
	lastReason            string
}

// Registry maintains registered AgentAdapter instances with deterministic lookup
// and per-adapter L1 circuit-breaker health tracking.
type Registry struct {
	mu                 sync.RWMutex
	adapters           map[string]AgentAdapter
	health             map[string]*adapterHealth
	l1FailureThreshold int
}

// NewRegistry constructs an empty adapter Registry.
func NewRegistry() *Registry {
	return &Registry{
		adapters:           make(map[string]AgentAdapter),
		health:             make(map[string]*adapterHealth),
		l1FailureThreshold: DefaultL1FailureThreshold,
	}
}

// SetL1FailureThreshold configures how many consecutive L1 failures degrade an
// adapter out of L1. Values <= 0 reset to DefaultL1FailureThreshold.
func (r *Registry) SetL1FailureThreshold(n int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if n <= 0 {
		n = DefaultL1FailureThreshold
	}
	r.l1FailureThreshold = n
}

// Register validates and stores adapter keyed by its manifest ID.
func (r *Registry) Register(adapter AgentAdapter) error {
	if adapter == nil {
		return errors.New("adapter must not be nil")
	}
	m := adapter.Manifest()
	if err := m.Validate(); err != nil {
		return fmt.Errorf("invalid adapter manifest %q: %w", m.ID, err)
	}
	key := normalizeAdapterID(m.ID)

	r.mu.Lock()
	defer r.mu.Unlock()
	if _, exists := r.adapters[key]; exists {
		return fmt.Errorf("adapter %q already registered", key)
	}
	r.adapters[key] = adapter
	r.health[key] = &adapterHealth{}
	return nil
}

// Get retrieves an adapter by its manifest ID (case-insensitive).
func (r *Registry) Get(id string) (AgentAdapter, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	a, ok := r.adapters[normalizeAdapterID(id)]
	return a, ok
}

// IDs returns all registered adapter IDs sorted lexicographically.
func (r *Registry) IDs() []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	ids := make([]string, 0, len(r.adapters))
	for id := range r.adapters {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

// List returns all registered adapters sorted deterministically by ID.
func (r *Registry) List() []AgentAdapter {
	r.mu.RLock()
	defer r.mu.RUnlock()
	ids := make([]string, 0, len(r.adapters))
	for id := range r.adapters {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	out := make([]AgentAdapter, 0, len(ids))
	for _, id := range ids {
		out = append(out, r.adapters[id])
	}
	return out
}

// FindByBinary returns the first adapter (in sorted ID order) matching binaryName.
func (r *Registry) FindByBinary(binaryName string) (AgentAdapter, bool) {
	target := strings.TrimSpace(binaryName)
	if target == "" {
		return nil, false
	}
	for _, a := range r.List() {
		if a.Manifest().BinaryName == target {
			return a, true
		}
	}
	return nil, false
}

// FindByAgentKind returns all registered adapters matching kind, sorted by ID.
func (r *Registry) FindByAgentKind(kind proto.AgentKind) []AgentAdapter {
	var out []AgentAdapter
	for _, a := range r.List() {
		if a.Manifest().CanonicalAgentKind() == kind {
			out = append(out, a)
		}
	}
	return out
}

// RecordL1Failure increments the consecutive L1 failure counter for id and
// reports whether L1 is now considered degraded (unhealthy).
func (r *Registry) RecordL1Failure(id, reason string) bool {
	key := normalizeAdapterID(id)
	r.mu.Lock()
	defer r.mu.Unlock()
	h, ok := r.health[key]
	if !ok {
		h = &adapterHealth{}
		r.health[key] = h
	}
	h.consecutiveL1Failures++
	h.lastReason = strings.TrimSpace(reason)
	return h.consecutiveL1Failures >= r.l1FailureThreshold
}

// RecordL1Success resets consecutive L1 failures for id.
func (r *Registry) RecordL1Success(id string) {
	key := normalizeAdapterID(id)
	r.mu.Lock()
	defer r.mu.Unlock()
	if h, ok := r.health[key]; ok {
		h.consecutiveL1Failures = 0
		h.lastReason = ""
	}
}

// IsL1Healthy reports whether id is below the consecutive L1 failure threshold.
func (r *Registry) IsL1Healthy(id string) bool {
	key := normalizeAdapterID(id)
	r.mu.RLock()
	defer r.mu.RUnlock()
	h, ok := r.health[key]
	if !ok {
		return true
	}
	return h.consecutiveL1Failures < r.l1FailureThreshold
}

// SelectTier probes adapter id (if registered) and runs the 3-tier fallback
// selector factoring in the registry's L1 health state. Unknown adapters fall
// back cleanly to IntegrationProbeL3 without failing the terminal session.
func (r *Registry) SelectTier(ctx context.Context, id string, runner CommandRunner, opts FallbackOptions) SelectionResult {
	adapter, ok := r.Get(id)
	if !ok {
		return SelectionResult{
			Tier:   proto.IntegrationProbeL3,
			Reason: fmt.Sprintf("no adapter registered for %q; using L3 screen probe", id),
		}
	}
	m := adapter.Manifest()
	probe := adapter.Probe(ctx, runner)
	effectiveOpts := opts
	if effectiveOpts.L1Healthy && !r.IsL1Healthy(m.ID) {
		effectiveOpts.L1Healthy = false
	}
	tier, reason := SelectFallbackTier(m, probe, effectiveOpts)
	probe.SelectedTier = tier
	return SelectionResult{
		Adapter: adapter,
		Probe:   probe,
		Tier:    tier,
		Reason:  reason,
	}
}

func normalizeAdapterID(id string) string {
	return strings.ToLower(strings.TrimSpace(id))
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
