// Package gemini implements the isolated, pure-stdlib thin AgentAdapter for
// Google Gemini CLI (`gemini`, verified against local Homebrew `0.68.0` at
// `/opt/homebrew/bin/gemini` and its bundled docs/runtime schema).
//
// Upstream Deprecation Notice:
//
//	Homebrew `gemini-cli` (`0.68.0`) was deprecated on `2026-06-18` and is
//	scheduled to be disabled on `2026-12-18` (`because: :unsupported`),
//	replaced upstream by `antigravity-cli` (`agy`). AirTTY keeps this thin
//	adapter isolated so existing Gemini CLI installations continue working
//	while preferring `agy` for new setups.
//
// Critical Gemini CLI Runtime Facts (verified in `gemini-cli 0.68.0`):
//   - Only `type: "command"` hooks are supported (no native HTTP hooks).
//   - Hook `timeout` is in MILLISECONDS (`DEFAULT_HOOK_TIMEOUT = 60000` ms = 60s),
//     NOT seconds. Passing `600` sets a 0.6s timeout! `manifest.json` declares
//     `timeoutUnit: "ms"` and `PrepareSession` emits `300000`–`600000` ms for
//     remote blocking approvals.
//   - On hook timeout, `gemini-cli 0.68.0` resolves with `output: undefined` and
//     continues execution (fail-open). `airtty-hook-bridge` enforces a local
//     deadline returning fail-closed exit `2` + deny JSON before the hook timer
//     expires, and broker/daemon timeouts should sit strictly below the CLI ms
//     timeout.
//   - `.gemini/settings.local.json` is NOT natively supported (GitHub #25380).
//     Isolation uses an atomic temp JSON settings file (`0700` dir / `0600` file)
//     injected via `GEMINI_CLI_SYSTEM_SETTINGS_PATH`, which concatenates hooks
//     (`mergeStrategy: "concat"`) without mutating repository `.gemini/settings.json`
//     or global `~/.gemini/settings.json`.
//   - Double-prompt caveat: `CoreToolScheduler` runs `evaluateBeforeToolHook`
//     BEFORE `checkPolicy` and `resolveConfirmation`. Returning `decision: "deny"`
//     (or exit `2`) blocks immediately with no TUI prompt. Returning
//     `decision: "allow"` under `--approval-mode default` still prompts locally
//     for mutating tools. This adapter NEVER injects `--yolo` automatically and
//     rejects `-y`/`--yolo`/`--approval-mode yolo` by default; see
//     `PolicyGuidance()` for `--policy`/`--admin-policy` TOML rules, explicit
//     opt-in with an active L1 `BeforeTool` gate, and the `--acp` (JSON-RPC 2.0
//     over stdio, replacing deprecated `--experimental-acp`) single-prompt mode.
//   - Golden Rule: hook `stdout` must contain strictly a single JSON object; any
//     plain text causes Gemini CLI to fall back to `allow` on exit `0`.
//   - Security env note: `gemini-cli 0.68.0` disables `security.environmentVariableRedaction`
//     by default; if enabled by user settings or CI (`GITHUB_SHA`), patterns
//     matching `/TOKEN/i` redact `AIRTTY_HOOK_TOKEN` unless explicitly allowlisted
//     in `security.environmentVariableRedaction.allowed`.
//   - `settings.json` expands `$VAR` / `${VAR}` across string fields and
//     `HookRunner.expandCommand` substitutes `$GEMINI_PROJECT_DIR`, `$GEMINI_CWD`,
//     `$GEMINI_PLANS_DIR`, `$GEMINI_SESSION_ID`, and `$CLAUDE_PROJECT_DIR` prior
//     to shell execution. Literal tokens are NEVER written to disk (`--token-env
//     AIRTTY_HOOK_TOKEN` has no `$` prefix), and `$` in `HookBridgePath` or
//     `BrokerEndpoint` is rejected to prevent pre-shell quote breakout.
//
// Strictly conforms to Master Plan N7 (zero third-party SDKs, zero vendor field
// leakage above the adapter boundary) and N10 (zero host proxy env mutation).
package gemini

