// Package agy implements the isolated, pure-stdlib thin AgentAdapter for
// Google Antigravity CLI (agy, verified against local v1.5.25 and official
// agy-customizations docs/hooks.md and docs/plugins.md).
//
// Isolation & Security Invariants (Master Plan N7 + N10):
//   - Zero third-party SDK dependencies (Go stdlib + internal sshmon/mesh/* only).
//   - Zero vendor field leakage outside this package: TranslateInbound emits
//     strictly canonical proto.AgentEvent values using the 6 canonical kinds.
//   - Never touches user's .agents/hooks.json, other plugins, or .gitignore.
//     Installs an isolated native plugin at .agents/plugins/airtty/{plugin.json,hooks.json}
//     (hooks.json directly at the plugin root per plugins.md) and manages a
//     delimited marker block in the repository's git info/exclude (supporting
//     both regular .git/ directories and linked git worktree gitdir + commondir
//     files while refusing symlink escapes).
//   - Never passes or accepts --dangerously-skip-permissions (known in upstream
//     agy releases to bypass PreToolUse hooks).
//   - Never mutates HTTP_PROXY / HTTPS_PROXY / ALL_PROXY / NO_PROXY (N10).
package agy

import (
	"bytes"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

//go:embed manifest.json
var embeddedManifestJSON []byte

const (
	// PluginDirName is the isolated directory under .agents/plugins/.
	PluginDirName = "airtty"
	// HookEntryName is the top-level named hook key in hooks.json.
	// Antigravity hooks.json maps custom hook names directly to event specs
	// (NOT wrapped under a top-level "hooks" key).
	HookEntryName = "airtty-gate"

	// DefaultHookBridgeBinary is invoked via sh -c when SessionLaunchSpec.HookBridgePath is empty.
	DefaultHookBridgeBinary = "airtty-hook-bridge"

	// DefaultExtendedApprovalTimeoutSec overrides agy's short 30s upstream hook
	// timeout so remote human approvals have a practical 5-minute window
	// matching proto.DefaultApprovalTTLMs. Always clamped to manifest.TimeoutCeilingSec.
	DefaultExtendedApprovalTimeoutSec = 300

	// DefaultObserverHookTimeoutSec caps non-blocking lifecycle hooks so
	// observational notifications never stall the agent loop.
	DefaultObserverHookTimeoutSec = 10

	// DefaultPreToolUseMatcher selects mutating, shell, browser/network, and MCP tool
	// steps in PreToolUse (lowercased step types without CORTEX_STEP_TYPE_ prefix).
	DefaultPreToolUseMatcher = "run_command|send_command_input|edit_file|write_file|write_to_file|replace_file_content|multi_replace_file_content|delete_file|apply_patch|browser_.*|read_url_content|search_web|mcp__.*"

	// HookTokenEnvVar is the environment variable name carrying the bearer token.
	// The token value is injected via SessionLaunchPatch.Env and NEVER written to disk.
	HookTokenEnvVar = "AIRTTY_HOOK_TOKEN"

	// ForbiddenSkipPermissionsFlag is strictly rejected because upstream agy
	// versions can bypass PreToolUse hooks when it is enabled.
	ForbiddenSkipPermissionsFlag = "--dangerously-skip-permissions"

	// Official agy PreToolUse stdout decision enum values (hooks.md).
	DecisionAllow    = "allow"
	DecisionDeny     = "deny"
	DecisionAsk      = "ask"
	DecisionForceAsk = "force_ask"

	// Exit codes returned by TranslateDecision.
	ExitCodeDecision   = 0
	ExitCodeFailClosed = 2

	agentsDirName      = ".agents"
	pluginsDirName     = "plugins"
	pluginManifestFile = "plugin.json"
	hooksConfigFile    = "hooks.json"

	excludeEntry       = ".agents/plugins/airtty/"
	excludeMarkerBegin = "# BEGIN AirTTY agy plugin (managed; do not edit)"
	excludeMarkerEnd   = "# END AirTTY agy plugin"

	maxInboundBytes        = 256 * 1024
	maxGitPointerBytes     = 8 * 1024
	maxExcludeBytes        = 1024 * 1024
	maxTargetPathRunes     = 512
	maxActiveRefsCap       = 4096
	maxConversationIDBytes = 256
	maxToolCallIDBytes     = 256
	maxToolNameBytes       = 128

	cortexStepPrefix = "cortex_step_type_"
	pluginDirPerm    = 0o700
	pluginFilePerm   = 0o600
	defaultRuleID    = "agy.default_ask"
)

// Compile-time assertion that *Adapter satisfies agent.AgentAdapter.
var _ agent.AgentAdapter = (*Adapter)(nil)

// Option configures an Adapter instance.
type Option func(*Adapter)

// WithClock overrides the clock used for event timestamps and approval expiry.
func WithClock(now func() time.Time) Option {
	return func(a *Adapter) {
		if now != nil {
			a.now = now
		}
	}
}

// WithPreToolUseMatcher overrides the regex matcher placed in hooks.json PreToolUse.
func WithPreToolUseMatcher(matcher string) Option {
	return func(a *Adapter) {
		trimmed := strings.TrimSpace(matcher)
		if trimmed != "" {
			a.preToolUseMatcher = trimmed
		}
	}
}

type compiledRiskRule struct {
	rule    agent.ManifestRiskRule
	pattern *regexp.Regexp
}

type pluginRefRecord struct {
	state pluginDirState
	refs  int
}

type excludeRefRecord struct {
	edit gitExcludeEdit
	refs int
}

// Adapter is the official isolated thin AgentAdapter for Antigravity CLI (agy).
type Adapter struct {
	manifest          agent.AdapterManifest
	riskRules         []compiledRiskRule
	policy            *agent.PolicyEngine
	preToolUseMatcher string
	now               func() time.Time
	fsMu              sync.Mutex
	activePlugins     map[string]*pluginRefRecord
	activeExcludes    map[string]*excludeRefRecord
}

// New constructs and validates an Antigravity CLI adapter from its embedded manifest.
func New(opts ...Option) (*Adapter, error) {
	manifest, err := agent.ParseManifestJSON(embeddedManifestJSON)
	if err != nil {
		return nil, fmt.Errorf("parse embedded agy manifest: %w", err)
	}
	rules := make([]compiledRiskRule, 0, len(manifest.DefaultRiskRules))
	for _, r := range manifest.DefaultRiskRules {
		re, err := regexp.Compile("^(?:" + r.ToolPattern + ")$")
		if err != nil {
			return nil, fmt.Errorf("compile risk rule %q pattern %q: %w", r.RuleID, r.ToolPattern, err)
		}
		rules = append(rules, compiledRiskRule{rule: r, pattern: re})
	}
	a := &Adapter{
		manifest:          manifest,
		riskRules:         rules,
		policy:            agent.NewPolicyEngine(),
		preToolUseMatcher: DefaultPreToolUseMatcher,
		now:               time.Now,
		activePlugins:     make(map[string]*pluginRefRecord),
		activeExcludes:    make(map[string]*excludeRefRecord),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(a)
		}
	}
	if a.preToolUseMatcher != "*" {
		if _, err := regexp.Compile(a.preToolUseMatcher); err != nil {
			return nil, fmt.Errorf("invalid PreToolUse matcher %q: %w", a.preToolUseMatcher, err)
		}
	}
	return a, nil
}

// MustNew constructs an Adapter and panics only if the embedded manifest is invalid.
func MustNew(opts ...Option) *Adapter {
	a, err := New(opts...)
	if err != nil {
		panic(err)
	}
	return a
}

// Manifest returns a defensive copy of the declarative adapter manifest.
func (a *Adapter) Manifest() agent.AdapterManifest {
	m := a.manifest
	if len(m.ProbeArgs) > 0 {
		m.ProbeArgs = append([]string(nil), m.ProbeArgs...)
	}
	if len(m.DefaultRiskRules) > 0 {
		m.DefaultRiskRules = append([]agent.ManifestRiskRule(nil), m.DefaultRiskRules...)
	}
	return m
}

// Probe discovers the host agy binary and evaluates version compatibility.
func (a *Adapter) Probe(ctx context.Context, runner agent.CommandRunner) agent.ProbeResult {
	return agent.ProbeManifest(ctx, a.manifest, runner)
}

// ValidateLaunchArgs rejects forbidden CLI flags (specifically
// --dangerously-skip-permissions in any spelling or =value form) and NUL bytes.
func ValidateLaunchArgs(args []string) error {
	for _, raw := range args {
		if strings.ContainsRune(raw, '\x00') {
			return errors.New("launch argument must not contain NUL bytes")
		}
		trimmed := strings.TrimSpace(raw)
		low := strings.ToLower(trimmed)
		if low == ForbiddenSkipPermissionsFlag || strings.HasPrefix(low, ForbiddenSkipPermissionsFlag+"=") {
			return fmt.Errorf("forbidden launch flag %q: bypasses agy PreToolUse approval hooks", trimmed)
		}
	}
	return nil
}

// PrepareSessionWithArgs validates caller-supplied extra CLI arguments (rejecting
// --dangerously-skip-permissions) and delegates to PrepareSession.
func (a *Adapter) PrepareSessionWithArgs(spec agent.SessionLaunchSpec, extraArgs []string) (agent.SessionLaunchPatch, error) {
	if err := ValidateLaunchArgs(extraArgs); err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	return a.PrepareSession(spec)
}

// PrepareSession installs an isolated native plugin at
// <workDir>/.agents/plugins/airtty/{plugin.json,hooks.json}, idempotently adds
// a managed marker block to git info/exclude (supporting both regular .git/
// dirs and linked git worktree pointer files), and returns a SessionLaunchPatch
// with an idempotent LIFO Cleanup function.
func (a *Adapter) PrepareSession(spec agent.SessionLaunchSpec) (agent.SessionLaunchPatch, error) {
	tier := spec.RequestedTier
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if !tier.Valid() {
		return agent.SessionLaunchPatch{}, fmt.Errorf("invalid requestedTier %q", spec.RequestedTier)
	}

	env, err := buildSessionEnv(spec)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
	}

	if tier == proto.IntegrationProbeL3 {
		// L3 screen probe writes zero files and performs zero git exclude edits.
		if strings.TrimSpace(spec.WorkDir) != "" {
			if _, err := resolveWorkspaceRoot(spec.WorkDir); err != nil {
				return agent.SessionLaunchPatch{}, err
			}
		}
		patch := agent.SessionLaunchPatch{
			Env:     env,
			Tier:    proto.IntegrationProbeL3,
			Cleanup: agent.ComposeCleanup(),
		}
		if err := patch.ValidateNoProxyMutation(); err != nil {
			return agent.SessionLaunchPatch{}, err
		}
		return patch, nil
	}

	if hasControlChars(spec.SessionID) || containsWhitespace(spec.SessionID) {
		return agent.SessionLaunchPatch{}, errors.New("sessionId must not contain control characters or whitespace")
	}
	if spec.SessionID == "" {
		return agent.SessionLaunchPatch{}, errors.New("sessionId is required")
	}
	endpoint, err := validateLoopbackEndpoint(spec.BrokerEndpoint)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	if hasControlChars(spec.HookToken) || containsWhitespace(spec.HookToken) {
		return agent.SessionLaunchPatch{}, errors.New("hookToken must not contain control characters or whitespace")
	}
	if spec.HookToken == "" {
		return agent.SessionLaunchPatch{}, errors.New("hookToken is required")
	}
	if hasControlChars(spec.HookBridgePath) {
		return agent.SessionLaunchPatch{}, errors.New("hookBridgePath must not contain control characters")
	}
	bridgeBin := strings.TrimSpace(spec.HookBridgePath)
	if bridgeBin == "" {
		bridgeBin = DefaultHookBridgeBinary
	}
	if strings.HasPrefix(bridgeBin, "-") {
		return agent.SessionLaunchPatch{}, fmt.Errorf("hookBridgePath %q must not start with '-'", bridgeBin)
	}
	if hasControlChars(spec.WorkspaceID) {
		return agent.SessionLaunchPatch{}, errors.New("workspaceId must not contain control characters")
	}
	if hasControlChars(spec.NodeID) {
		return agent.SessionLaunchPatch{}, errors.New("nodeId must not contain control characters")
	}

	canonicalRoot, err := resolveWorkspaceRoot(spec.WorkDir)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
	}

	env["AIRTTY_SESSION_ID"] = spec.SessionID
	env[HookTokenEnvVar] = spec.HookToken
	env["AIRTTY_WORKSPACE_ROOT"] = canonicalRoot
	env["AIRTTY_AGENT_KIND"] = string(proto.AgentKindAgy)
	env["AIRTTY_BROKER_ENDPOINT"] = endpoint
	if wsID := strings.TrimSpace(spec.WorkspaceID); wsID != "" {
		env["AIRTTY_WORKSPACE_ID"] = wsID
	}
	if nodeID := strings.TrimSpace(spec.NodeID); nodeID != "" {
		env["AIRTTY_NODE_ID"] = nodeID
	}

	approvalTimeoutSec := a.effectiveApprovalTimeoutSec(spec.ApprovalTimeoutSec)
	observerTimeoutSec := a.effectiveObserverTimeoutSec()

	pluginBytes, err := marshalPluginJSON()
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("encode plugin.json: %w", err)
	}
	hooksBytes, err := a.marshalHooksJSON(bridgeBin, endpoint, approvalTimeoutSec, observerTimeoutSec, tier == proto.IntegrationAdapterL1)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("encode hooks.json: %w", err)
	}

	a.fsMu.Lock()
	defer a.fsMu.Unlock()

	var cleanupsUnlocked []func() error
	rollbackUnlocked := func() {
		for i := len(cleanupsUnlocked) - 1; i >= 0; i-- {
			_ = cleanupsUnlocked[i]()
		}
	}

	// Validate git info/exclude BEFORE creating plugin directories so symlink
	// escape failures fail cleanly without mutating the workspace.
	excludeState, err := resolveGitExcludeTarget(canonicalRoot)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
	}

	airttyKey := filepath.Join(canonicalRoot, agentsDirName, pluginsDirName, PluginDirName)
	if _, tracked := a.activePlugins[airttyKey]; !tracked && len(a.activePlugins) >= maxActiveRefsCap {
		return agent.SessionLaunchPatch{}, fmt.Errorf("active plugin registration limit (%d) exceeded", maxActiveRefsCap)
	}
	if excludeState != nil {
		if _, tracked := a.activeExcludes[excludeState.excludePath]; !tracked && len(a.activeExcludes) >= maxActiveRefsCap {
			return agent.SessionLaunchPatch{}, fmt.Errorf("active git exclude registration limit (%d) exceeded", maxActiveRefsCap)
		}
	}

	dirState, err := ensurePluginDirs(canonicalRoot)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	pluginRec, exists := a.activePlugins[airttyKey]
	if exists {
		pluginRec.refs++
	} else {
		pluginRec = &pluginRefRecord{state: dirState, refs: 1}
		a.activePlugins[airttyKey] = pluginRec
	}
	cleanupsUnlocked = append(cleanupsUnlocked, func() error {
		cur, ok := a.activePlugins[airttyKey]
		if !ok {
			return nil
		}
		cur.refs--
		if cur.refs > 0 {
			return nil
		}
		delete(a.activePlugins, airttyKey)
		return cleanupPluginDirs(cur.state)
	})

	pluginJSONPath := filepath.Join(dirState.airttyDir, pluginManifestFile)
	hooksJSONPath := filepath.Join(dirState.airttyDir, hooksConfigFile)

	if err := writeFileAtomicNoSymlink(dirState.airttyDir, pluginManifestFile, pluginBytes, pluginFilePerm); err != nil {
		rollbackUnlocked()
		return agent.SessionLaunchPatch{}, fmt.Errorf("write %s: %w", pluginManifestFile, err)
	}
	if err := writeFileAtomicNoSymlink(dirState.airttyDir, hooksConfigFile, hooksBytes, pluginFilePerm); err != nil {
		rollbackUnlocked()
		return agent.SessionLaunchPatch{}, fmt.Errorf("write %s: %w", hooksConfigFile, err)
	}

	if excludeState != nil {
		editRec, err := ensureGitExcludeBlock(excludeState)
		if err != nil {
			rollbackUnlocked()
			return agent.SessionLaunchPatch{}, fmt.Errorf("update git info/exclude: %w", err)
		}
		if editRec.shouldCleanup {
			exKey := excludeState.excludePath
			exRec, tracked := a.activeExcludes[exKey]
			if tracked {
				// Preserve the first creator's createdInfoDir / createdExcludeFile /
				// addedLeadingNewline flags across concurrent sessions and shared
				// linked worktrees so teardown stays exact even in reversed order.
				if editRec.addedLeadingNewline {
					exRec.edit.addedLeadingNewline = true
				}
				if editRec.createdExcludeFile {
					exRec.edit.createdExcludeFile = true
				}
				if editRec.createdInfoDir {
					exRec.edit.createdInfoDir = true
				}
				exRec.refs++
			} else {
				a.activeExcludes[exKey] = &excludeRefRecord{edit: editRec, refs: 1}
			}
			cleanupsUnlocked = append(cleanupsUnlocked, func() error {
				cur, ok := a.activeExcludes[exKey]
				if !ok {
					return nil
				}
				cur.refs--
				if cur.refs > 0 {
					return nil
				}
				delete(a.activeExcludes, exKey)
				return removeGitExcludeBlock(cur.edit)
			})
		}
	}

	innerCleanup := agent.ComposeCleanup(cleanupsUnlocked...)
	patch := agent.SessionLaunchPatch{
		Env:       env,
		TempPaths: []string{dirState.airttyDir, pluginJSONPath, hooksJSONPath},
		Tier:      tier,
		Cleanup: func() error {
			a.fsMu.Lock()
			defer a.fsMu.Unlock()
			return innerCleanup()
		},
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		rollbackUnlocked()
		return agent.SessionLaunchPatch{}, err
	}
	return patch, nil
}

func (a *Adapter) effectiveApprovalTimeoutSec(requestedSec int) int {
	sec := requestedSec
	if sec <= 0 {
		sec = DefaultExtendedApprovalTimeoutSec
	}
	return a.manifest.EffectiveTimeoutSec(sec)
}

func (a *Adapter) effectiveObserverTimeoutSec() int {
	sec := DefaultObserverHookTimeoutSec
	if a.manifest.DefaultTimeoutSec > 0 && sec > a.manifest.DefaultTimeoutSec {
		sec = a.manifest.DefaultTimeoutSec
	}
	return a.manifest.EffectiveTimeoutSec(sec)
}

// agyPluginManifest strictly matches agy-customizations/docs/plugins.md.
type agyPluginManifest struct {
	Name   string `json:"name"`
	Author string `json:"author,omitempty"`
}

// agyHookSpec strictly matches agy-customizations/docs/hooks.md:
// lifecycle events are flat arrays of handlers; tool events are grouped with
// a matcher regex and inner hooks array.
type agyHookSpec struct {
	Enabled       bool               `json:"enabled"`
	SessionStart  []agyHookHandler   `json:"SessionStart,omitempty"`
	PreInvocation []agyHookHandler   `json:"PreInvocation,omitempty"`
	PreToolUse    []agyHookGroupSpec `json:"PreToolUse,omitempty"`
	PostToolUse   []agyHookGroupSpec `json:"PostToolUse,omitempty"`
	Stop          []agyHookHandler   `json:"Stop,omitempty"`
}