import (
	"bytes"
	"context"
	"crypto/rand"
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
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

//go:embed manifest.json
var embeddedManifestJSON []byte

const (
	// HomebrewDeprecationNotice records the verified Homebrew formula timeline
	// from `/opt/homebrew/Cellar/gemini-cli/0.68.0/.brew/gemini-cli.rb`.
	HomebrewDeprecationNotice = "gemini-cli (Homebrew) deprecated 2026-06-18, disabled 2026-12-18 (unsupported); replaced upstream by antigravity-cli (agy)"

	// EnvSystemSettingsPath is the official Gemini CLI environment variable used
	// to inject an isolated per-session settings JSON file without mutating the
	// workspace or `~/.gemini/settings.json` (`.gemini/settings.local.json` is
	// not natively supported; GitHub Issue #25380).
	EnvSystemSettingsPath = "GEMINI_CLI_SYSTEM_SETTINGS_PATH"

	// Reserved AirTTY environment variables (all 8 scrubbed case-insensitively
	// from caller ExtraEnv across L1, L2, and L3). Proxy env variables
	// (HTTP_PROXY/HTTPS_PROXY/ALL_PROXY/NO_PROXY) are NEVER mutated (N10).
	EnvHookToken      = "AIRTTY_HOOK_TOKEN"
	EnvSessionID      = "AIRTTY_SESSION_ID"
	EnvWorkspaceID    = "AIRTTY_WORKSPACE_ID"
	EnvWorkspaceRoot  = "AIRTTY_WORKSPACE_ROOT"
	EnvNodeID         = "AIRTTY_NODE_ID"
	EnvAgentKind      = "AIRTTY_AGENT_KIND"
	EnvAgentAdapter   = "AIRTTY_AGENT_ADAPTER"
	EnvBrokerEndpoint = "AIRTTY_BROKER_ENDPOINT"

	// DefaultHookBridgeBinary is invoked via Gemini CLI's shell runner when
	// SessionLaunchSpec.HookBridgePath is empty.
	DefaultHookBridgeBinary = "airtty-hook-bridge"

	// DefaultExtendedApprovalTimeoutSec overrides Gemini CLI's short 60s
	// (`60000` ms) upstream default hook timeout when ApprovalTimeoutSec <= 0 so
	// remote human approvals get a practical 5-minute (`300000` ms) window
	// matching proto.DefaultApprovalTTLMs. Always clamped to manifest.TimeoutCeilingSec.
	DefaultExtendedApprovalTimeoutSec = 300

	// DefaultObserverHookTimeoutSec caps non-blocking lifecycle hooks (`10000` ms)
	// so observational events never stall the agent loop.
	DefaultObserverHookTimeoutSec = 10

	// BeforeToolTimeoutHeadroomSec reserves strict headroom between
	// airtty-hook-bridge's `--timeout` and Gemini CLI's fail-open hook `timeout`
	// (ms) so the bridge always exits fail-closed (code 2 + deny JSON) before
	// Gemini CLI's parent JS timer fires and resolves `output: undefined` (allow).
	BeforeToolTimeoutHeadroomSec = 5

	// Official Gemini CLI hook command exit codes.
	ExitAllowOrJSON = 0
	ExitBlockDeny   = 2

	// Official Gemini CLI stdout decision values.
	DecisionAllow = "allow"
	DecisionDeny  = "deny"

	// Verified Gemini CLI hook event names (`gemini-cli 0.68.0`).
	hookEventBeforeTool   = "BeforeTool"
	hookEventAfterTool    = "AfterTool"
	hookEventNotification = "Notification"
	hookEventBeforeAgent  = "BeforeAgent"
	hookEventAfterAgent   = "AfterAgent"
	hookEventSessionStart = "SessionStart"
	hookEventSessionEnd   = "SessionEnd"

	// Official Gemini CLI approval flags & deprecated ACP alias.
	FlagYolo            = "--yolo"
	FlagYoloShort       = "-y"
	FlagApprovalMode    = "--approval-mode"
	FlagPolicy          = "--policy"
	FlagAdminPolicy     = "--admin-policy"
	FlagACP             = "--acp"
	FlagExperimentalACP = "--experimental-acp"

	maxInboundPayloadBytes = 512 * 1024
	maxApprovalIDBytes     = 128
	maxToolNameBytes       = 128
	maxSessionIDBytes      = 256
	maxMultiFileCandidates = 256
)

// Sentinel errors returned by Adapter validation and fail-closed decision paths.
var (
	ErrInvalidPayload         = errors.New("gemini adapter: invalid hook payload")
	ErrInvalidSessionSpec     = errors.New("gemini adapter: invalid session launch spec")
	ErrInvalidLaunchArgs      = errors.New("gemini adapter: invalid launch arguments")
	ErrInvalidDecision        = errors.New("gemini adapter: invalid approval decision")
	ErrMissingApprovalContext = errors.New("gemini adapter: missing or expired cached approval context")
)

var _ agent.AgentAdapter = (*Adapter)(nil)

// BeforeToolPolicyMetadata documents the verified execution ordering and safe
// double-prompt mitigation strategies for Gemini CLI (`0.68.0`).
type BeforeToolPolicyMetadata struct {
	ExecutionOrder             string   `json:"executionOrder"`
	DoublePromptCaveat         string   `json:"doublePromptCaveat"`
	TimeoutUnit                string   `json:"timeoutUnit"`
	UpstreamDefaultTimeoutMs   int      `json:"upstreamDefaultTimeoutMs"`
	UpstreamTimeoutFailMode    string   `json:"upstreamTimeoutFailMode"`
	SystemSettingsEnvVar       string   `json:"systemSettingsEnvVar"`
	HooksMergeStrategy         string   `json:"hooksMergeStrategy"`
	SupportsSettingsLocalJSON  bool     `json:"supportsSettingsLocalJson"`
	WorkspacePoliciesDisabled  bool     `json:"workspacePoliciesDisabled"`
	PolicyFlags                []string `json:"policyFlags"`
	ApprovalModeChoices        []string `json:"approvalModeChoices"`
	RecommendedSinglePromptCmd string   `json:"recommendedSinglePromptCmd"`
	DeprecatedACPFlag          string   `json:"deprecatedAcpFlag"`
	YoloRequiresExplicitOptIn  bool     `json:"yoloRequiresExplicitOptIn"`
	HomebrewDeprecationNotice  string   `json:"homebrewDeprecationNotice"`
}

// PolicyGuidance returns structured metadata capturing verified `gemini-cli 0.68.0`
// hook ordering, policy flag options (`--policy` / `--admin-policy`), `--acp`
// single-prompt fallback, and deprecation timeline.
func PolicyGuidance() BeforeToolPolicyMetadata {
	return BeforeToolPolicyMetadata{
		ExecutionOrder:             "BeforeTool -> checkPolicy (PolicyEngine) -> resolveConfirmation (ToolPermission)",
		DoublePromptCaveat:         "Under --approval-mode default, BeforeTool deny blocks immediately without prompting, but BeforeTool allow still falls through to Gemini's built-in ToolPermission confirmation dialog for mutating tools.",
		TimeoutUnit:                "ms",
		UpstreamDefaultTimeoutMs:   60000,
		UpstreamTimeoutFailMode:    "fail_open",
		SystemSettingsEnvVar:       EnvSystemSettingsPath,
		HooksMergeStrategy:         "concat",
		SupportsSettingsLocalJSON:  false,
		WorkspacePoliciesDisabled:  true,
		PolicyFlags:                []string{FlagPolicy, FlagAdminPolicy},
		ApprovalModeChoices:        []string{"default", "auto_edit", "yolo", "plan"},
		RecommendedSinglePromptCmd: "gemini --acp",
		DeprecatedACPFlag:          FlagExperimentalACP,
		YoloRequiresExplicitOptIn:  true,
		HomebrewDeprecationNotice:  HomebrewDeprecationNotice,
	}
}

// LaunchArgsOptions governs optional opt-in validation when launching Gemini CLI.
// By default all fields are false (fail-safe: rejects `-y`, `--yolo`, and
// `--approval-mode yolo`).
type LaunchArgsOptions struct {
	// AllowYoloWithBeforeToolGate permits explicit caller opt-in to `--yolo`,
	// `-y`, or `--approval-mode yolo` so BeforeTool acts as the single PTY
	// approval gate (avoiding double prompts). PrepareSessionWithArgsAndOptions
	// still refuses yolo unless RequestedTier is IntegrationAdapterL1.
	AllowYoloWithBeforeToolGate bool
}

// Option configures an Adapter instance (primarily for deterministic testing).
type Option func(*adapterConfig)

type adapterConfig struct {
	now             func() time.Time
	maxCacheEntries int
	cacheTTL        time.Duration
	tempDir         string
}

// WithClock overrides the adapter clock used for timestamps and cache TTL.
func WithClock(now func() time.Time) Option {
	return func(cfg *adapterConfig) {
		if now != nil {
			cfg.now = now
		}
	}
}

// WithCacheLimits configures the bounded LRU capacity and TTL for encapsulated
// Gemini-only reply context.
func WithCacheLimits(maxEntries int, ttl time.Duration) Option {
	return func(cfg *adapterConfig) {
		if maxEntries > 0 {
			cfg.maxCacheEntries = maxEntries
		}
		if ttl > 0 {
			cfg.cacheTTL = ttl
		}
	}
}

// WithTempDir overrides the parent directory for isolated per-session settings
// temp directories. Leave empty to use os.TempDir().
func WithTempDir(dir string) Option {
	return func(cfg *adapterConfig) {
		cfg.tempDir = strings.TrimSpace(dir)
	}
}

// Adapter implements agent.AgentAdapter for Gemini CLI using only Go stdlib
// and internal sshmon/mesh packages.
type Adapter struct {
	manifest   agent.AdapterManifest
	now        func() time.Time
	tempDir    string
	policy     *agent.PolicyEngine
	replyCache *replyCache
}

// New embeds, parses, and validates manifest.json and returns a ready Adapter.
func New(opts ...Option) (*Adapter, error) {
	manifest, err := agent.ParseManifestJSON(embeddedManifestJSON)
	if err != nil {
		return nil, fmt.Errorf("gemini adapter: load embedded manifest: %w", err)
	}
	cfg := adapterConfig{
		now:             time.Now,
		maxCacheEntries: defaultMaxCacheEntries,
		cacheTTL:        defaultCacheTTL,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}
	return &Adapter{
		manifest:   manifest,
		now:        cfg.now,
		tempDir:    cfg.tempDir,
		policy:     agent.NewPolicyEngine(),
		replyCache: newReplyCache(cfg.maxCacheEntries, cfg.cacheTTL, cfg.now),
	}, nil
}

// Manifest returns a defensive copy of the embedded Gemini CLI AdapterManifest.
func (a *Adapter) Manifest() agent.AdapterManifest {
	m := a.manifest
	if len(a.manifest.ProbeArgs) > 0 {
		m.ProbeArgs = append([]string(nil), a.manifest.ProbeArgs...)
	}
	if len(a.manifest.DefaultRiskRules) > 0 {
		m.DefaultRiskRules = append([]agent.ManifestRiskRule(nil), a.manifest.DefaultRiskRules...)
	}
	return m
}

// Probe discovers the local `gemini` binary and checks its version against the
// manifest using runner (defaulting to agent.ExecRunner when nil).
func (a *Adapter) Probe(ctx context.Context, runner agent.CommandRunner) agent.ProbeResult {
	return agent.ProbeManifest(ctx, a.Manifest(), runner)
}

// ValidateLaunchArgs rejects NUL bytes and unsafe YOLO flags (`-y`, `--yolo`,
// `--approval-mode yolo`, `--approval-mode=yolo`) by default. Callers that
// intentionally want single-prompt PTY mode with an active L1 `BeforeTool` gate
// must opt in explicitly via ValidateLaunchArgsWithOptions or
// PrepareSessionWithArgsAndOptions.
func ValidateLaunchArgs(args []string) error {
	return ValidateLaunchArgsWithOptions(args, LaunchArgsOptions{})
}

// ValidateLaunchArgsWithOptions validates extra CLI arguments according to opts.
func ValidateLaunchArgsWithOptions(args []string, opts LaunchArgsOptions) error {
	expectApprovalModeValue := false
	endOfFlags := false
	for _, raw := range args {
		if strings.ContainsRune(raw, '\x00') {
			return fmt.Errorf("%w: launch argument must not contain NUL bytes", ErrInvalidLaunchArgs)
		}
		trimmed := strings.TrimSpace(raw)
		if endOfFlags {
			continue
		}
		if expectApprovalModeValue {
			expectApprovalModeValue = false
			if strings.EqualFold(trimmed, "yolo") && !opts.AllowYoloWithBeforeToolGate {
				return fmt.Errorf("%w: %s yolo rejected without explicit AllowYoloWithBeforeToolGate opt-in (consider --policy or --acp)", ErrInvalidLaunchArgs, FlagApprovalMode)
			}
			continue
		}
		if trimmed == "--" {
			endOfFlags = true
			continue
		}
		low := strings.ToLower(trimmed)
		if isYoloFlag(low) {
			if !opts.AllowYoloWithBeforeToolGate {
				return fmt.Errorf("%w: %q rejected without explicit AllowYoloWithBeforeToolGate opt-in (consider --policy or --acp)", ErrInvalidLaunchArgs, trimmed)
			}
			continue
		}
		if low == FlagYoloShort {
			if !opts.AllowYoloWithBeforeToolGate {
				return fmt.Errorf("%w: %q rejected without explicit AllowYoloWithBeforeToolGate opt-in (consider --policy or --acp)", ErrInvalidLaunchArgs, trimmed)
			}
			continue
		}
		if isBundledShortFlagWithY(trimmed) {
			if !opts.AllowYoloWithBeforeToolGate {
				return fmt.Errorf("%w: bundled short flag %q enables yolo; rejected without explicit AllowYoloWithBeforeToolGate opt-in", ErrInvalidLaunchArgs, trimmed)
			}
			continue
		}
		if isApprovalModeFlag(low) {
			expectApprovalModeValue = true
			continue
		}
		if val, ok := extractApprovalModeEqValue(low); ok {
			if val == "yolo" && !opts.AllowYoloWithBeforeToolGate {
				return fmt.Errorf("%w: %q rejected without explicit AllowYoloWithBeforeToolGate opt-in (consider --policy or --acp)", ErrInvalidLaunchArgs, trimmed)
			}
		}
	}
	return nil
}

// isBundledShortFlagWithY catches yargs-style bundled boolean flags such as
// `-sy` or `-dy` without false-positiving on flags carrying attached values
// like `-m` / `-p` / `-i` / `-w` / `-r` / `-e` / `-o`.
func isBundledShortFlagWithY(arg string) bool {
	if len(arg) <= 2 || arg[0] != '-' || arg[1] == '-' {
		return false
	}
	for i := 1; i < len(arg); i++ {
		c := arg[i]
		switch c {
		case 'y':
			return true
		case 'd', 's', 'l', 'v', 'h':
			// Pure boolean short flags in gemini-cli 0.68.0 (--help verified).
			continue
		default:
			// Takes a value (e.g. -m, -p, -i, -w, -r, -e, -o) or unknown.
			return false
		}
	}
	return false
}

// PrepareSessionWithArgs validates caller-supplied extra CLI arguments (rejecting
// `-y`/`--yolo`/`--approval-mode yolo`) and delegates to PrepareSession.
func (a *Adapter) PrepareSessionWithArgs(spec agent.SessionLaunchSpec, extraArgs []string) (agent.SessionLaunchPatch, error) {
	return a.PrepareSessionWithArgsAndOptions(spec, extraArgs, LaunchArgsOptions{})
}

// PrepareSessionWithArgsAndOptions validates extraArgs using opts and refuses
// YOLO opt-in unless the effective integration tier is IntegrationAdapterL1 (so
// `BeforeTool` is actually installed as the blocking gate).
func (a *Adapter) PrepareSessionWithArgsAndOptions(spec agent.SessionLaunchSpec, extraArgs []string, opts LaunchArgsOptions) (agent.SessionLaunchPatch, error) {
	tier := spec.RequestedTier
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if opts.AllowYoloWithBeforeToolGate && tier != proto.IntegrationAdapterL1 {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: AllowYoloWithBeforeToolGate requires tier %q, got %q", ErrInvalidLaunchArgs, proto.IntegrationAdapterL1, tier)
	}
	if err := ValidateLaunchArgsWithOptions(extraArgs, opts); err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	return a.prepareSession(spec, opts.AllowYoloWithBeforeToolGate)
}

// PrepareSession creates an isolated `0700` temp dir containing an atomically
// written `0600` `settings.json` injected via `GEMINI_CLI_SYSTEM_SETTINGS_PATH`.
// It never touches repository files (`.gemini/settings.json`), never writes
// `.gemini/settings.local.json` (unsupported upstream, Issue #25380), never
// writes `~/.gemini/settings.json`, never writes literal `AIRTTY_HOOK_TOKEN` to
// disk, never injects `--yolo`, and never mutates proxy env vars (N10).
func (a *Adapter) PrepareSession(spec agent.SessionLaunchSpec) (agent.SessionLaunchPatch, error) {
	return a.prepareSession(spec, false)
}

func (a *Adapter) prepareSession(spec agent.SessionLaunchSpec, allowYoloEnv bool) (agent.SessionLaunchPatch, error) {
	if hasControlChar(spec.SessionID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: sessionId must not contain control characters", ErrInvalidSessionSpec)
	}
	sessionID := strings.TrimSpace(spec.SessionID)
	if sessionID == "" || len(sessionID) > maxSessionIDBytes || !utf8.ValidString(sessionID) || hasControlOrWhitespace(sessionID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: invalid sessionId", ErrInvalidSessionSpec)
	}

	tier := spec.RequestedTier
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if !tier.Valid() {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: invalid requestedTier %q", ErrInvalidSessionSpec, tier)
	}

	// Copy caller ExtraEnv while rejecting proxy mutation (N10), rejecting NULs,
	// rejecting unsafe YOLO overrides unless explicitly opted in on L1, and
	// stripping all 8 reserved AIRTTY_* keys (case-insensitive) across L1/L2/L3.
	env := make(map[string]string, len(spec.ExtraEnv)+9)
	for k, v := range spec.ExtraEnv {
		trimmedKey := strings.TrimSpace(k)
		if trimmedKey == "" || strings.ContainsAny(trimmedKey, "=\x00\r\n") {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: invalid extra env key %q", ErrInvalidSessionSpec, k)
		}
		if isProxyEnvKey(trimmedKey) {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: extraEnv must not mutate proxy var %q (N10 invariant)", ErrInvalidSessionSpec, k)
		}
		if strings.ContainsRune(v, '\x00') {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: extra env %q contains NUL byte", ErrInvalidSessionSpec, trimmedKey)
		}
		if isReservedAirTTYEnvKey(trimmedKey) {
			continue
		}
		if tier != proto.IntegrationProbeL3 && strings.EqualFold(trimmedKey, EnvSystemSettingsPath) {
			// Strip case-variant duplicates; L1/L2 sets GEMINI_CLI_SYSTEM_SETTINGS_PATH authoritatively.
			continue
		}
		if !allowYoloEnv && isUnsafeYoloEnv(trimmedKey, v) {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: extra env %q enables yolo mode without explicit opt-in", ErrInvalidSessionSpec, trimmedKey)
		}
		env[trimmedKey] = v
	}

	if tier == proto.IntegrationProbeL3 {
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

	baseURL, err := validateLoopbackEndpoint(spec.BrokerEndpoint)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}
	if strings.ContainsRune(baseURL, '$') {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: brokerEndpoint must not contain '$' (prevents Gemini settings env interpolation)", ErrInvalidSessionSpec)
	}

	if hasControlChar(spec.HookToken) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookToken is required and must not contain whitespace or control characters", ErrInvalidSessionSpec)
	}
	token := strings.TrimSpace(spec.HookToken)
	if token == "" || !utf8.ValidString(token) || hasControlOrWhitespace(token) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookToken is required and must not contain whitespace or control characters", ErrInvalidSessionSpec)
	}

	if hasControlChar(spec.HookBridgePath) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookBridgePath must not contain control characters", ErrInvalidSessionSpec)
	}
	bridgePath := strings.TrimSpace(spec.HookBridgePath)
	if bridgePath == "" {
		bridgePath = DefaultHookBridgeBinary
	}
	if !utf8.ValidString(bridgePath) || hasControlChar(bridgePath) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookBridgePath must not contain control characters", ErrInvalidSessionSpec)
	}
	if strings.HasPrefix(bridgePath, "-") {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookBridgePath must not start with '-'", ErrInvalidSessionSpec)
	}
	if strings.ContainsRune(bridgePath, '$') {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookBridgePath must not contain '$' (prevents Gemini settings/hook env interpolation breakout)", ErrInvalidSessionSpec)
	}

	if hasControlChar(spec.WorkspaceID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workspaceId contains control characters", ErrInvalidSessionSpec)
	}
	ws := strings.TrimSpace(spec.WorkspaceID)
	if ws != "" && !utf8.ValidString(ws) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workspaceId must be valid UTF-8", ErrInvalidSessionSpec)
	}
	if strings.ContainsRune(spec.WorkDir, '\x00') {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workDir contains NUL byte", ErrInvalidSessionSpec)
	}
	wd := strings.TrimSpace(spec.WorkDir)
	if wd != "" && !utf8.ValidString(wd) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workDir must be valid UTF-8", ErrInvalidSessionSpec)
	}
	if hasControlChar(spec.NodeID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: nodeId contains control characters", ErrInvalidSessionSpec)
	}
	node := strings.TrimSpace(spec.NodeID)
	if node != "" && !utf8.ValidString(node) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: nodeId must be valid UTF-8", ErrInvalidSessionSpec)
	}

	approvalTimeoutSec := a.effectiveApprovalTimeoutSec(spec.ApprovalTimeoutSec)
	approvalTimeoutMs := a.manifest.FormatTimeout(approvalTimeoutSec)
	approvalBridgeTimeout := beforeToolBridgeTimeoutArg(approvalTimeoutSec)
	eventTimeoutSec := DefaultObserverHookTimeoutSec
	if approvalTimeoutSec < eventTimeoutSec {
		eventTimeoutSec = approvalTimeoutSec
	}
	eventTimeoutMs := a.manifest.FormatTimeout(eventTimeoutSec)
	eventBridgeTimeout := fmt.Sprintf("%ds", eventTimeoutSec)

	settingsDoc := buildGeminiSettings(tier, baseURL, bridgePath, approvalBridgeTimeout, approvalTimeoutMs, eventBridgeTimeout, eventTimeoutMs)
	encoded, err := json.MarshalIndent(settingsDoc, "", "  ")
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("gemini adapter: encode settings json: %w", err)
	}
	encoded = append(encoded, '\n')

	dirPath, canonicalDir, filePath, err := writeIsolatedTempSettings(a.tempDir, encoded)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("gemini adapter: write temp settings: %w", err)
	}

	// Set reserved AirTTY env vars and GEMINI_CLI_SYSTEM_SETTINGS_PATH
	// authoritatively after ExtraEnv scrubbing so callers can never spoof them.
	env[EnvHookToken] = token
	env[EnvSessionID] = sessionID
	env[EnvAgentKind] = string(proto.AgentKindGemini)
	env[EnvAgentAdapter] = a.manifest.ID
	env[EnvBrokerEndpoint] = baseURL
	env[EnvSystemSettingsPath] = filePath
	if ws != "" {
		env[EnvWorkspaceID] = ws
	}
	if wd != "" {
		env[EnvWorkspaceRoot] = wd
	}
	if node != "" {
		env[EnvNodeID] = node
	}

	patch := agent.SessionLaunchPatch{
		Env:       env,
		TempPaths: []string{filePath, dirPath},
		Tier:      tier,
		Cleanup: agent.ComposeCleanup(func() error {
			return removeIsolatedTempSettings(dirPath, canonicalDir, filePath)
		}),
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		_ = patch.SafeCleanup()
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

// geminiSettingsFile mirrors the official Gemini CLI `settings.json` hooks schema
// (`mergeStrategy: "concat"` per event when loaded via GEMINI_CLI_SYSTEM_SETTINGS_PATH).
type geminiSettingsFile struct {
	Hooks map[string][]geminiHookGroup `json:"hooks"`
}

type geminiHookGroup struct {
	Matcher    string              `json:"matcher,omitempty"`
	Sequential bool                `json:"sequential,omitempty"`
	Hooks      []geminiHookHandler `json:"hooks"`
}

type geminiHookHandler struct {
	Name        string `json:"name,omitempty"`
	Type        string `json:"type"`
	Command     string `json:"command"`
	Timeout     int    `json:"timeout"` // MILLISECONDS (upstream default: 60000)
	Description string `json:"description,omitempty"`
}

func beforeToolBridgeTimeoutArg(approvalTimeoutSec int) string {
	if approvalTimeoutSec > BeforeToolTimeoutHeadroomSec {
		return fmt.Sprintf("%ds", approvalTimeoutSec-BeforeToolTimeoutHeadroomSec)
	}
	if approvalTimeoutSec > 1 {
		return fmt.Sprintf("%ds", approvalTimeoutSec-1)
	}
	// approvalTimeoutSec <= 1 (1000ms CLI hook timeout): reserve 500ms headroom
	// for shell/bridge startup and fail-closed exit 2 output flushing.
	return "500ms"
}

func buildGeminiSettings(
	tier proto.IntegrationTier,
	baseURL, bridgePath string,
	approvalBridgeTimeout string, approvalTimeoutMs int,
	eventBridgeTimeout string, eventTimeoutMs int,
) geminiSettingsFile {
	makeHandler := func(name, description string, canonicalEvent proto.AgentEventKind, bridgeTimeoutArg string, timeoutMs int) geminiHookHandler {
		// Never embed literal AIRTTY_HOOK_TOKEN or `$AIRTTY_HOOK_TOKEN` in the
		// command string: Gemini expands `$VAR` on settings load, whereas
		// `--token-env AIRTTY_HOOK_TOKEN` instructs airtty-hook-bridge to read
		// the token directly from its process environment at runtime.
		cmd := fmt.Sprintf(
			"%s --cli gemini --event %s --endpoint %s --token-env %s --timeout %s",
			shellQuote(bridgePath),
			string(canonicalEvent),
			shellQuote(baseURL),
			EnvHookToken,
			bridgeTimeoutArg,
		)
		return geminiHookHandler{
			Name:        name,
			Type:        "command",
			Command:     cmd,
			Timeout:     timeoutMs,
			Description: description,
		}
	}

	hooks := map[string][]geminiHookGroup{
		hookEventSessionStart: {
			{
				Matcher: "*",
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-session-start",
						"AirTTY session start observer",
						proto.EventSessionStarted,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
		hookEventSessionEnd: {
			{
				Matcher: "*",
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-session-end",
						"AirTTY session end observer",
						proto.EventTurnCompleted,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
		hookEventBeforeAgent: {
			{
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-before-agent",
						"AirTTY turn start observer",
						proto.EventTurnWorking,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
		hookEventAfterAgent: {
			{
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-after-agent",
						"AirTTY turn completion observer",
						proto.EventTurnCompleted,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
		hookEventAfterTool: {
			{
				Matcher: "*",
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-after-tool",
						"AirTTY post-tool observer",
						proto.EventTurnWorking,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
		hookEventNotification: {
			{
				Matcher: "*",
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-notification",
						"AirTTY system notification observer (e.g. ToolPermission)",
						proto.EventTurnWorking,
						eventBridgeTimeout,
						eventTimeoutMs,
					),
				},
			},
		},
	}

	if tier == proto.IntegrationAdapterL1 {
		hooks[hookEventBeforeTool] = []geminiHookGroup{
			{
				Matcher:    "*",
				Sequential: true,
				Hooks: []geminiHookHandler{
					makeHandler(
						"airtty-before-tool",
						"AirTTY blocking remote approval gate (timeout in ms; runs before Policy Engine)",
						proto.EventApprovalRequested,
						approvalBridgeTimeout,
						approvalTimeoutMs,
					),
				},
			},
		}
	}

	return geminiSettingsFile{Hooks: hooks}
}

func writeIsolatedTempSettings(baseDir string, data []byte) (dirPath, canonicalDir, filePath string, err error) {
	dirPath, err = os.MkdirTemp(baseDir, "airtty-gemini-*")
	if err != nil {
		return "", "", "", err
	}
	if chmodErr := os.Chmod(dirPath, 0o700); chmodErr != nil {
		_ = os.Remove(dirPath)
		return "", "", "", chmodErr
	}
	canonicalDir, err = filepath.EvalSymlinks(dirPath)
	if err != nil {
		_ = os.Remove(dirPath)
		return "", "", "", err
	}

	tmpFile, err := os.CreateTemp(dirPath, "settings-*.tmp")
	if err != nil {
		_ = os.Remove(dirPath)
		return "", "", "", err
	}
	tmpPath := tmpFile.Name()
	cleanupOnErr := func() {
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
	}

	if chmodErr := tmpFile.Chmod(0o600); chmodErr != nil {
		cleanupOnErr()
		return "", "", "", chmodErr
	}
	if _, writeErr := tmpFile.Write(data); writeErr != nil {
		cleanupOnErr()
		return "", "", "", writeErr
	}
	if closeErr := tmpFile.Close(); closeErr != nil {
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
		return "", "", "", closeErr
	}

	filePath = filepath.Join(dirPath, "settings.json")
	if renameErr := os.Rename(tmpPath, filePath); renameErr != nil {
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
		return "", "", "", renameErr
	}
	return dirPath, canonicalDir, filePath, nil
}

func removeIsolatedTempSettings(dirPath, canonicalDir, filePath string) error {
	if dirPath == "" {
		return nil
	}
	fi, err := os.Lstat(dirPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return fmt.Errorf("gemini adapter: refusing to clean non-directory temp path %q", dirPath)
	}
	if canonicalDir != "" {
		resolved, evalErr := filepath.EvalSymlinks(dirPath)
		if evalErr != nil {
			if errors.Is(evalErr, os.ErrNotExist) {
				return nil
			}
			return evalErr
		}
		if resolved != canonicalDir {
			return fmt.Errorf("gemini adapter: refusing to clean temp path whose canonical ancestor changed (%q != %q)", resolved, canonicalDir)
		}
	}

	var errs []error
	if filePath != "" {
		if filepath.Dir(filePath) != dirPath {
			return fmt.Errorf("gemini adapter: refusing to clean file %q outside temp dir %q", filePath, dirPath)
		}
		ffi, fErr := os.Lstat(filePath)
		if fErr != nil {
			if !errors.Is(fErr, os.ErrNotExist) {
				errs = append(errs, fErr)
			}
		} else if ffi.Mode()&os.ModeSymlink != 0 || !ffi.Mode().IsRegular() {
			return fmt.Errorf("gemini adapter: refusing to remove non-regular temp settings file %q", filePath)
		} else if rmErr := os.Remove(filePath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			errs = append(errs, rmErr)
		}
	}
	if rmErr := os.Remove(dirPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
		errs = append(errs, rmErr)
	}
	return errors.Join(errs...)
}

// geminiInboundPayload parses official Gemini CLI snake_case hook JSON
// (`docs/hooks/reference.md` and `HookEventHandler` in `gemini-cli 0.68.0`).
type geminiInboundPayload struct {
	// Base fields present on every hook invocation.
	SessionID      string `json:"session_id"`
	TranscriptPath string `json:"transcript_path"`
	CWD            string `json:"cwd"`
	HookEventName  string `json:"hook_event_name"`
	Timestamp      string `json:"timestamp"`

	// BeforeTool / AfterTool fields.
	ToolName            string          `json:"tool_name"`
	ToolUseID           string          `json:"tool_use_id"`
	CallID              string          `json:"call_id"`
	ToolInput           json.RawMessage `json:"tool_input"`
	ToolResponse        json.RawMessage `json:"tool_response"`
	MCPContext          json.RawMessage `json:"mcp_context"`
	OriginalRequestName string          `json:"original_request_name"`

	// Notification fields.
	NotificationType string          `json:"notification_type"`
	Message          string          `json:"message"`
	Details          json.RawMessage `json:"details"`

	// BeforeAgent / AfterAgent fields.
	Prompt         string `json:"prompt"`
	PromptResponse string `json:"prompt_response"`
	StopHookActive bool   `json:"stop_hook_active"`

	// SessionStart / SessionEnd fields.
	Source string `json:"source"`
	Reason string `json:"reason"`

	// Optional defensive error field (string or object).
	Error json.RawMessage `json:"error"`
}

// TranslateInbound parses an official Gemini CLI hook JSON payload and emits a
// strictly canonical proto.AgentEvent (zero vendor-specific fields).
//
// Supported events: `BeforeTool`, `AfterTool`, `Notification` (`ToolPermission`
// etc.), `BeforeAgent`, `AfterAgent`, `SessionStart`, `SessionEnd`.
//
// For blocking `BeforeTool` invocations (`kind == InboundApprovalRequest` or
// `kind == ""`), Gemini-only reply context is retained inside the bounded
// LRU+TTL reply cache keyed by `(sessionID, approvalID)` without overwriting
// active unexpired entries. Passing `kind == InboundToolBefore` translates
// `BeforeTool` into a non-blocking `turn.working` event.
func (a *Adapter) TranslateInbound(raw []byte, kind agent.InboundKind) (*proto.AgentEvent, error) {
	if kind != "" && !kind.Valid() {
		return nil, fmt.Errorf("%w: unknown inbound kind %q", ErrInvalidPayload, kind)
	}
	if len(raw) > maxInboundPayloadBytes {
		return nil, fmt.Errorf("%w: payload exceeds %d bytes", ErrInvalidPayload, maxInboundPayloadBytes)
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, fmt.Errorf("%w: empty payload", ErrInvalidPayload)
	}
	if trimmed[0] != '{' {
		return nil, fmt.Errorf("%w: expected JSON object", ErrInvalidPayload)
	}

	var payload geminiInboundPayload
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(&payload); err != nil {
		return nil, fmt.Errorf("%w: decode json: %v", ErrInvalidPayload, err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("%w: trailing data after JSON object", ErrInvalidPayload)
	}

	if hasControlChar(payload.SessionID) {
		return nil, fmt.Errorf("%w: missing or invalid session_id", ErrInvalidPayload)
	}
	sessionID := strings.TrimSpace(payload.SessionID)
	if sessionID == "" || len(sessionID) > maxSessionIDBytes || !utf8.ValidString(sessionID) || hasControlOrWhitespace(sessionID) {
		return nil, fmt.Errorf("%w: missing or invalid session_id", ErrInvalidPayload)
	}

	eventName, err := resolveHookEventName(strings.TrimSpace(payload.HookEventName), kind)
	if err != nil {
		return nil, err
	}

	now := a.now()
	nowMs := now.UnixMilli()
	if nowMs <= 0 {
		nowMs = 1
	}

	ev := &proto.AgentEvent{
		EventID:          newID("evt-gemini", now),
		SessionID:        sessionID,
		AgentKind:        proto.AgentKindGemini,
		Source:           proto.IntegrationAdapterL1,
		OccurredAtUnixMs: nowMs,
	}

	switch eventName {
	case hookEventBeforeTool:
		if kind == agent.InboundToolBefore {
			tf, err := parseToolFields(payload)
			if err != nil {
				return nil, err
			}
			ev.Kind = proto.EventTurnWorking
			ev.TurnState = proto.TurnStateToolRunning
			ev.SummaryRedacted = buildToolSummary("running", tf.toolName, tf.rawCmd, tf.preview, tf.targetPath)
		} else {
			if err := a.populateApprovalEvent(ev, payload, now); err != nil {
				return nil, err
			}
		}

	case hookEventAfterTool:
		tf, err := parseToolFields(payload)
		if err != nil {
			return nil, err
		}
		errMsg, hasErr, err := extractAfterToolError(payload.ToolResponse, payload.Error)
		if err != nil {
			return nil, err
		}
		if hasErr || kind == agent.InboundError {
			msg := fmt.Sprintf("tool %s failed", tf.toolName)
			if errMsg != "" {
				msg = fmt.Sprintf("tool %s failed: %s", tf.toolName, errMsg)
			}
			ev.Kind = proto.EventTurnFailed
			ev.TurnState = proto.TurnStateError
			ev.SummaryRedacted = proto.RedactPreview(msg, proto.DefaultMaxSummaryRunes)
		} else {
			ev.Kind = proto.EventTurnWorking
			ev.TurnState = proto.TurnStateThinking
			ev.SummaryRedacted = buildToolSummary("completed", tf.toolName, tf.rawCmd, tf.preview, tf.targetPath)
		}

	case hookEventNotification:
		if err := populateNotificationEvent(ev, payload); err != nil {
			return nil, err
		}

	case hookEventBeforeAgent:
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
		summary := firstNonEmpty(strings.TrimSpace(payload.Prompt), "user prompt submitted")
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventAfterAgent:
		errMsg, hasErr := extractErrorValue(payload.Error)
		if hasErr || kind == agent.InboundError {
			ev.Kind = proto.EventTurnFailed
			ev.TurnState = proto.TurnStateError
			summary := firstNonEmpty(errMsg, "turn failed")
			ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)
		} else {
			ev.Kind = proto.EventTurnCompleted
			ev.TurnState = proto.TurnStateTurnDone
			summary := firstNonEmpty(strings.TrimSpace(payload.PromptResponse), "turn completed")
			ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)
		}

	case hookEventSessionStart:
		ev.Kind = proto.EventSessionStarted
		ev.TurnState = proto.TurnStateIdle
		summary := "session started"
		if src := strings.TrimSpace(payload.Source); src != "" {
			summary = "session started (" + src + ")"
		}
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventSessionEnd:
		ev.Kind = proto.EventTurnCompleted
		ev.TurnState = proto.TurnStateIdle
		summary := "session ended"
		if reason := strings.TrimSpace(payload.Reason); reason != "" {
			summary = "session ended (" + reason + ")"
		}
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	default:
		return nil, fmt.Errorf("%w: unsupported hook_event_name %q", ErrInvalidPayload, eventName)
	}

	if err := ev.Validate(); err != nil {
		return nil, fmt.Errorf("%w: canonical validation failed: %v", ErrInvalidPayload, err)
	}
	return ev, nil
}

func (a *Adapter) populateApprovalEvent(ev *proto.AgentEvent, payload geminiInboundPayload, now time.Time) error {
	tf, err := parseToolFields(payload)
	if err != nil {
		return err
	}

	if hasControlChar(payload.ToolUseID) || hasControlChar(payload.CallID) {
		return fmt.Errorf("%w: invalid approval/tool call id", ErrInvalidPayload)
	}
	rawID := firstNonEmpty(strings.TrimSpace(payload.ToolUseID), strings.TrimSpace(payload.CallID))
	approvalID, err := resolveApprovalID(rawID, now)
	if err != nil {
		return err
	}

	verdict := a.evaluateToolPolicy(tf, strings.TrimSpace(payload.CWD))
	actionKind, riskLevel, policyTier, ruleID := applyManifestRiskDefaults(a.manifest.DefaultRiskRules, tf.toolName, verdict)

	nowMs := ev.OccurredAtUnixMs
	expiresAtMs := nowMs + proto.DefaultApprovalTTLMs
	redactedPreview := proto.RedactPreview(tf.preview, proto.DefaultMaxPreviewRunes)
	redactedTarget := sanitizeTargetPath(tf.targetPath)

	ev.Kind = proto.EventApprovalRequested
	ev.TurnState = proto.TurnStateWaitingApproval
	ev.SummaryRedacted = buildApprovalSummary(tf.toolName, redactedPreview, redactedTarget)
	ev.Approval = &proto.ApprovalEnvelope{
		ApprovalID:             approvalID,
		SessionID:              ev.SessionID,
		AgentKind:              proto.AgentKindGemini,
		ToolName:               tf.toolName,
		ActionKind:             actionKind,
		CommandPreviewRedacted: redactedPreview,
		TargetPath:             redactedTarget,
		RiskLevel:              riskLevel,
		PolicyTier:             policyTier,
		PolicyRuleID:           ruleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        nowMs,
		ExpiresAtUnixMs:        expiresAtMs,
	}

	if err := ev.Validate(); err != nil {
		return fmt.Errorf("%w: canonical validation failed: %v", ErrInvalidPayload, err)
	}

	key := replyKey{sessionID: ev.SessionID, approvalID: approvalID}
	inserted := a.replyCache.putIfAbsent(key, replyContext{
		sessionID:       ev.SessionID,
		hookEventName:   hookEventBeforeTool,
		toolName:        tf.toolName,
		policyTier:      policyTier,
		expiresAtUnixMs: expiresAtMs,
	})
	if !inserted {
		return fmt.Errorf("%w: duplicate active approval id %q", ErrInvalidPayload, approvalID)
	}
	return nil
}

// evaluateToolPolicy runs agent.PolicyEngine using a category-accurate tool
// alias (so Gemini's `replace`, `read_many_files`, `list_directory`, etc. get
// full PolicyEngine Tier B secret-read and Tier C secret-write / out-of-workspace
// coverage) and takes the strictest verdict across all candidate paths.
func (a *Adapter) evaluateToolPolicy(tf parsedToolFields, workspaceRoot string) agent.PolicyVerdict {
	policyTool := policyToolAlias(tf.toolName)
	candidates := tf.policyPaths
	var strictest agent.PolicyVerdict
	if len(candidates) == 0 {
		strictest = a.policy.EvaluateForWorkspace("", policyTool, tf.rawCmd, tf.targetPath, workspaceRoot, nil)
	} else {
		for i, p := range candidates {
			v := a.policy.EvaluateForWorkspace("", policyTool, tf.rawCmd, p, workspaceRoot, nil)
			if i == 0 || isStricterVerdict(v, strictest) {
				strictest = v
			}
		}
	}
	if tf.policyPathsUnverified && strictest.Tier == proto.PolicyTierAAuto {
		return agent.PolicyVerdict{
			Tier:      proto.PolicyTierBAsk,
			RiskLevel: proto.RiskMedium,
			RuleID:    "gemini.unverified_read_targets_ask",
			AllowAuto: false,
			Reason:    "read target list was truncated or malformed; requires confirmation",
		}
	}
	return strictest
}

func isStricterVerdict(cand, cur agent.PolicyVerdict) bool {
	ct, ut := tierRank(cand.Tier), tierRank(cur.Tier)
	if ct != ut {
		return ct > ut
	}
	if cand.RiskLevel.Rank() != cur.RiskLevel.Rank() {
		return cand.RiskLevel.Rank() > cur.RiskLevel.Rank()
	}
	return !cand.AllowAuto && cur.AllowAuto
}

func policyToolAlias(toolName string) string {
	switch strings.ToLower(strings.TrimSpace(toolName)) {
	case "replace":
		return "edit_file"
	case "read_many_files", "read_mcp_resource", "get_internal_docs":
		return "read_file"
	case "list_directory":
		return "list_dir"
	case "search_file_content", "list_mcp_resources":
		return "grep_search"
	case "save_memory":
		return "write_file"
	default:
		return toolName
	}
}

func populateNotificationEvent(ev *proto.AgentEvent, payload geminiInboundPayload) error {
	var detailsMap map[string]json.RawMessage
	rawDetails := bytes.TrimSpace(payload.Details)
	if len(rawDetails) > 0 && !bytes.Equal(rawDetails, []byte("null")) {
		if rawDetails[0] != '{' {
			return fmt.Errorf("%w: notification details must be a JSON object", ErrInvalidPayload)
		}
		if err := json.Unmarshal(rawDetails, &detailsMap); err != nil {
			return fmt.Errorf("%w: decode notification details: %v", ErrInvalidPayload, err)
		}
	}

	notifType := strings.TrimSpace(payload.NotificationType)
	notifLow := strings.ToLower(notifType)
	msg := strings.TrimSpace(payload.Message)

	// Extract only compact, non-source-code metadata from `details` (never copy
	// `fileDiff`, `originalContent`, or `newContent`, per Master Plan N7).
	detailTitle := strings.TrimSpace(extractJSONString(detailsMap, "title"))
	detailHint := firstNonEmpty(
		strings.TrimSpace(extractJSONString(detailsMap, "command")),
		strings.TrimSpace(extractJSONString(detailsMap, "filePath")),
		strings.TrimSpace(extractJSONString(detailsMap, "fileName")),
		joinNonEmpty("/", strings.TrimSpace(extractJSONString(detailsMap, "serverName")), strings.TrimSpace(extractJSONString(detailsMap, "toolName"))),
		strings.TrimSpace(extractJSONString(detailsMap, "prompt")),
	)
	summary := firstNonEmpty(
		joinNonEmpty(": ", msg, detailHint),
		joinNonEmpty(": ", detailTitle, detailHint),
		notifType,
		"notification",
	)
	ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	// Notification hooks in Gemini CLI are strictly observability-only and can
	// never grant or block permissions; they never emit EventApprovalRequested.
	switch notifLow {
	case "toolpermission", "tool_permission", "permission_prompt":
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateWaitingApproval
	case "idle", "idle_prompt", "elicitation_dialog":
		ev.Kind = proto.EventTurnCompleted
		ev.TurnState = proto.TurnStateWaitingInput
	case "error", "alert_error":
		ev.Kind = proto.EventTurnFailed
		ev.TurnState = proto.TurnStateError
	default:
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
	}
	return nil
}

// geminiHookResponse mirrors the official Gemini CLI `BeforeTool` stdout JSON
// schema (`docs/hooks/reference.md`, `DefaultHookOutput` in `gemini-cli 0.68.0`).
// Strictly internal to the adapter (never exposed above AgentAdapter).
type geminiHookResponse struct {
	Decision      string `json:"decision"`
	Reason        string `json:"reason,omitempty"`
	SystemMessage string `json:"systemMessage,omitempty"`
}

// TranslateDecision translates a canonical ApprovalDecision into Gemini CLI's
// official single-line `BeforeTool` stdout JSON response and command-hook exit
// code:
//
//   - Valid `allow` (matching active cached `(sessionID, approvalID)` and
//     normalized `toolName`, non-expired, non-terminal-denied, and not an
//     auto-approved Tier C action): exit `0` + `{"decision":"allow",...}`.
//   - Valid `deny` (explicit user deny or `DecisionTimeoutDeny` on active
//     cached context): exit `2` + `{"decision":"deny","reason":...}` (`err == nil`).
//     Never sets `continue: false` so only the tool call is blocked while the
//     turn continues cleanly.
//   - Validation error, wrong agentKind, `approvalId`/`sessionId`/`toolName`
//     mismatch, terminal non-approved status, Tier C `auto_policy` /
//     `auto_approved` (checking both envelope and cached policyTier), expired
//     pending envelope, `DecidedAtUnixMs >= ExpiresAtUnixMs`, or missing /
//     evicted / replayed cache entry: fail-closed with exit `2`, clean deny JSON
//     (leaving active legitimate cache entries intact on validation/mismatch),
//     and a non-nil error.
func (a *Adapter) TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) ([]byte, int, error) {
	if err := envelope.Validate(); err != nil {
		return mustMarshalDeny("invalid approval envelope; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: envelope: %v", ErrInvalidDecision, err)
	}
	if envelope.AgentKind != proto.AgentKindGemini {
		return mustMarshalDeny("unexpected agent kind; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: agentKind %q is not gemini", ErrInvalidDecision, envelope.AgentKind)
	}
	normalizedTool, err := normalizeToolName(envelope.ToolName)
	if err != nil {
		return mustMarshalDeny("invalid toolName; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if err := decision.Validate(); err != nil {
		return mustMarshalDeny("invalid approval decision; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if decision.ApprovalID != envelope.ApprovalID {
		return mustMarshalDeny("approvalId mismatch; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: decision approvalId %q != envelope %q", ErrInvalidDecision, decision.ApprovalID, envelope.ApprovalID)
	}

	key := replyKey{sessionID: envelope.SessionID, approvalID: envelope.ApprovalID}

	if decision.Allow {
		if envelope.Status.IsTerminal() &&
			envelope.Status != proto.ApprovalApproved &&
			envelope.Status != proto.ApprovalAutoApproved {
			return mustMarshalDeny("terminal non-approved envelope cannot allow; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: cannot allow envelope in status %q", ErrInvalidDecision, envelope.Status)
		}
		if envelope.PolicyTier == proto.PolicyTierCEscalate &&
			(decision.Source == proto.DecisionAutoPolicy || envelope.Status == proto.ApprovalAutoApproved) {
			return mustMarshalDeny("tier_c_escalate action cannot be auto-approved; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: auto_policy cannot allow tier_c_escalate approval", ErrInvalidDecision)
		}
		nowMs := a.now().UnixMilli()
		if (envelope.Status == proto.ApprovalPending && nowMs >= envelope.ExpiresAtUnixMs) ||
			decision.DecidedAtUnixMs >= envelope.ExpiresAtUnixMs {
			return mustMarshalDeny("approval expired; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: approval %q expired before allow decision", ErrInvalidDecision, envelope.ApprovalID)
		}
	}

	// Evaluate session/tool parity plus cached policyTier (Tier C) and cached
	// expiry atomically inside takeIfMatch under replyCache.mu so concurrent
	// key rotation or validation mismatches never consume a legitimate entry.
	var rejectReason string
	var rejectErr error
	_, found, mismatch := a.replyCache.takeIfMatch(key, func(rc replyContext) bool {
		if rc.sessionID != envelope.SessionID || !canonicalToolEqual(rc.toolName, normalizedTool) {
			rejectReason = "approval toolName mismatch; denied fail-closed"
			rejectErr = fmt.Errorf("%w: envelope toolName %q does not match cached %q", ErrInvalidDecision, normalizedTool, rc.toolName)
			return false
		}
		if decision.Allow {
			if rc.policyTier == proto.PolicyTierCEscalate &&
				(decision.Source == proto.DecisionAutoPolicy || envelope.Status == proto.ApprovalAutoApproved) {
				rejectReason = "tier_c_escalate action cannot be auto-approved; denied fail-closed"
				rejectErr = fmt.Errorf("%w: auto_policy cannot allow tier_c_escalate approval", ErrInvalidDecision)
				return false
			}
			if rc.expiresAtUnixMs > 0 {
				nowMs := a.now().UnixMilli()
				if (envelope.Status == proto.ApprovalPending && nowMs >= rc.expiresAtUnixMs) ||
					decision.DecidedAtUnixMs >= rc.expiresAtUnixMs {
					rejectReason = "approval expired; denied fail-closed"
					rejectErr = fmt.Errorf("%w: approval %q expired before allow decision", ErrInvalidDecision, envelope.ApprovalID)
					return false
				}
			}
		}
		return true
	})
	if mismatch {
		return mustMarshalDeny(rejectReason), ExitBlockDeny, rejectErr
	}

	reason := proto.RedactPreview(strings.TrimSpace(decision.Reason), proto.DefaultMaxSummaryRunes)
	if !decision.Allow && reason == "" {
		if decision.Source == proto.DecisionTimeoutDeny {
			reason = "Approval timed out; denied fail-closed by AirTTY."
		} else {
			reason = "Denied by AirTTY."
		}
	}

	// Never fail open on cache miss (eviction, TTL expiry, cross-session key, or replay).
	if !found {
		if decision.Allow {
			return mustMarshalDeny("Missing or expired approval context; denied fail-closed by AirTTY."), ExitBlockDeny, ErrMissingApprovalContext
		}
		return mustMarshalDeny(reason), ExitBlockDeny, ErrMissingApprovalContext
	}

	if decision.Allow {
		body, err := json.Marshal(geminiHookResponse{
			Decision: DecisionAllow,
			Reason:   reason,
		})
		if err != nil {
			return mustMarshalDeny("failed to encode allow decision; denied fail-closed"), ExitBlockDeny, err
		}
		return body, ExitAllowOrJSON, nil
	}

	return mustMarshalDeny(reason), ExitBlockDeny, nil
}

func mustMarshalDeny(reason string) []byte {
	clean := proto.RedactPreview(strings.TrimSpace(reason), proto.DefaultMaxSummaryRunes)
	if clean == "" {
		clean = "Denied by AirTTY."
	}
	body, err := json.Marshal(geminiHookResponse{
		Decision:      DecisionDeny,
		Reason:        clean,
		SystemMessage: "Blocked by AirTTY remote approval.",
	})
	if err != nil {
		return []byte(`{"decision":"deny","reason":"Denied by AirTTY.","systemMessage":"Blocked by AirTTY remote approval."}`)
	}
	return body
}

func resolveHookEventName(rawName string, kind agent.InboundKind) (string, error) {
	if rawName == "" {
		switch kind {
		case agent.InboundApprovalRequest, agent.InboundToolBefore:
			return hookEventBeforeTool, nil
		case agent.InboundToolAfter, agent.InboundError:
			return hookEventAfterTool, nil
		case agent.InboundNotification:
			return hookEventNotification, nil
		case agent.InboundTurnStart:
			return hookEventBeforeAgent, nil
		case agent.InboundTurnStop:
			return hookEventAfterAgent, nil
		case agent.InboundSessionStart:
			return hookEventSessionStart, nil
		default:
			return "", fmt.Errorf("%w: missing hook_event_name", ErrInvalidPayload)
		}
	}

	if kind != "" {
		switch rawName {
		case hookEventBeforeTool:
			if kind != agent.InboundApprovalRequest && kind != agent.InboundToolBefore {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventAfterTool:
			if kind != agent.InboundToolAfter && kind != agent.InboundError {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventNotification:
			if kind != agent.InboundNotification {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventBeforeAgent:
			if kind != agent.InboundTurnStart {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventAfterAgent:
			if kind != agent.InboundTurnStop && kind != agent.InboundError {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventSessionStart:
			if kind != agent.InboundSessionStart {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventSessionEnd:
			if kind != agent.InboundTurnStop {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		default:
			return "", fmt.Errorf("%w: unsupported hook_event_name %q", ErrInvalidPayload, rawName)
		}
	}
	return rawName, nil
}

type parsedToolFields struct {
	toolName              string
	rawCmd                string
	preview               string
	targetPath            string
	policyPaths           []string
	policyPathsUnverified bool
}

func parseToolFields(payload geminiInboundPayload) (parsedToolFields, error) {
	toolName, err := normalizeToolName(payload.ToolName)
	if err != nil {
		return parsedToolFields{}, err
	}

	var rawMap map[string]json.RawMessage
	rawInput := bytes.TrimSpace(payload.ToolInput)
	if len(rawInput) > 0 && !bytes.Equal(rawInput, []byte("null")) {
		if rawInput[0] != '{' {
			return parsedToolFields{}, fmt.Errorf("%w: tool_input must be a JSON object", ErrInvalidPayload)
		}
		// Decode into a generic RawMessage map so non-string fields on MCP or
		// third-party tools (e.g. object `query` or numeric `path`) never fail
		// translation and falsely trip the L1 circuit breaker.
		if err := json.Unmarshal(rawInput, &rawMap); err != nil {
			return parsedToolFields{}, fmt.Errorf("%w: decode tool_input object: %v", ErrInvalidPayload, err)
		}
	}

	command := strings.TrimSpace(extractJSONString(rawMap, "command"))
	cmd := strings.TrimSpace(extractJSONString(rawMap, "cmd"))
	description := strings.TrimSpace(extractJSONString(rawMap, "description"))
	instruction := strings.TrimSpace(extractJSONString(rawMap, "instruction"))
	filePath := strings.TrimSpace(extractJSONString(rawMap, "file_path"))
	pathVal := strings.TrimSpace(extractJSONString(rawMap, "path"))
	dirPath := strings.TrimSpace(extractJSONString(rawMap, "dir_path"))
	planPath := strings.TrimSpace(extractJSONString(rawMap, "plan_path"))
	pattern := strings.TrimSpace(extractJSONString(rawMap, "pattern"))
	includePattern := strings.TrimSpace(extractJSONString(rawMap, "include_pattern"))
	urlVal := strings.TrimSpace(extractJSONString(rawMap, "url"))
	query := strings.TrimSpace(extractJSONString(rawMap, "query"))
	prompt := strings.TrimSpace(extractJSONString(rawMap, "prompt"))
	reason := strings.TrimSpace(extractJSONString(rawMap, "reason"))
	nameVal := strings.TrimSpace(extractJSONString(rawMap, "name"))
	uriVal := strings.TrimSpace(extractJSONString(rawMap, "uri"))
	includePaths, includeUnsafe := extractJSONStringSlice(rawMap, "include", maxMultiFileCandidates)
	legacyPaths, legacyUnsafe := extractJSONStringSlice(rawMap, "paths", maxMultiFileCandidates)
	allIncludePaths := append(includePaths, legacyPaths...)
	multiFileUnsafe := includeUnsafe || legacyUnsafe

	targetPath := firstNonEmpty(filePath, planPath, pathVal, dirPath)
	var policyPaths []string
	if targetPath != "" {
		policyPaths = append(policyPaths, targetPath)
	}
	policyPathsUnverified := false

	var rawCmd, preview string
	switch toolName {
	case "run_shell_command":
		rawCmd = firstNonEmpty(command, cmd)
		preview = firstNonEmpty(rawCmd, description)
	case "write_file", "replace":
		// Never copy raw content/old_string/new_string source code into previews (N7).
		preview = firstNonEmpty(instruction, description, targetPath)
	case "read_file":
		preview = targetPath
	case "read_many_files":
		policyPathsUnverified = multiFileUnsafe
		if len(allIncludePaths) > 0 {
			if targetPath == "" {
				targetPath = allIncludePaths[0]
			}
			policyPaths = append(policyPaths, allIncludePaths...)
			if len(allIncludePaths) == 1 {
				preview = allIncludePaths[0]
			} else {
				preview = fmt.Sprintf("%s (+%d more)", allIncludePaths[0], len(allIncludePaths)-1)
			}
		} else {
			preview = targetPath
		}
	case "list_directory":
		preview = targetPath
	case "glob", "grep_search":
		if includePattern != "" {
			policyPaths = append(policyPaths, includePattern)
		}
		if toolName == "glob" && pattern != "" {
			policyPaths = append(policyPaths, pattern)
		}
		preview = joinNonEmpty(" in ", pattern, targetPath)
	case "google_web_search":
		preview = query
	case "web_fetch":
		// Verified in gemini-cli 0.68.0 docs/reference/tools.md: web_fetch takes `prompt`.
		preview = firstNonEmpty(prompt, urlVal)
	case "exit_plan_mode":
		preview = firstNonEmpty(planPath, "exit plan mode")
	case "enter_plan_mode":
		preview = firstNonEmpty(reason, "enter plan mode")
	case "activate_skill":
		preview = nameVal
	case "read_mcp_resource":
		if uriVal != "" {
			cands, uriUnsafe := extractResourceURICandidates(uriVal)
			policyPaths = append(policyPaths, cands...)
			if uriUnsafe {
				policyPathsUnverified = true
			}
		}
		preview = firstNonEmpty(uriVal, targetPath)
	case "get_internal_docs":
		preview = targetPath
	default:
		rawCmd = firstNonEmpty(command, cmd)
		preview = firstNonEmpty(rawCmd, urlVal, query, prompt, description, nameVal, targetPath)
	}

	return parsedToolFields{
		toolName:              toolName,
		rawCmd:                rawCmd,
		preview:               preview,
		targetPath:            targetPath,
		policyPaths:           policyPaths,
		policyPathsUnverified: policyPathsUnverified,
	}, nil
}

func extractAfterToolError(rawResp, rawTopErr json.RawMessage) (msg string, hasErr bool, err error) {
	trimmed := bytes.TrimSpace(rawResp)
	if len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("null")) {
		if trimmed[0] != '{' {
			return "", false, fmt.Errorf("%w: tool_response must be a JSON object", ErrInvalidPayload)
		}
		var respMap map[string]json.RawMessage
		if err := json.Unmarshal(trimmed, &respMap); err != nil {
			return "", false, fmt.Errorf("%w: decode tool_response object: %v", ErrInvalidPayload, err)
		}
		if errRaw, ok := respMap["error"]; ok {
			if m, found := extractErrorValue(errRaw); found {
				return m, true, nil
			}
		}
	}
	if m, found := extractErrorValue(rawTopErr); found {
		return m, true, nil
	}
	return "", false, nil
}

func extractErrorValue(raw json.RawMessage) (string, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("false")) {
		return "", false
	}
	if bytes.Equal(trimmed, []byte("true")) {
		return "", true
	}
	if trimmed[0] == '"' {
		var s string
		if err := json.Unmarshal(trimmed, &s); err == nil {
			s = strings.TrimSpace(s)
			if s == "" {
				return "", false
			}
			return s, true
		}
		return "", true
	}
	if trimmed[0] == '{' {
		var obj map[string]json.RawMessage
		if err := json.Unmarshal(trimmed, &obj); err == nil {
			if len(obj) == 0 {
				return "", false
			}
			errType := strings.TrimSpace(extractJSONString(obj, "type"))
			errMsg := strings.TrimSpace(extractJSONString(obj, "message"))
			if errMsg == "" {
				errMsg = strings.TrimSpace(extractJSONString(obj, "error"))
			}
			return joinNonEmpty(": ", errType, errMsg), true
		}
		return "", true
	}
	return "", true
}

func extractJSONString(m map[string]json.RawMessage, key string) string {
	if len(m) == 0 {
		return ""
	}
	raw, ok := m[key]
	if !ok || len(raw) == 0 || raw[0] != '"' {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return ""
	}
	return s
}

// extractResourceURICandidates unpacks hierarchical, opaque (`file:.env`,
// `file:.ssh/id_rsa`), host-bearing (`file://.env`, `file://.ssh/id_rsa`), and
// percent-encoded (`file:%2eenv`) `file:` URIs for PolicyEngine secret-path
// checks. Malformed URIs or invalid percent escapes return unverified=true so
// callers fail safe to tier_b_ask.
func extractResourceURICandidates(rawURI string) (candidates []string, unverified bool) {
	u, err := url.Parse(rawURI)
	if err != nil {
		return []string{rawURI}, true
	}
	if !strings.EqualFold(u.Scheme, "file") {
		return []string{rawURI}, false
	}
	addUnescaped := func(raw string) {
		if raw == "" {
			return
		}
		decoded, unescErr := url.PathUnescape(raw)
		if unescErr != nil {
			unverified = true
			candidates = append(candidates, raw)
			return
		}
		if decoded != "" {
			candidates = append(candidates, decoded)
		}
	}
	if u.Path != "" {
		candidates = append(candidates, u.Path)
		if u.Host != "" && !strings.EqualFold(u.Host, "localhost") {
			candidates = append(candidates, u.Host+u.Path)
		}
	}
	if u.Opaque != "" {
		addUnescaped(u.Opaque)
	}
	if u.Path == "" && u.Opaque == "" && u.Host != "" {
		addUnescaped(u.Host)
	}
	if len(candidates) == 0 {
		candidates = append(candidates, rawURI)
		unverified = true
	}
	return candidates, unverified
}

func extractJSONStringSlice(m map[string]json.RawMessage, key string, limit int) (vals []string, unsafe bool) {
	if len(m) == 0 {
		return nil, false
	}
	raw, ok := m[key]
	if !ok {
		return nil, false
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil, false
	}
	if trimmed[0] != '[' {
		// Present with a non-array type (e.g. string ".env" or object/number):
		// still extract string for secret-path checking and flag unsafe so
		// read_many_files fails safe to tier_b_ask instead of tier_a_auto.
		if trimmed[0] == '"' {
			var s string
			if err := json.Unmarshal(trimmed, &s); err == nil {
				if s = strings.TrimSpace(s); s != "" {
					return []string{s}, true
				}
			}
		}
		return nil, true
	}
	var items []json.RawMessage
	if err := json.Unmarshal(trimmed, &items); err != nil {
		return nil, true
	}
	if limit > 0 && len(items) > limit {
		items = items[:limit]
		unsafe = true
	}
	out := make([]string, 0, len(items))
	for _, it := range items {
		it = bytes.TrimSpace(it)
		if len(it) == 0 || it[0] != '"' {
			unsafe = true
			continue
		}
		var s string
		if err := json.Unmarshal(it, &s); err != nil {
			unsafe = true
			continue
		}
		if s = strings.TrimSpace(s); s != "" {
			out = append(out, s)
		}
	}
	return out, unsafe
}

func normalizeToolName(raw string) (string, error) {
	if hasControlChar(raw) {
		return "", fmt.Errorf("%w: missing or invalid tool_name", ErrInvalidPayload)
	}
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > maxToolNameBytes || !utf8.ValidString(s) {
		return "", fmt.Errorf("%w: missing or invalid tool_name", ErrInvalidPayload)
	}
	switch strings.ToLower(s) {
	case "run_shell_command", "shell":
		return "run_shell_command", nil
	case "read_file":
		return "read_file", nil
	case "read_many_files":
		return "read_many_files", nil
	case "list_directory", "ls":
		return "list_directory", nil
	case "glob":
		return "glob", nil
	case "grep_search", "search_file_content":
		return "grep_search", nil
	case "write_file":
		return "write_file", nil
	case "replace":
		return "replace", nil
	case "google_web_search":
		return "google_web_search", nil
	case "web_fetch":
		return "web_fetch", nil
	case "enter_plan_mode":
		return "enter_plan_mode", nil
	case "exit_plan_mode":
		return "exit_plan_mode", nil
	case "ask_user":
		return "ask_user", nil
	case "write_todos":
		return "write_todos", nil
	case "activate_skill":
		return "activate_skill", nil
	case "save_memory":
		return "save_memory", nil
	case "list_mcp_resources":
		return "list_mcp_resources", nil
	case "read_mcp_resource":
		return "read_mcp_resource", nil
	case "get_internal_docs":
		return "get_internal_docs", nil
	default:
		return s, nil
	}
}

func canonicalToolEqual(a, b string) bool {
	na, errA := normalizeToolName(a)
	nb, errB := normalizeToolName(b)
	if errA != nil || errB != nil {
		return false
	}
	return strings.EqualFold(na, nb)
}

func applyManifestRiskDefaults(rules []agent.ManifestRiskRule, toolName string, verdict agent.PolicyVerdict) (actionKind string, risk proto.RiskLevel, tier proto.PolicyTier, ruleID string) {
	risk = verdict.RiskLevel
	if !risk.Valid() {
		risk = proto.RiskMedium
	}
	tier = verdict.Tier
	if !tier.Valid() {
		tier = proto.PolicyTierBAsk
	}
	ruleID = verdict.RuleID

	for _, r := range rules {
		if !matchToolPattern(r.ToolPattern, toolName) {
			continue
		}
		actionKind = r.ActionKind
		// Strict PolicyEngine precedence: PolicyEngine Tier C and secret-path
		// Tier B promotions can never be downgraded by manifest defaults.
		// Manifest rules only fill actionKind or elevate risk/tier when
		// PolicyEngine did not issue an explicit Tier A allow or Tier C block.
		if tier != proto.PolicyTierCEscalate && !verdict.AllowAuto {
			if r.RiskLevel.Rank() > risk.Rank() {
				risk = r.RiskLevel
			}
			if tierRank(r.PolicyTier) > tierRank(tier) {
				tier = r.PolicyTier
				ruleID = r.RuleID
			}
			if ruleID == "" {
				ruleID = r.RuleID
			}
		}
		break
	}
	if actionKind == "" {
		actionKind = "other"
	}
	return actionKind, risk, tier, ruleID
}

func matchToolPattern(pattern, toolName string) bool {
	for _, part := range strings.Split(pattern, "|") {
		p := strings.TrimSpace(part)
		if p == "" {
			continue
		}
		if strings.HasSuffix(p, "*") {
			prefix := strings.TrimSuffix(p, "*")
			if len(toolName) >= len(prefix) && strings.EqualFold(toolName[:len(prefix)], prefix) {
				return true
			}
			continue
		}
		if strings.EqualFold(p, toolName) {
			return true
		}
	}
	return false
}

func tierRank(t proto.PolicyTier) int {
	switch t {
	case proto.PolicyTierAAuto:
		return 1
	case proto.PolicyTierBAsk:
		return 2
	case proto.PolicyTierCEscalate:
		return 3
	default:
		return 0
	}
}

func sanitizeTargetPath(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	return proto.RedactPreview(s, 512)
}

func buildToolSummary(verb, toolName, rawCmd, preview, targetPath string) string {
	detail := firstNonEmpty(preview, rawCmd, targetPath)
	if detail == "" {
		return proto.RedactPreview(fmt.Sprintf("%s %s", verb, toolName), proto.DefaultMaxSummaryRunes)
	}
	return proto.RedactPreview(fmt.Sprintf("%s %s: %s", verb, toolName, detail), proto.DefaultMaxSummaryRunes)
}

func buildApprovalSummary(toolName, redactedPreview, redactedTarget string) string {
	detail := firstNonEmpty(redactedPreview, redactedTarget)
	if detail == "" {
		return proto.RedactPreview(fmt.Sprintf("approval requested for %s", toolName), proto.DefaultMaxSummaryRunes)
	}
	return proto.RedactPreview(fmt.Sprintf("approval requested for %s: %s", toolName, detail), proto.DefaultMaxSummaryRunes)
}

func resolveApprovalID(rawID string, now time.Time) (string, error) {
	if hasControlChar(rawID) {
		return "", fmt.Errorf("%w: invalid approval/tool call id", ErrInvalidPayload)
	}
	id := strings.TrimSpace(rawID)
	if id == "" {
		return newID("apr-gemini", now), nil
	}
	if len(id) > maxApprovalIDBytes || !utf8.ValidString(id) || hasControlOrWhitespace(id) {
		return "", fmt.Errorf("%w: invalid approval/tool call id", ErrInvalidPayload)
	}
	return id, nil
}

func validateLoopbackEndpoint(raw string) (string, error) {
	if hasControlChar(raw) {
		return "", errors.New("brokerEndpoint must not contain whitespace or control characters")
	}
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("brokerEndpoint is required")
	}
	if hasControlOrWhitespace(s) {
		return "", errors.New("brokerEndpoint must not contain whitespace or control characters")
	}
	if strings.ContainsAny(s, "?#") {
		return "", errors.New("brokerEndpoint must not contain query or fragment components")
	}
	u, err := url.Parse(s)
	if err != nil {
		// Never echo raw URL in error messages in case input carries userinfo credentials.
		return "", errors.New("invalid brokerEndpoint URL syntax")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", fmt.Errorf("brokerEndpoint scheme must be http or https, got %q", u.Scheme)
	}
	if u.Opaque != "" {
		return "", errors.New("brokerEndpoint must not be opaque")
	}
	if u.User != nil {
		return "", errors.New("brokerEndpoint must not contain userinfo credentials")
	}
	if u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("brokerEndpoint must not contain query or fragment components")
	}
	if strings.HasSuffix(u.Host, ":") {
		return "", errors.New("brokerEndpoint port must not be empty")
	}
	if portStr := u.Port(); portStr != "" {
		if !isASCIIUnsignedInt(portStr) {
			return "", fmt.Errorf("brokerEndpoint port %q is invalid", portStr)
		}
		port, convErr := strconv.Atoi(portStr)
		if convErr != nil || port < 1 || port > 65535 {
			return "", fmt.Errorf("brokerEndpoint port %q must be between 1 and 65535", portStr)
		}
	}
	host := u.Hostname()
	if host == "" {
		return "", errors.New("brokerEndpoint host is required")
	}
	if !strings.EqualFold(host, "localhost") {
		addr, parseErr := netip.ParseAddr(host)
		if parseErr != nil || addr.Zone() != "" || !addr.Unmap().IsLoopback() {
			return "", fmt.Errorf("brokerEndpoint must target loopback (127.0.0.1, ::1, or localhost), got %q", host)
		}
	}
	return strings.TrimRight(u.String(), "/"), nil
}

func isASCIIUnsignedInt(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func isProxyEnvKey(k string) bool {
	switch strings.ToUpper(strings.TrimSpace(k)) {
	case "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY":
		return true
	default:
		return false
	}
}

func isReservedAirTTYEnvKey(k string) bool {
	switch strings.ToUpper(strings.TrimSpace(k)) {
	case EnvHookToken,
		EnvSessionID,
		EnvWorkspaceID,
		EnvWorkspaceRoot,
		EnvNodeID,
		EnvAgentKind,
		EnvAgentAdapter,
		EnvBrokerEndpoint:
		return true
	default:
		return false
	}
}

// isYoloFlag matches lowercased `--yolo` and any `--yolo=<val>` form except
// explicit false (`false` / `0`), trimming surrounding quotes around `<val>`.
func isYoloFlag(low string) bool {
	if low == FlagYolo {
		return true
	}
	if strings.HasPrefix(low, FlagYolo+"=") {
		val := strings.Trim(strings.TrimSpace(low[len(FlagYolo)+1:]), `"'`)
		return val != "false" && val != "0"
	}
	return false
}

// isApprovalModeFlag matches lowercased `--approval-mode` plus yargs camelCase
// (`--approvalMode`) and snake_case (`--approval_mode`) expansions accepted by
// `gemini-cli 0.68.0`.
func isApprovalModeFlag(low string) bool {
	return low == FlagApprovalMode || low == "--approvalmode" || low == "--approval_mode"
}

func extractApprovalModeEqValue(low string) (string, bool) {
	for _, prefix := range []string{FlagApprovalMode + "=", "--approvalmode=", "--approval_mode="} {
		if strings.HasPrefix(low, prefix) {
			val := strings.Trim(strings.TrimSpace(low[len(prefix):]), `"'`)
			return val, true
		}
	}
	return "", false
}

func isUnsafeYoloEnv(key, val string) bool {
	upperKey := strings.ToUpper(strings.TrimSpace(key))
	lowVal := strings.ToLower(strings.TrimSpace(val))
	unquotedLow := strings.Trim(lowVal, `"'`)
	switch upperKey {
	case "GEMINI_YOLO", "GEMINI_CLI_YOLO":
		return unquotedLow != "" && unquotedLow != "0" && unquotedLow != "false" && unquotedLow != "no"
	case "GEMINI_APPROVAL_MODE", "GEMINI_CLI_APPROVAL_MODE":
		return unquotedLow == "yolo"
	}
	isGeminiKey := strings.HasPrefix(upperKey, "GEMINI_")
	fields := strings.Fields(lowVal)
	for i, tok := range fields {
		clean := strings.Trim(tok, `"'`)
		if isYoloFlag(clean) {
			return true
		}
		if isGeminiKey && (clean == FlagYoloShort || isBundledShortFlagWithY(clean)) {
			return true
		}
		if modeVal, ok := extractApprovalModeEqValue(clean); ok && modeVal == "yolo" {
			return true
		}
		if isApprovalModeFlag(clean) && i+1 < len(fields) && strings.Trim(fields[i+1], `"'`) == "yolo" {
			return true
		}
	}
	return false
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

func hasControlChar(s string) bool {
	for _, r := range s {
		if r == 0 || unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func hasControlOrWhitespace(s string) bool {
	for _, r := range s {
		if r == 0 || unicode.IsControl(r) || unicode.IsSpace(r) {
			return true
		}
	}
	return false
}

func newID(prefix string, now time.Time) string {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err == nil {
		return prefix + "-" + hex.EncodeToString(buf[:])
	}
	return fmt.Sprintf("%s-%d", prefix, now.UnixNano())
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

func joinNonEmpty(sep, a, b string) string {
	switch {
	case a != "" && b != "":
		return a + sep + b
	case a != "":
		return a
	default:
		return b
	}
}