type agyHookGroupSpec struct {
	Matcher string           `json:"matcher"`
	Hooks   []agyHookHandler `json:"hooks"`
}

type agyHookHandler struct {
	Type    string `json:"type"`
	Command string `json:"command"`
	Timeout int    `json:"timeout"`
}

func marshalPluginJSON() ([]byte, error) {
	doc := agyPluginManifest{
		Name:   PluginDirName,
		Author: "AirTTY",
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}

func (a *Adapter) marshalHooksJSON(bridgeBin, endpoint string, approvalTimeoutSec, observerTimeoutSec int, includePreToolUse bool) ([]byte, error) {
	spec := agyHookSpec{
		Enabled: true,
		SessionStart: []agyHookHandler{
			{
				Type:    "command",
				Command: formatBridgeCommand(bridgeBin, proto.EventSessionStarted, endpoint, observerTimeoutSec),
				Timeout: observerTimeoutSec,
			},
		},
		PreInvocation: []agyHookHandler{
			{
				Type:    "command",
				Command: formatBridgeCommand(bridgeBin, proto.EventTurnWorking, endpoint, observerTimeoutSec),
				Timeout: observerTimeoutSec,
			},
		},
		PostToolUse: []agyHookGroupSpec{
			{
				Matcher: "*",
				Hooks: []agyHookHandler{
					{
						Type:    "command",
						Command: formatBridgeCommand(bridgeBin, proto.EventTurnWorking, endpoint, observerTimeoutSec),
						Timeout: observerTimeoutSec,
					},
				},
			},
		},
		Stop: []agyHookHandler{
			{
				Type:    "command",
				Command: formatBridgeCommand(bridgeBin, proto.EventTurnCompleted, endpoint, observerTimeoutSec),
				Timeout: observerTimeoutSec,
			},
		},
	}
	if includePreToolUse {
		spec.PreToolUse = []agyHookGroupSpec{
			{
				Matcher: a.preToolUseMatcher,
				Hooks: []agyHookHandler{
					{
						Type:    "command",
						Command: formatBridgeCommand(bridgeBin, proto.EventApprovalRequested, endpoint, approvalTimeoutSec),
						Timeout: approvalTimeoutSec,
					},
				},
			},
		}
	}

	// Top-level object MUST be a named hook map (NOT {"hooks": {...}}).
	doc := map[string]agyHookSpec{
		HookEntryName: spec,
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}

func formatBridgeCommand(bridgeBin string, event proto.AgentEventKind, endpoint string, timeoutSec int) string {
	parts := []string{
		shellQuote(bridgeBin),
		"--cli", string(proto.AgentKindAgy),
		"--event", string(event),
		"--endpoint", shellQuote(endpoint),
		"--token-env", HookTokenEnvVar,
		"--timeout", fmt.Sprintf("%ds", timeoutSec),
	}
	return strings.Join(parts, " ")
}

func shellQuote(s string) string {
	if s == "" {
		return "''"
	}
	safe := true
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '.' || c == '_' || c == '/' || c == ':' || c == '-' || c == '+') {
			safe = false
			break
		}
	}
	if safe {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func buildSessionEnv(spec agent.SessionLaunchSpec) (map[string]string, error) {
	env := make(map[string]string, len(spec.ExtraEnv)+7)
	for k, v := range spec.ExtraEnv {
		trimmedKey := strings.TrimSpace(k)
		if trimmedKey == "" || strings.ContainsAny(trimmedKey, "=\x00\r\n") {
			return nil, fmt.Errorf("invalid extra env key %q", k)
		}
		if strings.ContainsRune(v, '\x00') {
			return nil, fmt.Errorf("extra env %q value contains NUL byte", trimmedKey)
		}
		upper := strings.ToUpper(trimmedKey)
		switch upper {
		case "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY":
			return nil, fmt.Errorf("refusing proxy env mutation for %q (N10 invariant)", trimmedKey)
		case "AGY_DANGEROUSLY_SKIP_PERMISSIONS", "DANGEROUSLY_SKIP_PERMISSIONS":
			return nil, fmt.Errorf("forbidden env var %q: bypasses agy PreToolUse approval hooks", trimmedKey)
		case "AIRTTY_SESSION_ID",
			HookTokenEnvVar,
			"AIRTTY_WORKSPACE_ROOT",
			"AIRTTY_WORKSPACE_ID",
			"AIRTTY_NODE_ID",
			"AIRTTY_AGENT_KIND",
			"AIRTTY_AGENT_ADAPTER",
			"AIRTTY_BROKER_ENDPOINT":
			// Strip reserved AirTTY control env vars (case-insensitively) so
			// caller ExtraEnv can never spoof session/workspace/token identity,
			// even when optional spec fields are empty or running in L3 mode.
			continue
		}
		if containsForbiddenFlag(v) {
			return nil, fmt.Errorf("extra env %q contains forbidden flag %s", trimmedKey, ForbiddenSkipPermissionsFlag)
		}
		env[trimmedKey] = v
	}
	return env, nil
}

func containsForbiddenFlag(s string) bool {
	return strings.Contains(strings.ToLower(s), ForbiddenSkipPermissionsFlag)
}

func hasControlChars(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}

func containsWhitespace(s string) bool {
	for _, r := range s {
		if unicode.IsSpace(r) {
			return true
		}
	}
	return false
}

func validateLoopbackEndpoint(raw string) (string, error) {
	if hasControlChars(raw) {
		return "", errors.New("brokerEndpoint must not contain control characters")
	}
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("brokerEndpoint is required")
	}
	if strings.ContainsAny(s, "?#") {
		return "", errors.New("brokerEndpoint must not contain query or fragment")
	}
	u, err := url.Parse(s)
	if err != nil {
		// Omit raw URL from error text so malformed inputs containing user:pass@ cannot leak.
		return "", errors.New("invalid brokerEndpoint URL syntax")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", fmt.Errorf("brokerEndpoint scheme must be http or https, got %q", u.Scheme)
	}
	if u.User != nil {
		return "", errors.New("brokerEndpoint must not contain userinfo credentials")
	}
	if u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("brokerEndpoint must not contain query or fragment")
	}
	host := u.Hostname()
	if host == "" {
		return "", errors.New("brokerEndpoint host is required")
	}
	if strings.HasSuffix(u.Host, ":") {
		return "", errors.New("brokerEndpoint must not have an empty trailing port")
	}
	if portStr := u.Port(); portStr != "" {
		port, pErr := strconv.Atoi(portStr)
		if pErr != nil || port < 1 || port > 65535 {
			return "", fmt.Errorf("brokerEndpoint port %q must be between 1 and 65535", portStr)
		}
	}
	if !strings.EqualFold(host, "localhost") {
		addr, parseErr := netip.ParseAddr(host)
		if parseErr != nil || addr.Zone() != "" || !addr.Unmap().IsLoopback() {
			return "", fmt.Errorf("brokerEndpoint must target loopback (127.0.0.1, ::1, or localhost), got %q", host)
		}
	}
	return strings.TrimRight(u.String(), "/"), nil
}

// resolveWorkspaceRoot verifies workDir is an absolute, existing, non-symlink
// directory and returns its symlink-resolved canonical root (handling macOS
// /var -> /private/var cleanly).
func resolveWorkspaceRoot(workDir string) (string, error) {
	if strings.TrimSpace(workDir) == "" {
		return "", errors.New("workDir is required")
	}
	if strings.ContainsRune(workDir, '\x00') {
		return "", errors.New("workDir must not contain NUL bytes")
	}
	if !filepath.IsAbs(workDir) {
		return "", fmt.Errorf("workDir %q must be an absolute path", workDir)
	}
	cleaned := filepath.Clean(workDir)
	fi, err := os.Lstat(cleaned)
	if err != nil {
		return "", fmt.Errorf("stat workDir %q: %w", cleaned, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("refusing symlink workDir %q", cleaned)
	}
	if !fi.IsDir() {
		return "", fmt.Errorf("workDir %q is not a directory", cleaned)
	}
	resolved, err := filepath.EvalSymlinks(cleaned)
	if err != nil {
		return "", fmt.Errorf("resolve workDir %q: %w", cleaned, err)
	}
	return filepath.Clean(resolved), nil
}

type pluginDirState struct {
	root           string
	agentsDir      string
	pluginsDir     string
	airttyDir      string
	createdAgents  bool
	createdPlugins bool
	createdAirtty  bool
}

func ensurePluginDirs(canonicalRoot string) (pluginDirState, error) {
	st := pluginDirState{
		root:       canonicalRoot,
		agentsDir:  filepath.Join(canonicalRoot, agentsDirName),
		pluginsDir: filepath.Join(canonicalRoot, agentsDirName, pluginsDirName),
		airttyDir:  filepath.Join(canonicalRoot, agentsDirName, pluginsDirName, PluginDirName),
	}

	var err error
	if st.createdAgents, err = ensureDirNoSymlink(canonicalRoot, st.agentsDir, pluginDirPerm); err != nil {
		return pluginDirState{}, err
	}
	if st.createdPlugins, err = ensureDirNoSymlink(canonicalRoot, st.pluginsDir, pluginDirPerm); err != nil {
		if st.createdAgents {
			_ = removeDirIfEmptyNoSymlink(st.agentsDir)
		}
		return pluginDirState{}, err
	}
	if st.createdAirtty, err = ensureDirNoSymlink(canonicalRoot, st.airttyDir, pluginDirPerm); err != nil {
		if st.createdPlugins {
			_ = removeDirIfEmptyNoSymlink(st.pluginsDir)
		}
		if st.createdAgents {
			_ = removeDirIfEmptyNoSymlink(st.agentsDir)
		}
		return pluginDirState{}, err
	}
	return st, nil
}

func ensureDirNoSymlink(baseRoot, dir string, perm os.FileMode) (created bool, err error) {
	fi, err := os.Lstat(dir)
	if err == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return false, fmt.Errorf("refusing symlink directory %q", dir)
		}
		if !fi.IsDir() {
			return false, fmt.Errorf("path %q exists and is not a directory", dir)
		}
		resolved, rErr := filepath.EvalSymlinks(dir)
		if rErr != nil {
			return false, fmt.Errorf("resolve directory %q: %w", dir, rErr)
		}
		if !isStrictSubpath(baseRoot, resolved) {
			return false, fmt.Errorf("directory %q escapes workspace root %q", dir, baseRoot)
		}
		return false, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return false, fmt.Errorf("lstat directory %q: %w", dir, err)
	}
	if mkErr := os.Mkdir(dir, perm); mkErr != nil {
		if errors.Is(mkErr, os.ErrExist) {
			return ensureDirNoSymlink(baseRoot, dir, perm)
		}
		return false, fmt.Errorf("mkdir %q: %w", dir, mkErr)
	}
	fi, err = os.Lstat(dir)
	if err != nil {
		return false, fmt.Errorf("verify directory %q: %w", dir, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return false, fmt.Errorf("path %q became non-directory or symlink after creation", dir)
	}
	resolved, rErr := filepath.EvalSymlinks(dir)
	if rErr != nil {
		return false, fmt.Errorf("resolve created directory %q: %w", dir, rErr)
	}
	if !isStrictSubpath(baseRoot, resolved) {
		return false, fmt.Errorf("created directory %q escapes workspace root %q", dir, baseRoot)
	}
	return true, nil
}

func writeFileAtomicNoSymlink(dir, name string, data []byte, perm os.FileMode) error {
	if strings.ContainsAny(name, "/\\\x00") || name == "." || name == ".." {
		return fmt.Errorf("invalid file name %q", name)
	}
	target := filepath.Join(dir, name)
	if fi, err := os.Lstat(target); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("refusing to overwrite symlink %q", target)
		}
		if !fi.Mode().IsRegular() {
			return fmt.Errorf("refusing to overwrite non-regular file %q", target)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("lstat %q: %w", target, err)
	}

	tmp, err := os.CreateTemp(dir, ".airtty-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp file in %q: %w", dir, err)
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(perm); err != nil {
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Rename(tmpPath, target); err != nil {
		return fmt.Errorf("rename temp file to %q: %w", target, err)
	}
	success = true
	return nil
}

func cleanupPluginDirs(st pluginDirState) error {
	// Verify workspace root itself has not been swapped for a symlink mid-session.
	rootClean := filepath.Clean(st.root)
	if resolvedRoot, err := filepath.EvalSymlinks(rootClean); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("resolve workspace root %q during cleanup: %w", rootClean, err)
	} else if filepath.Clean(resolvedRoot) != rootClean {
		return fmt.Errorf("refusing cleanup across symlinked workspace root %q", rootClean)
	}
	// Re-verify no existing ancestor directory was swapped for a symlink during the session.
	airttyExists := true
	for _, d := range []string{st.agentsDir, st.pluginsDir, st.airttyDir} {
		fi, err := os.Lstat(d)
		if errors.Is(err, os.ErrNotExist) {
			if d == st.agentsDir {
				return nil
			}
			airttyExists = false
			break
		}
		if err != nil {
			return fmt.Errorf("lstat %q during cleanup: %w", d, err)
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("refusing cleanup across symlink %q", d)
		}
		if !fi.IsDir() {
			return fmt.Errorf("refusing cleanup of non-directory %q", d)
		}
	}

	var errs []error
	if airttyExists {
		resolved, err := filepath.EvalSymlinks(st.airttyDir)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("resolve %q during cleanup: %w", st.airttyDir, err)
		}
		if err == nil && !isStrictSubpath(st.root, resolved) {
			return fmt.Errorf("refusing cleanup: %q escapes workspace root %q", st.airttyDir, st.root)
		}

		for _, name := range []string{hooksConfigFile, pluginManifestFile} {
			p := filepath.Join(st.airttyDir, name)
			fi, lErr := os.Lstat(p)
			if errors.Is(lErr, os.ErrNotExist) {
				continue
			}
			if lErr != nil {
				errs = append(errs, fmt.Errorf("lstat %q: %w", p, lErr))
				continue
			}
			if fi.Mode()&os.ModeSymlink != 0 {
				errs = append(errs, fmt.Errorf("refusing to remove symlink %q", p))
				continue
			}
			if rErr := os.Remove(p); rErr != nil && !errors.Is(rErr, os.ErrNotExist) {
				errs = append(errs, fmt.Errorf("remove %q: %w", p, rErr))
			}
		}

		if err := removeDirIfEmptyNoSymlink(st.airttyDir); err != nil {
			errs = append(errs, err)
		}
	}
	// Remove .agents/plugins ONLY if it was created by us AND is completely empty
	// (never removes user plugins).
	if st.createdPlugins {
		if err := removeDirIfEmptyNoSymlink(st.pluginsDir); err != nil {
			errs = append(errs, err)
		}
	}
	// Remove .agents ONLY if it was created by us AND is completely empty
	// (never removes user .agents/hooks.json or other customizations).
	if st.createdAgents {
		if err := removeDirIfEmptyNoSymlink(st.agentsDir); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func removeDirIfEmptyNoSymlink(dir string) error {
	fi, err := os.Lstat(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("lstat %q: %w", dir, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("refusing to remove symlink directory %q", dir)
	}
	if !fi.IsDir() {
		return nil
	}
	if err := os.Remove(dir); err != nil {
		if errors.Is(err, os.ErrNotExist) || isDirNotEmptyErr(err) {
			return nil
		}
		return fmt.Errorf("remove directory %q: %w", dir, err)
	}
	return nil
}

func isDirNotEmptyErr(err error) bool {
	if errors.Is(err, syscall.ENOTEMPTY) || errors.Is(err, syscall.EEXIST) {
		return true
	}
	// Windows RemoveDirectory returns ERROR_DIR_NOT_EMPTY (145).
	if runtime.GOOS == "windows" {
		return errors.Is(err, syscall.Errno(145))
	}
	return false
}

func isStrictSubpath(base, target string) bool {
	rel, err := filepath.Rel(base, target)
	if err != nil {
		return false
	}
	if rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return false
	}
	return true
}

// --- Git info/exclude handling (standard repos & linked worktrees) ---

type gitExcludeTarget struct {
	commonDir   string
	infoDir     string
	excludePath string
}

type gitExcludeEdit struct {
	target              gitExcludeTarget
	shouldCleanup       bool
	createdInfoDir      bool
	createdExcludeFile  bool
	addedLeadingNewline bool
}

// resolveGitExcludeTarget locates the common git directory's info/exclude file.
// Returns (nil, nil) for non-git workspaces. Returns an error on symlink escapes
// or malformed .git pointer files.
func resolveGitExcludeTarget(canonicalRoot string) (*gitExcludeTarget, error) {
	dotGit := filepath.Join(canonicalRoot, ".git")
	fi, err := os.Lstat(dotGit)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("lstat .git: %w", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("refusing symlink .git at %q", dotGit)
	}

	var commonDir string
	if fi.IsDir() {
		resolved, rErr := filepath.EvalSymlinks(dotGit)
		if rErr != nil {
			return nil, fmt.Errorf("resolve .git: %w", rErr)
		}
		if !isStrictSubpath(canonicalRoot, resolved) {
			return nil, fmt.Errorf(".git %q escapes workspace root", dotGit)
		}
		commonDir = filepath.Clean(resolved)
	} else if fi.Mode().IsRegular() {
		gitDir, gErr := readWorktreeGitDir(canonicalRoot, dotGit)
		if gErr != nil {
			return nil, gErr
		}
		commonDir, gErr = resolveCommonGitDir(gitDir)
		if gErr != nil {
			return nil, gErr
		}
	} else {
		return nil, fmt.Errorf("unsupported .git file mode %s", fi.Mode())
	}

	infoDir := filepath.Join(commonDir, "info")
	if infoFI, iErr := os.Lstat(infoDir); iErr == nil {
		if infoFI.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("refusing symlink git info directory %q", infoDir)
		}
		if !infoFI.IsDir() {
			return nil, fmt.Errorf("git info path %q is not a directory", infoDir)
		}
		resolvedInfo, rErr := filepath.EvalSymlinks(infoDir)
		if rErr != nil {
			return nil, fmt.Errorf("resolve git info directory %q: %w", infoDir, rErr)
		}
		if filepath.Clean(resolvedInfo) != infoDir {
			return nil, fmt.Errorf("git info directory %q resolves outside common git dir %q", infoDir, commonDir)
		}
	} else if !errors.Is(iErr, os.ErrNotExist) {
		return nil, fmt.Errorf("lstat git info directory %q: %w", infoDir, iErr)
	}

	excludePath := filepath.Join(infoDir, "exclude")
	if exFI, eErr := os.Lstat(excludePath); eErr == nil {
		if exFI.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("refusing symlink git exclude file %q", excludePath)
		}
		if !exFI.Mode().IsRegular() {
			return nil, fmt.Errorf("git exclude path %q is not a regular file", excludePath)
		}
	} else if !errors.Is(eErr, os.ErrNotExist) {
		return nil, fmt.Errorf("lstat git exclude file %q: %w", excludePath, eErr)
	}

	return &gitExcludeTarget{
		commonDir:   commonDir,
		infoDir:     infoDir,
		excludePath: excludePath,
	}, nil
}

func readWorktreeGitDir(canonicalRoot, dotGitFile string) (string, error) {
	raw, err := readBoundedFile(dotGitFile, maxGitPointerBytes)
	if err != nil {
		return "", fmt.Errorf("read .git file: %w", err)
	}
	if bytes.IndexByte(raw, 0) >= 0 {
		return "", errors.New(".git pointer file contains NUL byte")
	}
	line, err := parseSingleLine(string(raw), ".git pointer file")
	if err != nil {
		return "", err
	}
	const prefix = "gitdir:"
	if !strings.HasPrefix(line, prefix) {
		return "", errors.New("malformed .git pointer file: missing 'gitdir:' prefix")
	}
	target := strings.TrimSpace(strings.TrimPrefix(line, prefix))
	if target == "" {
		return "", errors.New("malformed .git pointer file: empty gitdir path")
	}

	resolved, err := resolveSafeDirPointer(canonicalRoot, target, "gitdir")
	if err != nil {
		return "", err
	}
	if !looksLikeGitDir(resolved, true) {
		return "", fmt.Errorf("gitdir target %q does not appear to be a valid git directory", resolved)
	}
	return resolved, nil
}

func resolveCommonGitDir(gitDir string) (string, error) {
	commonPtr := filepath.Join(gitDir, "commondir")
	fi, err := os.Lstat(commonPtr)
	if errors.Is(err, os.ErrNotExist) {
		// Linked submodule or --separate-git-dir without commondir: requires HEAD.
		if !hasRegularFileNoSymlink(filepath.Join(gitDir, "HEAD")) {
			return "", fmt.Errorf("gitdir %q missing HEAD and commondir", gitDir)
		}
		return gitDir, nil
	}
	if err != nil {
		return "", fmt.Errorf("lstat commondir: %w", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("refusing symlink commondir file %q", commonPtr)
	}
	if !fi.Mode().IsRegular() {
		return "", fmt.Errorf("commondir %q is not a regular file", commonPtr)
	}
	raw, err := readBoundedFile(commonPtr, maxGitPointerBytes)
	if err != nil {
		return "", fmt.Errorf("read commondir: %w", err)
	}
	if bytes.IndexByte(raw, 0) >= 0 {
		return "", errors.New("commondir file contains NUL byte")
	}
	target, err := parseSingleLine(string(raw), "commondir")
	if err != nil {
		return "", err
	}
	target = strings.TrimSpace(target)
	if target == "" {
		return "", errors.New("commondir file is empty")
	}

	resolved, err := resolveSafeDirPointer(gitDir, target, "commondir")
	if err != nil {
		return "", err
	}
	if !looksLikeGitDir(resolved, false) {
		return "", fmt.Errorf("commondir target %q does not appear to be a valid git directory", resolved)
	}
	return resolved, nil
}

// resolveSafeDirPointer resolves a gitdir or commondir pointer while refusing
// symlinks along relative traversal segments and refusing symlinked targets or
// non-system intermediate symlinks on absolute targets.
func resolveSafeDirPointer(baseDir, rawTarget, label string) (string, error) {
	if strings.ContainsRune(rawTarget, '\x00') {
		return "", fmt.Errorf("%s contains NUL byte", label)
	}

	var candidate string
	if filepath.IsAbs(rawTarget) {
		candidate = normalizeSystemRootSymlink(filepath.Clean(rawTarget))
	} else {
		cur := filepath.Clean(baseDir)
		parts := strings.Split(filepath.ToSlash(rawTarget), "/")
		for _, part := range parts {
			switch part {
			case "", ".":
				continue
			case "..":
				cur = filepath.Dir(cur)
			default:
				next := filepath.Join(cur, part)
				fi, err := os.Lstat(next)
				if err != nil {
					return "", fmt.Errorf("lstat %s segment %q: %w", label, next, err)
				}
				if fi.Mode()&os.ModeSymlink != 0 {
					return "", fmt.Errorf("refusing symlink escape in %s path at %q", label, next)
				}
				cur = next
			}
		}
		candidate = cur
	}

	fi, err := os.Lstat(candidate)
	if err != nil {
		return "", fmt.Errorf("lstat %s %q: %w", label, candidate, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("refusing symlink %s target %q", label, candidate)
	}
	if !fi.IsDir() {
		return "", fmt.Errorf("%s target %q is not a directory", label, candidate)
	}
	resolved, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return "", fmt.Errorf("resolve %s %q: %w", label, candidate, err)
	}
	resolved = filepath.Clean(resolved)
	if resolved != candidate {
		return "", fmt.Errorf("refusing symlink escape in %s path %q (resolves to %q)", label, rawTarget, resolved)
	}
	return resolved, nil
}

// normalizeSystemRootSymlink maps macOS top-level OS aliases (/var -> /private/var,
// /tmp -> /private/tmp, /etc -> /private/etc) when the root alias actually
// points to private/<name>, so t.TempDir() paths verify cleanly without hiding
// any user-created symlink deeper in the path.
func normalizeSystemRootSymlink(p string) string {
	for _, root := range []string{"/var", "/tmp", "/etc"} {
		if p == root || strings.HasPrefix(p, root+"/") {
			if target, err := os.Readlink(root); err == nil {
				want := "private/" + strings.TrimPrefix(root, "/")
				if target == want || target == "/"+want {
					return "/private" + p
				}
			}
		}
	}
	return p
}

func looksLikeGitDir(dir string, allowCommonDirMarker bool) bool {
	if hasRegularFileNoSymlink(filepath.Join(dir, "HEAD")) {
		return true
	}
	if allowCommonDirMarker && hasRegularFileNoSymlink(filepath.Join(dir, "commondir")) {
		return true
	}
	if hasDirNoSymlink(filepath.Join(dir, "objects")) {
		return true
	}
	if filepath.Base(dir) == ".git" && hasDirNoSymlink(filepath.Join(dir, "info")) {
		return true
	}
	return false
}

func hasRegularFileNoSymlink(p string) bool {
	fi, err := os.Lstat(p)
	return err == nil && fi.Mode()&os.ModeSymlink == 0 && fi.Mode().IsRegular()
}

func hasDirNoSymlink(p string) bool {
	fi, err := os.Lstat(p)
	return err == nil && fi.Mode()&os.ModeSymlink == 0 && fi.IsDir()
}

func parseSingleLine(content, label string) (string, error) {
	lines := strings.Split(content, "\n")
	if len(lines) == 0 {
		return "", fmt.Errorf("%s is empty", label)
	}
	first := strings.TrimSuffix(lines[0], "\r")
	for _, extra := range lines[1:] {
		if strings.TrimSpace(strings.TrimSuffix(extra, "\r")) != "" {
			return "", fmt.Errorf("malformed %s: unexpected trailing lines", label)
		}
	}
	if strings.TrimSpace(first) == "" {
		return "", fmt.Errorf("%s is empty", label)
	}
	return first, nil
}

func readBoundedFile(path string, maxBytes int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("file %q exceeds %d byte limit", path, maxBytes)
	}
	return data, nil
}

func managedExcludeBlock() string {
	return excludeMarkerBegin + "\n" + excludeEntry + "\n" + excludeMarkerEnd + "\n"
}

func findManagedExcludeBlock(data string) (start, end int, found bool) {
	// Support both LF and CRLF variants of our managed marker block.
	// Advance past inline mentions that do not start/end on line boundaries.
	for _, block := range []string{
		excludeMarkerBegin + "\n" + excludeEntry + "\n" + excludeMarkerEnd + "\n",
		excludeMarkerBegin + "\n" + excludeEntry + "\n" + excludeMarkerEnd,
		excludeMarkerBegin + "\r\n" + excludeEntry + "\r\n" + excludeMarkerEnd + "\r\n",
		excludeMarkerBegin + "\r\n" + excludeEntry + "\r\n" + excludeMarkerEnd,
	} {
		offset := 0
		for offset <= len(data)-len(block) {
			rel := strings.Index(data[offset:], block)
			if rel < 0 {
				break
			}
			idx := offset + rel
			offset = idx + 1
			if idx > 0 && data[idx-1] != '\n' {
				continue
			}
			endIdx := idx + len(block)
			if endIdx < len(data) && !strings.HasSuffix(block, "\n") && data[endIdx] != '\n' && data[endIdx] != '\r' {
				continue
			}
			return idx, endIdx, true
		}
	}
	return 0, 0, false
}

func hasBareExcludeEntry(data string) bool {
	for _, rawLine := range strings.Split(data, "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(rawLine, "\r"))
		if line == excludeEntry || line == "/"+excludeEntry {
			return true
		}
	}
	return false
}

func ensureGitExcludeBlock(target *gitExcludeTarget) (gitExcludeEdit, error) {
	rec := gitExcludeEdit{target: *target}

	if _, err := verifyGitDirAncestorsNoSymlink(*target, true); err != nil {
		return rec, err
	}
	if fi, err := os.Lstat(target.infoDir); errors.Is(err, os.ErrNotExist) {
		if mkErr := os.Mkdir(target.infoDir, pluginDirPerm); mkErr != nil {
			if !errors.Is(mkErr, os.ErrExist) {
				return rec, fmt.Errorf("mkdir %q: %w", target.infoDir, mkErr)
			}
			rfi, lErr := os.Lstat(target.infoDir)
			if lErr != nil {
				return rec, fmt.Errorf("lstat %q after mkdir race: %w", target.infoDir, lErr)
			}
			if rfi.Mode()&os.ModeSymlink != 0 || !rfi.IsDir() {
				return rec, fmt.Errorf("refusing non-directory or symlink %q", target.infoDir)
			}
		} else {
			rec.createdInfoDir = true
		}
	} else if err != nil {
		return rec, err
	} else if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return rec, fmt.Errorf("refusing non-directory or symlink %q", target.infoDir)
	}

	var existing []byte
	filePerm := os.FileMode(pluginFilePerm)
	if fi, err := os.Lstat(target.excludePath); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return rec, fmt.Errorf("refusing non-regular or symlink %q", target.excludePath)
		}
		filePerm = fi.Mode().Perm()
		if filePerm == 0 {
			filePerm = pluginFilePerm
		}
		existing, err = readBoundedFile(target.excludePath, maxExcludeBytes)
		if err != nil {
			return rec, err
		}
	} else if errors.Is(err, os.ErrNotExist) {
		rec.createdExcludeFile = true
	} else {
		return rec, err
	}

	content := string(existing)
	if _, _, found := findManagedExcludeBlock(content); found {
		// Already managed by AirTTY: idempotent no-op write, still clean up our
		// managed block on Cleanup (also handles crash recovery cleanly).
		rec.shouldCleanup = true
		return rec, nil
	}
	if hasBareExcludeEntry(content) {
		// Pre-existing user-authored entry outside our marker block: never mutate
		// and never remove on Cleanup.
		rec.shouldCleanup = false
		return rec, nil
	}

	var updated strings.Builder
	updated.Grow(len(content) + len(managedExcludeBlock()) + 1)
	updated.WriteString(content)
	if len(content) > 0 && !strings.HasSuffix(content, "\n") {
		updated.WriteByte('\n')
		rec.addedLeadingNewline = true
	}
	updated.WriteString(managedExcludeBlock())

	if err := writeFileAtomicNoSymlink(target.infoDir, "exclude", []byte(updated.String()), filePerm); err != nil {
		if rec.createdInfoDir {
			_ = removeDirIfEmptyNoSymlink(target.infoDir)
		}
		return rec, err
	}
	rec.shouldCleanup = true
	return rec, nil
}

func verifyGitDirAncestorsNoSymlink(target gitExcludeTarget, requireInfo bool) (infoExists bool, err error) {
	commonClean := filepath.Clean(target.commonDir)
	commonFI, err := os.Lstat(commonClean)
	if errors.Is(err, os.ErrNotExist) {
		if requireInfo {
			return false, fmt.Errorf("common git dir %q no longer exists", commonClean)
		}
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("lstat common git dir %q: %w", commonClean, err)
	}
	if commonFI.Mode()&os.ModeSymlink != 0 || !commonFI.IsDir() {
		return false, fmt.Errorf("refusing symlink or non-directory common git dir %q", commonClean)
	}
	resolvedCommon, err := filepath.EvalSymlinks(commonClean)
	if err != nil {
		return false, fmt.Errorf("resolve common git dir %q: %w", commonClean, err)
	}
	if filepath.Clean(resolvedCommon) != commonClean {
		return false, fmt.Errorf("refusing symlink ancestor in common git dir %q (resolves to %q)", commonClean, resolvedCommon)
	}

	infoClean := filepath.Clean(target.infoDir)
	infoFI, err := os.Lstat(infoClean)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("lstat %q: %w", infoClean, err)
	}
	if infoFI.Mode()&os.ModeSymlink != 0 || !infoFI.IsDir() {
		return false, fmt.Errorf("refusing symlink or non-directory %q", infoClean)
	}
	resolvedInfo, err := filepath.EvalSymlinks(infoClean)
	if err != nil {
		return false, fmt.Errorf("resolve %q: %w", infoClean, err)
	}
	if filepath.Clean(resolvedInfo) != infoClean {
		return false, fmt.Errorf("refusing symlink escape in git info dir %q (resolves to %q)", infoClean, resolvedInfo)
	}
	return true, nil
}

func removeGitExcludeBlock(rec gitExcludeEdit) error {
	if !rec.shouldCleanup {
		return nil
	}
	infoExists, err := verifyGitDirAncestorsNoSymlink(rec.target, false)
	if err != nil {
		return fmt.Errorf("git exclude cleanup: %w", err)
	}
	if !infoExists {
		return nil
	}

	exFI, err := os.Lstat(rec.target.excludePath)
	if errors.Is(err, os.ErrNotExist) {
		if rec.createdInfoDir {
			return removeDirIfEmptyNoSymlink(rec.target.infoDir)
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("lstat %q: %w", rec.target.excludePath, err)
	}
	if exFI.Mode()&os.ModeSymlink != 0 || !exFI.Mode().IsRegular() {
		return fmt.Errorf("refusing symlink or non-regular %q during exclude cleanup", rec.target.excludePath)
	}

	existing, err := readBoundedFile(rec.target.excludePath, maxExcludeBytes)
	if err != nil {
		return err
	}
	content := string(existing)
	start, end, found := findManagedExcludeBlock(content)
	if !found {
		return nil
	}

	prefix := content[:start]
	suffix := content[end:]
	// If we inserted a separating newline solely because the original file did
	// not end with '\n', and nothing follows our block, strip that exact newline
	// so pre-existing user content is restored byte-for-byte.
	if rec.addedLeadingNewline && suffix == "" && strings.HasSuffix(prefix, "\n") {
		prefix = prefix[:len(prefix)-1]
	}
	restored := prefix + suffix

	if restored == "" && rec.createdExcludeFile {
		if err := os.Remove(rec.target.excludePath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove %q: %w", rec.target.excludePath, err)
		}
		if rec.createdInfoDir {
			return removeDirIfEmptyNoSymlink(rec.target.infoDir)
		}
		return nil
	}

	perm := exFI.Mode().Perm()
	if perm == 0 {
		perm = pluginFilePerm
	}
	return writeFileAtomicNoSymlink(rec.target.infoDir, "exclude", []byte(restored), perm)
}

// --- Inbound protojson (camelCase) -> Canonical proto.AgentEvent ---

type inboundPayload struct {
	ConversationID        string          `json:"conversationId"`
	WorkspacePaths        []string        `json:"workspacePaths"`
	TranscriptPath        string          `json:"transcriptPath"`
	ArtifactDirectoryPath string          `json:"artifactDirectoryPath"`
	ModelName             string          `json:"modelName"`
	LastUserInput         string          `json:"lastUserInput"`
	HookEventName         string          `json:"hookEventName"`
	Cwd                   string          `json:"cwd"`
	ToolCall              *inboundTool    `json:"toolCall"`
	StepIdx               *int64          `json:"stepIdx"`
	Error                 string          `json:"error"`
	InvocationNum         *int64          `json:"invocationNum"`
	InitialNumSteps       *int64          `json:"initialNumSteps"`
	ExecutionNum          *int64          `json:"executionNum"`
	TerminationReason     string          `json:"terminationReason"`
	FullyIdle             *bool           `json:"fullyIdle"`
	ContinuationActive    *bool           `json:"continuationActive"`
	Prompt                string          `json:"prompt"`
	UserPrompt            string          `json:"userPrompt"`
	RawExtraIgnored       json.RawMessage `json:"-"`
}

type inboundTool struct {
	ID   string         `json:"id"`
	Name string         `json:"name"`
	Args map[string]any `json:"args"`
}

// TranslateInbound decodes an Antigravity CLI camelCase protojson hook payload
// and emits a strictly canonical proto.AgentEvent (zero vendor field leakage).
//
// Supported hooks (hooks.md): SessionStart, PreToolUse, PostToolUse,
// PreInvocation, PostInvocation, Stop; plus UserPromptSubmit mapped to
// canonical turn.working for caller parity.
func (a *Adapter) TranslateInbound(raw []byte, kind agent.InboundKind) (*proto.AgentEvent, error) {
	if !kind.Valid() {
		return nil, fmt.Errorf("invalid inbound kind %q", kind)
	}
	if len(raw) > maxInboundBytes {
		return nil, fmt.Errorf("inbound payload exceeds %d byte limit", maxInboundBytes)
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, errors.New("empty inbound payload")
	}
	if !utf8.Valid(trimmed) {
		return nil, errors.New("inbound payload must be valid UTF-8")
	}
	if trimmed[0] != '{' {
		return nil, errors.New("inbound payload must be a JSON object")
	}

	var p inboundPayload
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(&p); err != nil {
		return nil, fmt.Errorf("decode agy protojson payload: %w", err)
	}
	// Reject trailing non-whitespace tokens after the top-level object.
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, errors.New("unexpected trailing data after JSON object")
	}

	if hasControlChars(p.ConversationID) {
		return nil, errors.New("conversationId must not contain control characters")
	}
	sessionID := strings.TrimSpace(p.ConversationID)
	if sessionID == "" {
		return nil, errors.New("missing required camelCase field conversationId")
	}
	if len(sessionID) > maxConversationIDBytes {
		return nil, fmt.Errorf("conversationId exceeds %d byte limit", maxConversationIDBytes)
	}

	hookName := strings.TrimSpace(p.HookEventName)
	nowMs := a.now().UnixMilli()
	if nowMs <= 0 {
		nowMs = time.Now().UnixMilli()
	}

	var ev proto.AgentEvent
	switch kind {
	case agent.InboundApprovalRequest, agent.InboundToolBefore:
		if hookName != "" && hookName != "PreToolUse" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		var err error
		ev, err = a.translatePreToolUse(sessionID, p, nowMs)
		if err != nil {
			return nil, err
		}

	case agent.InboundToolAfter:
		if hookName != "" && hookName != "PostToolUse" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		var err error
		ev, err = translatePostToolUse(sessionID, p, nowMs)
		if err != nil {
			return nil, err
		}

	case agent.InboundSessionStart:
		if hookName != "" && hookName != "SessionStart" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		ev = proto.AgentEvent{
			EventID:          deterministicEventID("session", sessionID, "0"),
			SessionID:        sessionID,
			Seq:              0,
			Kind:             proto.EventSessionStarted,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateIdle,
			SummaryRedacted:  "session started",
			OccurredAtUnixMs: nowMs,
		}

	case agent.InboundTurnStart:
		if hookName != "" && hookName != "PreInvocation" && hookName != "PostInvocation" && hookName != "UserPromptSubmit" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		seq, err := extractNonNegativeSeq(p.InvocationNum, p.StepIdx)
		if err != nil {
			return nil, err
		}
		promptText := firstNonEmpty(p.LastUserInput, p.Prompt, p.UserPrompt)
		summary := proto.RedactPreview(promptText, proto.DefaultMaxSummaryRunes)
		if summary == "" {
			summary = "turn working"
		}
		tag := "turn"
		if hookName != "" {
			tag = strings.ToLower(hookName)
		}
		ev = proto.AgentEvent{
			EventID:          deterministicEventID(tag, sessionID, fmt.Sprintf("%d:%s", seq, promptText)),
			SessionID:        sessionID,
			Seq:              seq,
			Kind:             proto.EventTurnWorking,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateThinking,
			SummaryRedacted:  summary,
			OccurredAtUnixMs: nowMs,
		}

	case agent.InboundTurnStop:
		if hookName != "" && hookName != "Stop" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		var err error
		ev, err = translateStop(sessionID, p, nowMs)
		if err != nil {
			return nil, err
		}

	case agent.InboundError:
		if hookName != "" && hookName != "Stop" && hookName != "PostToolUse" && hookName != "Error" {
			return nil, fmt.Errorf("hookEventName %q does not match inbound kind %q", hookName, kind)
		}
		seq, err := extractNonNegativeSeq(p.ExecutionNum, p.StepIdx, p.InvocationNum)
		if err != nil {
			return nil, err
		}
		errSummary := proto.RedactPreview(firstNonEmpty(p.Error, normalizeTerminationReason(p.TerminationReason), "turn failed"), proto.DefaultMaxSummaryRunes)
		ev = proto.AgentEvent{
			EventID:          deterministicEventID("error", sessionID, fmt.Sprintf("%d:%s", seq, p.Error)),
			SessionID:        sessionID,
			Seq:              seq,
			Kind:             proto.EventTurnFailed,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateError,
			SummaryRedacted:  errSummary,
			OccurredAtUnixMs: nowMs,
		}

	default:
		return nil, fmt.Errorf("unsupported inbound kind %q for agy adapter", kind)
	}

	if err := ev.Validate(); err != nil {
		return nil, fmt.Errorf("canonical event validation failed: %w", err)
	}
	return &ev, nil
}

func (a *Adapter) translatePreToolUse(sessionID string, p inboundPayload, nowMs int64) (proto.AgentEvent, error) {
	if p.ToolCall == nil {
		return proto.AgentEvent{}, errors.New("PreToolUse requires toolCall")
	}
	if hasControlChars(p.ToolCall.ID) {
		return proto.AgentEvent{}, errors.New("toolCall.id must not contain control characters")
	}
	callID := strings.TrimSpace(p.ToolCall.ID)
	if callID == "" {
		return proto.AgentEvent{}, errors.New("PreToolUse requires toolCall.id")
	}
	if len(callID) > maxToolCallIDBytes {
		return proto.AgentEvent{}, fmt.Errorf("toolCall.id exceeds %d byte limit", maxToolCallIDBytes)
	}
	toolName, err := normalizeToolName(p.ToolCall.Name)
	if err != nil {
		return proto.AgentEvent{}, err
	}
	seq, err := extractNonNegativeSeq(p.StepIdx)
	if err != nil {
		return proto.AgentEvent{}, err
	}

	actionKind, riskLevel, policyTier, ruleID := a.classifyTool(toolName)
	rawCmd := extractStringArg(p.ToolCall.Args, commandArgKeys)
	rawTargetPath := extractStringArg(p.ToolCall.Args, targetPathArgKeys)
	wsRoot := firstNonEmpty(append([]string{p.Cwd}, p.WorkspacePaths...)...)
	// Promote whenever PolicyEngine returns a stricter tier than the manifest
	// (e.g. secret-path reads Tier A -> Tier B, destructive commands or outside-
	// workspace writes -> Tier C), inspecting raw unredacted inputs and never
	// weakening manifest Tier B/C risk rules.
	if a.policy != nil {
		verdict := a.policy.Evaluate(toolName, rawCmd, rawTargetPath, strings.TrimSpace(wsRoot), nil)
		vRank := policyTierRank(verdict.Tier)
		mRank := policyTierRank(policyTier)
		if vRank > mRank {
			policyTier = verdict.Tier
			ruleID = verdict.RuleID
			if verdict.RiskLevel.Rank() > riskLevel.Rank() {
				riskLevel = verdict.RiskLevel
			}
		} else if vRank == mRank && verdict.RiskLevel.Rank() > riskLevel.Rank() {
			riskLevel = verdict.RiskLevel
			if verdict.RuleID != "" {
				ruleID = verdict.RuleID
			}
		}
	}
	targetPath := extractTargetPath(p.ToolCall.Args)
	cmdPreview := extractCommandPreview(toolName, actionKind, targetPath, p.ToolCall.Args)

	summaryRaw := toolName
	if cmdPreview != "" {
		if strings.HasPrefix(cmdPreview, toolName+" ") {
			summaryRaw = cmdPreview
		} else {
			summaryRaw = toolName + ": " + cmdPreview
		}
	} else if targetPath != "" {
		summaryRaw = toolName + ": " + targetPath
	}

	env := &proto.ApprovalEnvelope{
		ApprovalID:             callID,
		SessionID:              sessionID,
		AgentKind:              proto.AgentKindAgy,
		ToolName:               toolName,
		ActionKind:             actionKind,
		CommandPreviewRedacted: cmdPreview,
		TargetPath:             targetPath,
		RiskLevel:              riskLevel,
		PolicyTier:             policyTier,
		PolicyRuleID:           ruleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        nowMs,
		ExpiresAtUnixMs:        nowMs + proto.DefaultApprovalTTLMs,
	}
	return proto.AgentEvent{
		EventID:          deterministicEventID("pre", sessionID, callID),
		SessionID:        sessionID,
		Seq:              seq,
		Kind:             proto.EventApprovalRequested,
		AgentKind:        proto.AgentKindAgy,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateWaitingApproval,
		SummaryRedacted:  proto.RedactPreview(summaryRaw, proto.DefaultMaxSummaryRunes),
		OccurredAtUnixMs: nowMs,
		Approval:         env,
	}, nil
}

func translatePostToolUse(sessionID string, p inboundPayload, nowMs int64) (proto.AgentEvent, error) {
	if p.ToolCall == nil {
		return proto.AgentEvent{}, errors.New("PostToolUse requires toolCall")
	}
	toolName, err := normalizeToolName(p.ToolCall.Name)
	if err != nil {
		return proto.AgentEvent{}, err
	}
	seq, err := extractNonNegativeSeq(p.StepIdx)
	if err != nil {
		return proto.AgentEvent{}, err
	}
	callKey := strings.TrimSpace(p.ToolCall.ID)
	if callKey == "" {
		callKey = fmt.Sprintf("%d:%s", seq, toolName)
	}

	var summary string
	if errText := strings.TrimSpace(p.Error); errText != "" {
		summary = proto.RedactPreview(toolName+" failed: "+errText, proto.DefaultMaxSummaryRunes)
	} else {
		summary = proto.RedactPreview(toolName+" completed", proto.DefaultMaxSummaryRunes)
	}

	return proto.AgentEvent{
		EventID:          deterministicEventID("post", sessionID, callKey),
		SessionID:        sessionID,
		Seq:              seq,
		Kind:             proto.EventTurnWorking,
		AgentKind:        proto.AgentKindAgy,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateThinking,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: nowMs,
	}, nil
}

func translateStop(sessionID string, p inboundPayload, nowMs int64) (proto.AgentEvent, error) {
	seq, err := extractNonNegativeSeq(p.ExecutionNum, p.StepIdx)
	if err != nil {
		return proto.AgentEvent{}, err
	}
	reason := normalizeTerminationReason(p.TerminationReason)
	errText := strings.TrimSpace(p.Error)

	failed := errText != ""
	switch reason {
	case "ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED":
		failed = true
	}

	if failed {
		rawSummary := "turn failed"
		if errText != "" {
			rawSummary = "turn failed: " + errText
		} else if reason != "" {
			rawSummary = "turn failed (" + strings.ToLower(reason) + ")"
		}
		return proto.AgentEvent{
			EventID:          deterministicEventID("stop", sessionID, fmt.Sprintf("%d:%s:%s", seq, reason, errText)),
			SessionID:        sessionID,
			Seq:              seq,
			Kind:             proto.EventTurnFailed,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateError,
			SummaryRedacted:  proto.RedactPreview(rawSummary, proto.DefaultMaxSummaryRunes),
			OccurredAtUnixMs: nowMs,
		}, nil
	}

	summary := "turn completed"
	if reason == "USER_CANCELED" {
		summary = "turn canceled by user"
	} else if reason != "" && reason != "NO_TOOL_CALL" {
		summary = proto.RedactPreview("turn completed ("+strings.ToLower(reason)+")", proto.DefaultMaxSummaryRunes)
	}
	return proto.AgentEvent{
		EventID:          deterministicEventID("stop", sessionID, fmt.Sprintf("%d:%s", seq, reason)),
		SessionID:        sessionID,
		Seq:              seq,
		Kind:             proto.EventTurnCompleted,
		AgentKind:        proto.AgentKindAgy,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateTurnDone,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: nowMs,
	}, nil
}

func (a *Adapter) classifyTool(toolName string) (actionKind string, risk proto.RiskLevel, tier proto.PolicyTier, ruleID string) {
	for _, r := range a.riskRules {
		if r.pattern.MatchString(toolName) {
			ak := r.rule.ActionKind
			if ak == "" {
				ak = inferActionKind(toolName)
			}
			return ak, r.rule.RiskLevel, r.rule.PolicyTier, r.rule.RuleID
		}
	}
	return inferActionKind(toolName), proto.RiskMedium, proto.PolicyTierBAsk, defaultRuleID
}

func policyTierRank(t proto.PolicyTier) int {
	switch t {
	case proto.PolicyTierAAuto:
		return 1
	case proto.PolicyTierBAsk:
		return 2
	case proto.PolicyTierCEscalate:
		return 3
	default:
		// Fail closed on unrecognized policy tiers.
		return 4
	}
}

func inferActionKind(toolName string) string {
	switch toolName {
	case "run_command", "send_command_input", "command_status", "bash", "sh", "zsh", "shell":
		return "shell"
	case "read_file", "view_file", "view_file_outline", "view_code_item", "read_resource", "list_resources":
		return "read"
	case "grep_search", "find_by_name", "list_dir":
		return "search"
	case "edit_file", "write_file", "write_to_file", "replace_file_content", "multi_replace_file_content", "delete_file", "apply_patch":
		return "edit"
	case "search_web", "read_url_content":
		return "network"
	}
	if strings.HasPrefix(toolName, "browser_") {
		return "network"
	}
	return "other"
}

func normalizeToolName(raw string) (string, error) {
	if hasControlChars(raw) {
		return "", errors.New("toolCall.name must not contain control characters")
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("toolCall.name is required")
	}
	if len(trimmed) > maxToolNameBytes+len(cortexStepPrefix) {
		return "", fmt.Errorf("toolCall.name exceeds %d byte limit", maxToolNameBytes)
	}
	low := strings.ToLower(trimmed)
	low = strings.TrimPrefix(low, cortexStepPrefix)
	low = strings.TrimSpace(low)
	if low == "" {
		return "", errors.New("toolCall.name is empty after removing CORTEX_STEP_TYPE_ prefix")
	}
	if len(low) > maxToolNameBytes {
		return "", fmt.Errorf("toolCall.name exceeds %d byte limit", maxToolNameBytes)
	}
	return low, nil
}

func normalizeTerminationReason(raw string) string {
	s := strings.ToUpper(strings.TrimSpace(raw))
	s = strings.TrimPrefix(s, "EXECUTOR_TERMINATION_REASON_")
	return s
}

func extractNonNegativeSeq(candidates ...*int64) (int64, error) {
	for _, c := range candidates {
		if c == nil {
			continue
		}
		if *c < 0 {
			return 0, fmt.Errorf("sequence index must be non-negative, got %d", *c)
		}
		return *c, nil
	}
	return 0, nil
}

var (
	commandArgKeys = []string{
		"CommandLine", "commandLine", "command_line",
		"Command", "command", "cmd",
		"Input", "input",
		"Script", "script",
	}
	targetPathArgKeys = []string{
		"Path", "path",
		"TargetFile", "targetFile", "target_file",
		"AbsolutePath", "absolutePath", "absolute_path",
		"FilePath", "filePath", "file_path",
		"File", "file",
		"DirectoryPath", "directoryPath", "directory_path",
		"SearchPath", "searchPath", "search_path",
		"ScriptPath", "scriptPath", "script_path",
	}
	networkArgKeys = []string{
		"Url", "url", "URL", "query", "Query",
	}
)

func extractStringArg(args map[string]any, keys []string) string {
	if len(args) == 0 {
		return ""
	}
	for _, k := range keys {
		if v, ok := args[k]; ok {
			if s, isStr := v.(string); isStr && strings.TrimSpace(s) != "" {
				return s
			}
		}
	}
	return ""
}

func extractTargetPath(args map[string]any) string {
	raw := extractStringArg(args, targetPathArgKeys)
	if raw == "" {
		return ""
	}
	return proto.RedactPreview(raw, maxTargetPathRunes)
}

// extractCommandPreview builds a redacted preview without ever copying raw
// file contents (e.g. write_file Content or edit_file Target/Replacement) into
// canonical protocol events or notifications.
func extractCommandPreview(toolName, actionKind, targetPath string, args map[string]any) string {
	if rawCmd := extractStringArg(args, commandArgKeys); rawCmd != "" {
		return proto.RedactPreview(rawCmd, proto.DefaultMaxPreviewRunes)
	}
	if actionKind == "network" || actionKind == "search" {
		if rawNet := extractStringArg(args, networkArgKeys); rawNet != "" {
			return proto.RedactPreview(rawNet, proto.DefaultMaxPreviewRunes)
		}
	}
	if actionKind == "edit" || actionKind == "read" {
		if targetPath != "" {
			return proto.RedactPreview(toolName+" "+targetPath, proto.DefaultMaxPreviewRunes)
		}
	}
	return ""
}

func deterministicEventID(prefix, sessionID, discriminator string) string {
	h := sha256.New()
	_, _ = h.Write([]byte(prefix))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(sessionID))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(discriminator))
	return "agy-" + prefix + "-" + hex.EncodeToString(h.Sum(nil))[:16]
}

// --- Canonical proto.ApprovalDecision -> agy PreToolUse stdout JSON ---

// preToolUseOutput strictly matches the official agy PreToolUse stdout JSON
// contract in agy-customizations/docs/hooks.md.
type preToolUseOutput struct {
	Decision            string   `json:"decision"`
	Reason              string   `json:"reason,omitempty"`
	PermissionOverrides []string `json:"permissionOverrides,omitempty"`
}

// TranslateDecision renders a canonical approval decision into agy's official
// PreToolUse stdout JSON and process exit code:
//   - Exit 0 with structured {"decision":"allow"|"deny","reason":...} for valid decisions.
//   - Exit 2 with fail-closed {"decision":"deny","reason":...} and a non-nil error
//     for any invalid, mismatched, or contradictory input.
//
// Workspace-scoped grants are enforced authoritatively by AirTTY's PolicyEngine
// rather than emitting agy permissionOverrides strings, ensuring hardcoded
// Tier C blocks can never be bypassed.
func (a *Adapter) TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) ([]byte, int, error) {
	if err := envelope.Validate(); err != nil {
		return failClosedDeny("invalid approval envelope"), ExitCodeFailClosed, fmt.Errorf("invalid envelope: %w", err)
	}
	if envelope.AgentKind != proto.AgentKindAgy {
		return failClosedDeny("approval envelope agentKind mismatch"), ExitCodeFailClosed, fmt.Errorf("expected agentKind %q, got %q", proto.AgentKindAgy, envelope.AgentKind)
	}
	if err := decision.Validate(); err != nil {
		return failClosedDeny("invalid approval decision"), ExitCodeFailClosed, fmt.Errorf("invalid decision: %w", err)
	}
	if decision.ApprovalID != envelope.ApprovalID {
		return failClosedDeny("approvalId mismatch between envelope and decision"), ExitCodeFailClosed, fmt.Errorf("decision approvalId %q does not match envelope approvalId %q", decision.ApprovalID, envelope.ApprovalID)
	}
	if decision.Allow {
		switch envelope.Status {
		case proto.ApprovalDenied, proto.ApprovalExpired, proto.ApprovalSuperseded:
			return failClosedDeny("cannot allow terminal non-approved envelope"), ExitCodeFailClosed, fmt.Errorf("cannot allow envelope with status %q", envelope.Status)
		}
		if (decision.Source == proto.DecisionAutoPolicy || envelope.Status == proto.ApprovalAutoApproved) && envelope.PolicyTier == proto.PolicyTierCEscalate {
			return failClosedDeny("Tier C action cannot be auto-approved"), ExitCodeFailClosed, errors.New("auto_policy/auto_approved cannot allow tier_c_escalate envelope")
		}
		if decision.DecidedAtUnixMs >= envelope.ExpiresAtUnixMs {
			return failClosedDeny("approval decision arrived after expiration"), ExitCodeFailClosed, errors.New("decision decidedAtUnixMs is at or past envelope expiresAtUnixMs")
		}
		if envelope.Status == proto.ApprovalPending && a.now().UnixMilli() >= envelope.ExpiresAtUnixMs {
			return failClosedDeny("approval envelope has expired"), ExitCodeFailClosed, errors.New("pending approval envelope has expired")
		}
		return EncodePreToolUseDecision(DecisionAllow, decision.Reason)
	}

	reason := strings.TrimSpace(decision.Reason)
	if reason == "" {
		if decision.Source == proto.DecisionTimeoutDeny {
			reason = "approval timed out; denied fail-closed by AirTTY"
		} else {
			reason = "denied by AirTTY policy or user"
		}
	}
	return EncodePreToolUseDecision(DecisionDeny, reason)
}

// EncodePreToolUseDecision encodes any of the four official agy PreToolUse
// decision values ("allow", "deny", "ask", "force_ask") into compact stdout JSON.
// Unrecognized decisions fail closed with exit code 2 and a "deny" payload.
func EncodePreToolUseDecision(decision, reason string) ([]byte, int, error) {
	switch decision {
	case DecisionAllow, DecisionDeny, DecisionAsk, DecisionForceAsk:
	default:
		return failClosedDeny("unsupported agy PreToolUse decision"), ExitCodeFailClosed, fmt.Errorf("invalid agy decision %q: want allow, deny, ask, or force_ask", decision)
	}
	out := preToolUseOutput{
		Decision: decision,
		Reason:   proto.RedactPreview(strings.TrimSpace(reason), proto.DefaultMaxSummaryRunes),
	}
	body, err := json.Marshal(out)
	if err != nil {
		return failClosedDeny("marshal decision failed"), ExitCodeFailClosed, fmt.Errorf("marshal agy decision: %w", err)
	}
	return body, ExitCodeDecision, nil
}

func failClosedDeny(reason string) []byte {
	out := preToolUseOutput{
		Decision: DecisionDeny,
		Reason:   proto.RedactPreview(reason, proto.DefaultMaxSummaryRunes),
	}
	body, err := json.Marshal(out)
	if err != nil {
		return []byte(`{"decision":"deny","reason":"fail-closed internal error"}`)
	}
	return body
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
