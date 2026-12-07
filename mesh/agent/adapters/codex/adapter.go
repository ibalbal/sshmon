// Package codex implements the isolated, pure-stdlib thin AgentAdapter for
// OpenAI Codex CLI (`codex`, verified against both Homebrew stable `0.169.0`
// and bundled Desktop `0.173.0-alpha.4.1`).
//
// Strictly conforms to Master Plan N7 (zero third-party SDKs, zero vendor field
// leakage above the adapter boundary) and N10 (zero host proxy env mutation).
//
// Verified isolation & schema facts (identical on `0.169.0` and `0.173.0-alpha.4.1`):
//   - Feature flag: `[features] hooks = true` (`stable`, enabled by default;
//     `--enable hooks` accepted under `--strict-config`).
//   - Isolation: inline session flags `-c hooks.<Event>=[...]` (`source: "sessionFlags"`)
//     pass `--strict-config`, merge additively with user `$CODEX_HOME/hooks.json`,
//     user `$CODEX_HOME/config.toml [[hooks]]`, and project `.codex/hooks.json`,
//     work even on untrusted workspaces without mutating workspace files or
//     `.git/info/exclude`, and preserve user auth/state in `$CODEX_HOME`.
//   - Transport: `command` hooks only (no native HTTP hook type; MCP tool hooks
//     exist internally while prompt/agent hooks are unimplemented). Invoked via
//     shell `-lc` on Unix; commands pass `--token-env AIRTTY_HOOK_TOKEN` so zero
//     literal bearer tokens ever touch disk or process argv.
//   - Timeouts: integer seconds (`s`). Upstream default is `600s` for
//     `PreToolUse`, `PermissionRequest`, `PostToolUse`, `SessionStart`,
//     `UserPromptSubmit`, and `Stop`; `SessionEnd` is clamped to `3s`;
//     `Interrupt` is clamped to `1s`. Upstream `0.169.0` uses a 6-field
//     `HookHandlerConfig::Command` struct without `onFailure` (always fails
//     open on parent hook timeout, harmlessly ignoring unknown `onFailure`);
//     `0.173.0-alpha.4.1` expanded it to 7 fields adding `onFailure`
//     (`"continue"` default vs `"block"`). AirTTY both sets `onFailure = "block"`
//     (active on `>= 0.173.0`) AND applies strict bridge `--timeout` headroom
//     (`sec-5` when `>5s`, `sec-1` for `2..5s`, `500ms` for `1s`) so
//     `airtty-hook-bridge` fails closed (`exit 2`) before Codex's parent timer
//     expires on `0.169.0`.
//   - `PreToolUse` runtime contract: natively intercepts `ExecCommandHandler`
//     (`exec_command`/`Bash`), `ApplyPatchHandler` (`apply_patch`), and
//     `McpHandler` (`mcp__*`). Upstream rejects bare `permissionDecision:"allow"`
//     without `updatedInput`, `permissionDecision:"ask"`, and `decision:"approve"`;
//     passthrough allow returns `{}` with exit `0`, while deny returns
//     `permissionDecision:"deny"` with a non-empty `permissionDecisionReason`
//     and exit `2`.
//   - `PermissionRequest` runtime contract: has NO `tool_use_id` input field
//     (`additionalProperties: false`). Output supports `behavior:"allow"|"deny"`
//     and optional `message`, and currently FAILS CLOSED if `interrupt:true`,
//     `updatedInput`, or `updatedPermissions` is present — all three are omitted.
//   - Approval policy: `approval_policy = "untrusted"` is retired (startup error
//     exit code `1`); `-a`/`--ask-for-approval` accepts only `on-request` and
//     `never` (`on-failure` is rejected on `-a`, deprecated in config).
package codex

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
	"regexp"
	"runtime"
	"sort"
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
	// DefaultHookBridgeBinary is invoked when SessionLaunchSpec.HookBridgePath is empty.
	DefaultHookBridgeBinary = "airtty-hook-bridge"

	// DefaultApprovalTimeoutSec matches proto.DefaultApprovalTTLMs (5 minutes)
	// when SessionLaunchSpec.ApprovalTimeoutSec <= 0.
	DefaultApprovalTimeoutSec = 300

	// DefaultObserverTimeoutSec caps non-blocking lifecycle hooks so telemetry
	// delivery never stalls the agent loop.
	DefaultObserverTimeoutSec = 10

	// Verified upstream Codex CLI hard timeout clamps (in seconds) observed via
	// `hooks/list` RPC on both 0.169.0 and 0.173.0-alpha.4.1.
	MaxSessionEndTimeoutSec = 3
	MaxInterruptTimeoutSec  = 1

	// DefaultToolMatcher matches all tool names intercepted by Codex hooks.
	DefaultToolMatcher = ".*"

	// Hook failure policy on blocking Codex hooks (`onFailure` field).
	OnFailureBlock = "block"

	// Reserved AirTTY environment variables scrubbed case-insensitively from
	// caller ExtraEnv across L1, L2, and L3 sessions. Proxy variables
	// (HTTP_PROXY/HTTPS_PROXY/ALL_PROXY/NO_PROXY) are NEVER mutated (N10).
	EnvHookToken      = "AIRTTY_HOOK_TOKEN"
	EnvSessionID      = "AIRTTY_SESSION_ID"
	EnvWorkspaceID    = "AIRTTY_WORKSPACE_ID"
	EnvWorkspaceRoot  = "AIRTTY_WORKSPACE_ROOT"
	EnvNodeID         = "AIRTTY_NODE_ID"
	EnvAgentAdapter   = "AIRTTY_AGENT_ADAPTER"
	EnvAgentKind      = "AIRTTY_AGENT_KIND"
	EnvBrokerEndpoint = "AIRTTY_BROKER_ENDPOINT"

	// Forbidden / gated Codex CLI launch flags.
	FlagBypassApprovalsAndSandbox = "--dangerously-bypass-approvals-and-sandbox"
	FlagYoloAlias                 = "--yolo" // undocumented clap alias for FlagBypassApprovalsAndSandbox
	FlagBypassHookTrust           = "--dangerously-bypass-hook-trust"
	SandboxDangerFullAccess       = "danger-full-access"

	// Headroom subtracted from blocking PreToolUse/PermissionRequest bridge
	// --timeout so airtty-hook-bridge times out fail-closed (exit 2) before
	// Codex's parent timer expires (critical on 0.169.0 where onFailure is absent).
	blockingTimeoutHeadroomSec = 5

	// Command-hook exit codes returned by TranslateDecision.
	ExitAllowOrJSON = 0
	ExitBlockDeny   = 2

	// Official Codex CLI hook event names (PascalCase in hooks.json / -c config
	// and in stdin hook_event_name).
	hookEventPermissionRequest = "PermissionRequest"
	hookEventPreToolUse        = "PreToolUse"
	hookEventPostToolUse       = "PostToolUse"
	hookEventSessionStart      = "SessionStart"
	hookEventSessionEnd        = "SessionEnd"
	hookEventUserPromptSubmit  = "UserPromptSubmit"
	hookEventStop              = "Stop"
	hookEventInterrupt         = "Interrupt"

	hookFeatureName       = "hooks"
	legacyHookFeatureName = "codex_hooks"

	maxInboundPayloadBytes = 512 * 1024
	maxApprovalIDBytes     = 128
	maxToolNameBytes       = 128
	maxSessionIDBytes      = 256
	maxTurnIDBytes         = 256
	maxTargetPathRunes     = 512
	maxPatchPaths          = 256
	maxCommandArrayItems   = 128
)

// Sentinel errors returned by Adapter validation and fail-closed decision paths.
var (
	ErrInvalidPayload         = errors.New("codex adapter: invalid hook payload")
	ErrInvalidSessionSpec     = errors.New("codex adapter: invalid session launch spec")
	ErrInvalidLaunchArgs      = errors.New("codex adapter: invalid launch arguments")
	ErrInvalidDecision        = errors.New("codex adapter: invalid approval decision")
	ErrMissingApprovalContext = errors.New("codex adapter: missing or expired cached approval context")
)

var _ agent.AgentAdapter = (*Adapter)(nil)

// Option configures an Adapter instance.
type Option func(*adapterConfig)

type adapterConfig struct {
	now                      func() time.Time
	maxCacheEntries          int
	cacheTTL                 time.Duration
	preToolUseMatcher        string
	permissionRequestMatcher string
	macOSBundledFallback     bool
	fallbackBinaryPaths      []string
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
// Codex-only approval reply context.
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

// WithPreToolUseMatcher overrides the regex matcher attached to PreToolUse hooks.
func WithPreToolUseMatcher(matcher string) Option {
	return func(cfg *adapterConfig) {
		cfg.preToolUseMatcher = matcher
	}
}

// WithPermissionRequestMatcher overrides the regex matcher attached to
// PermissionRequest hooks.
func WithPermissionRequestMatcher(matcher string) Option {
	return func(cfg *adapterConfig) {
		cfg.permissionRequestMatcher = matcher
	}
}

// WithMacOSBundledFallback enables probing standard non-ephemeral macOS desktop
// app bundle locations (ChatGPT.app and Codex.app) when `codex` is not on PATH.
// Ephemeral AppTranslocation paths are intentionally never hardcoded.
func WithMacOSBundledFallback(enabled bool) Option {
	return func(cfg *adapterConfig) {
		cfg.macOSBundledFallback = enabled
	}
}

// withFallbackBinaryPaths configures explicit fallback binary paths for
// deterministic cross-platform unit testing without touching host filesystems.
func withFallbackBinaryPaths(paths ...string) Option {
	return func(cfg *adapterConfig) {
		cfg.fallbackBinaryPaths = append([]string(nil), paths...)
	}
}

// LaunchOptions controls explicit opt-ins for dangerous Codex CLI flags when
// calling ValidateLaunchArgsWithOptions or PrepareSessionWithArgsAndOptions.
// All fields default to false (fail-closed) and opt-ins are ONLY permitted when
// launching on IntegrationAdapterL1.
type LaunchOptions struct {
	// AllowDangerouslyBypassApprovalsAndSandbox permits
	// --dangerously-bypass-approvals-and-sandbox on L1 sessions only.
	AllowDangerouslyBypassApprovalsAndSandbox bool

	// AllowDangerFullAccess permits -s/--sandbox danger-full-access (and
	// -c sandbox_mode="danger-full-access") on L1 sessions only.
	AllowDangerFullAccess bool

	// AllowBypassHookTrust permits a caller-supplied
	// --dangerously-bypass-hook-trust flag on L1 sessions only. AirTTY NEVER
	// injects this flag automatically because it also bypasses trust hashes for
	// untrusted repository .codex/hooks.json hooks.
	AllowBypassHookTrust bool
}

// Guidance describes verified Codex CLI hook coverage, trust semantics, retired
// flags, and fallback transport details without leaking vendor wire payloads
// into canonical AirTTY Agent Protocol v1 types.
type Guidance struct {
	VerifiedVersions                    []string
	HookFeatureFlag                     string
	IsolationMethod                     string
	PreToolUseInterceptedTools          []string
	PostToolUseInterceptedTools         []string
	PermissionRequestCoverage           string
	HookBypassedTools                   []string
	HookTrustNote                       string
	SupportedApprovalPolicies           []string
	RetiredApprovalPolicies             []string
	DeprecatedApprovalPolicies          []string
	TimeoutBehavior                     string
	PreToolUseOutputRestrictions        string
	PermissionRequestOutputRestrictions string
	DoublePromptCaveat                  string
	LaunchFlagCaveats                   string
	AppServerFallback                   string
	MacOSBundledFallbackNote            string
}

// HooksFile models Codex CLI's official `hooks.json` schema (`{"hooks": {...}}`),
// verified via `codex app-server` `hooks/list` RPC on 0.169.0 and 0.173.0-alpha.4.1.
type HooksFile struct {
	Hooks map[string][]HookMatcherGroup `json:"hooks"`
}

// HookMatcherGroup represents one matcher entry inside `hooks.<EventName>`.
type HookMatcherGroup struct {
	Matcher string        `json:"matcher,omitempty"`
	Hooks   []HookHandler `json:"hooks"`
}

// HookHandler represents an official `type: "command"` hook entry.
type HookHandler struct {
	Type      string `json:"type"`
	Command   string `json:"command"`
	Timeout   int    `json:"timeout"`
	OnFailure string `json:"onFailure,omitempty"`
}

// Adapter implements agent.AgentAdapter for OpenAI Codex CLI using only the Go
// standard library and internal sshmon/mesh packages.
type Adapter struct {
	manifest                 agent.AdapterManifest
	now                      func() time.Time
	policy                   *agent.PolicyEngine
	replyCache               *replyCache
	preToolUseMatcher        string
	permissionRequestMatcher string
	macOSBundledFallback     bool
	fallbackBinaryPaths      []string
}

// New embeds, parses, and validates manifest.json and returns a ready Adapter.
func New(opts ...Option) (*Adapter, error) {
	manifest, err := agent.ParseManifestJSON(embeddedManifestJSON)
	if err != nil {
		return nil, fmt.Errorf("codex adapter: load embedded manifest: %w", err)
	}
	cfg := adapterConfig{
		now:                      time.Now,
		maxCacheEntries:          defaultMaxCacheEntries,
		cacheTTL:                 defaultCacheTTL,
		preToolUseMatcher:        DefaultToolMatcher,
		permissionRequestMatcher: DefaultToolMatcher,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}
	if err := validateMatcher(cfg.preToolUseMatcher, "preToolUseMatcher"); err != nil {
		return nil, err
	}
	if err := validateMatcher(cfg.permissionRequestMatcher, "permissionRequestMatcher"); err != nil {
		return nil, err
	}
	return &Adapter{
		manifest:                 manifest,
		now:                      cfg.now,
		policy:                   agent.NewPolicyEngine(),
		replyCache:               newReplyCache(cfg.maxCacheEntries, cfg.cacheTTL, cfg.now),
		preToolUseMatcher:        cfg.preToolUseMatcher,
		permissionRequestMatcher: cfg.permissionRequestMatcher,
		macOSBundledFallback:     cfg.macOSBundledFallback,
		fallbackBinaryPaths:      cfg.fallbackBinaryPaths,
	}, nil
}

// MustNew constructs an Adapter or panics on invalid embedded configuration.
func MustNew(opts ...Option) *Adapter {
	a, err := New(opts...)
	if err != nil {
		panic(err)
	}
	return a
}

// Manifest returns a defensive copy of the embedded Codex CLI AdapterManifest.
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

// PolicyGuidance returns verified operational and security caveats for Codex CLI
// integration across stable 0.169.0 and desktop 0.173.0-alpha.4.1.
func (a *Adapter) PolicyGuidance() Guidance {
	return Guidance{
		VerifiedVersions: []string{"0.169.0", "0.173.0-alpha.4.1"},
		HookFeatureFlag:  hookFeatureName,
		IsolationMethod:  a.manifest.IsolationMethod,
		PreToolUseInterceptedTools: []string{
			"exec_command",
			"Bash",
			"apply_patch",
			"mcp__*",
		},
		PostToolUseInterceptedTools: []string{
			"exec_command",
			"Bash",
			"write_stdin",
			"apply_patch",
			"mcp__*",
		},
		PermissionRequestCoverage: "ApprovalAction::permission_request_payload covers escalated sandbox/shell, apply_patch, MCP, network, write_stdin, and request_permissions approvals.",
		HookBypassedTools: []string{
			"web_search",
			"view_image",
			"read_mcp_resource",
			"list_mcp_resources",
			"list_mcp_resource_templates",
			"plan",
			"tool_search",
			"sleep",
			"request_user_input",
		},
		HookTrustNote:                       "Non-managed hooks (including -c sessionFlags) load with trustStatus=untrusted until reviewed and pinned via /hooks (SHA-256 baseline in .hook-trust). --dangerously-bypass-hook-trust is rejected by default because it also disables trust verification for untrusted repository .codex/hooks.json hooks.",
		SupportedApprovalPolicies:           []string{"on-request", "never"},
		RetiredApprovalPolicies:             []string{"untrusted"},
		DeprecatedApprovalPolicies:          []string{"on-failure"},
		TimeoutBehavior:                     "Unit is integer seconds (default 600s, fail_open; SessionEnd clamped to 3s, Interrupt clamped to 1s). onFailure=block is enforced in >= 0.173.0-alpha.4.1 (7-field HookHandlerConfig::Command) and silently ignored in 0.169.0 (6-field struct, always fail_open on timeout). AirTTY emits onFailure=block AND subtracts strict bridge --timeout headroom (5s when >5s, 1s for 2..5s, 500ms for 1s) so airtty-hook-bridge exits 2 fail-closed before Codex's parent timer fires.",
		PreToolUseOutputRestrictions:        "Codex rejects bare permissionDecision:allow without updatedInput, permissionDecision:ask, decision:approve, continue:false, suppressOutput, stopReason, and permissionDecision:deny without a non-empty permissionDecisionReason. Passthrough allow emits {} (exit 0); deny emits permissionDecision:deny + non-empty reason (exit 2).",
		PermissionRequestOutputRestrictions: "Codex currently fails closed if PermissionRequest output contains interrupt:true, updatedInput, or updatedPermissions (or continue:false, suppressOutput, stopReason). All are omitted.",
		DoublePromptCaveat:                  "PreToolUse runs before execution and returns {} on allow; commands inside sandbox proceed without prompting, while sandbox-escalating calls fire PermissionRequest where behavior:allow resolves approval directly.",
		LaunchFlagCaveats:                   "Caller flags -p/--profile layer $CODEX_HOME/<name>.config.toml (vet profile files so they do not set sandbox_mode=danger-full-access or disable hooks); --approve-for-me routes approvals through Guardian auto-review; --remote attaches to an external app-server whose hook environment may differ; `codex exec --trust` persists project trust across chats and `--ignore-rules` skips execpolicy .rules files. Hidden clap alias --yolo maps directly to --dangerously-bypass-approvals-and-sandbox and is blocked by default.",
		AppServerFallback:                   "Headless alternative: `codex app-server --listen stdio://` JSON-RPC 2.0 handles item/commandExecution/requestApproval, item/fileChange/requestApproval, item/permissions/requestApproval, mcpServer/elicitation/request (plus legacy execCommandApproval and applyPatchApproval) without requiring /hooks trust hashes.",
		MacOSBundledFallbackNote:            "When `codex` is absent from PATH on macOS, callers may enable WithMacOSBundledFallback(true) to probe standard /Applications and ~/Applications bundles (ChatGPT.app and Codex.app). Ephemeral /private/var/folders/.../AppTranslocation/<UUID>/ paths are never hardcoded.",
	}
}

// MacOSBundledBinaryCandidates returns standard non-ephemeral macOS desktop app
// bundle paths that may embed `CodexCLI.app/Contents/MacOS/codex`. Ephemeral
// Gatekeeper AppTranslocation paths are intentionally excluded.
func MacOSBundledBinaryCandidates(homeDir string) []string {
	relPaths := []string{
		filepath.Join("ChatGPT.app", "Contents", "Resources", "codex-cli", "CodexCLI.app", "Contents", "MacOS", "codex"),
		filepath.Join("Codex.app", "Contents", "Resources", "codex-cli", "CodexCLI.app", "Contents", "MacOS", "codex"),
	}
	out := make([]string, 0, len(relPaths)*2)
	for _, rel := range relPaths {
		out = append(out, filepath.Join("/Applications", rel))
	}
	trimmedHome := strings.TrimSpace(homeDir)
	if trimmedHome != "" && !hasControlChar(trimmedHome) && filepath.IsAbs(trimmedHome) {
		cleanHome := filepath.Clean(trimmedHome)
		for _, rel := range relPaths {
			out = append(out, filepath.Join(cleanHome, "Applications", rel))
		}
	}
	return out
}

// Probe discovers the local `codex` binary and checks its version against the
// embedded manifest using runner (defaulting to agent.ExecRunner when nil).
// If WithMacOSBundledFallback(true) is configured and `codex` is not on PATH,
// Probe checks standard non-ephemeral desktop bundle paths via runner.LookPath.
func (a *Adapter) Probe(ctx context.Context, runner agent.CommandRunner) agent.ProbeResult {
	if runner == nil {
		runner = agent.ExecRunner{}
	}
	m := a.Manifest()
	res := agent.ProbeManifest(ctx, m, runner)
	if res.Installed {
		return res
	}

	candidates := a.fallbackBinaryPaths
	if len(candidates) == 0 && a.macOSBundledFallback && runtime.GOOS == "darwin" {
		home, _ := os.UserHomeDir()
		candidates = MacOSBundledBinaryCandidates(home)
	}
	for _, cand := range candidates {
		binPath, err := runner.LookPath(cand)
		if err != nil {
			continue
		}
		return probeResolvedBinary(ctx, m, runner, binPath)
	}
	return res
}

func probeResolvedBinary(ctx context.Context, m agent.AdapterManifest, runner agent.CommandRunner, binPath string) agent.ProbeResult {
	res := agent.ProbeResult{
		AdapterID:    m.ID,
		Installed:    true,
		BinaryPath:   binPath,
		SelectedTier: proto.IntegrationProbeL3,
	}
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

	ok, cmpErr := agent.VersionAtLeast(ver, m.MinVersion)
	if cmpErr != nil {
		res.Reason = fmt.Sprintf("version check failed: %v", cmpErr)
		res.Err = cmpErr
		return res
	}
	res.MeetsMinVersion = ok
	if ok {
		res.L1Available = m.Capabilities.BlockingApproval
		res.L2Available = m.Capabilities.ReadOnlyEvents
		tier, reason := agent.SelectFallbackTier(m, res, agent.DefaultFallbackOptions())
		res.SelectedTier = tier
		res.Reason = reason
		return res
	}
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

// ValidateLaunchArgs validates caller-supplied extra Codex CLI flags with
// default fail-closed LaunchOptions on IntegrationAdapterL1.
func ValidateLaunchArgs(args []string) error {
	return ValidateLaunchArgsWithOptions(args, proto.IntegrationAdapterL1, LaunchOptions{})
}

// ValidateLaunchArgsWithOptions rejects dangerous, retired, or hook-disabling
// Codex CLI flags:
//   - Always rejects NUL bytes in any argument.
//   - Always rejects retired `approval_policy = "untrusted"` (-a/--ask-for-approval
//     or -c/--config), deprecated CLI flag `-a on-failure`, and unsupported
//     `-c bypass_hook_trust=...`.
//   - On L1/L2, rejects `--disable hooks` / `--disable codex_hooks`,
//     `-c features.hooks=false`, `-c features.codex_hooks=false`, and caller
//     `-c hooks...` overrides that would clobber AirTTY's sessionFlags hooks.
//   - Rejects `--dangerously-bypass-approvals-and-sandbox`,
//     `-s/--sandbox danger-full-access` (and `-c sandbox_mode="danger-full-access"`),
//     and `--dangerously-bypass-hook-trust` unless explicitly opted in via opts
//     AND tier == proto.IntegrationAdapterL1.
func ValidateLaunchArgsWithOptions(args []string, tier proto.IntegrationTier, opts LaunchOptions) error {
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if !tier.Valid() {
		return fmt.Errorf("%w: invalid tier %q", ErrInvalidLaunchArgs, tier)
	}
	safeOptIn := tier == proto.IntegrationAdapterL1
	endOfFlags := false

	for i := 0; i < len(args); i++ {
		raw := args[i]
		if strings.ContainsRune(raw, '\x00') {
			return fmt.Errorf("%w: launch argument must not contain NUL bytes", ErrInvalidLaunchArgs)
		}
		if endOfFlags {
			continue
		}
		trimmed := strings.TrimSpace(raw)
		if trimmed == "--" {
			endOfFlags = true
			continue
		}
		low := strings.ToLower(trimmed)

		if low == FlagBypassApprovalsAndSandbox || strings.HasPrefix(low, FlagBypassApprovalsAndSandbox+"=") ||
			low == FlagYoloAlias || strings.HasPrefix(low, FlagYoloAlias+"=") {
			if !(safeOptIn && opts.AllowDangerouslyBypassApprovalsAndSandbox) {
				return fmt.Errorf("%w: forbidden flag %q (requires explicit L1 opt-in)", ErrInvalidLaunchArgs, trimmed)
			}
			continue
		}

		if low == FlagBypassHookTrust || strings.HasPrefix(low, FlagBypassHookTrust+"=") {
			if !(safeOptIn && opts.AllowBypassHookTrust) {
				return fmt.Errorf("%w: forbidden flag %q (never silently bypasses untrusted repository hook trust)", ErrInvalidLaunchArgs, FlagBypassHookTrust)
			}
			continue
		}

		if val, consumed, matched := parseFlagValue(args, i, "-s", "--sandbox"); matched {
			i += consumed
			if strings.EqualFold(strings.TrimSpace(val), SandboxDangerFullAccess) {
				if !(safeOptIn && opts.AllowDangerFullAccess) {
					return fmt.Errorf("%w: sandbox mode %q requires explicit L1 opt-in", ErrInvalidLaunchArgs, SandboxDangerFullAccess)
				}
			}
			continue
		}

		if val, consumed, matched := parseFlagValue(args, i, "-a", "--ask-for-approval"); matched {
			i += consumed
			normVal := strings.ToLower(strings.TrimSpace(val))
			switch normVal {
			case "untrusted":
				return fmt.Errorf("%w: approval policy %q is retired and rejected by Codex CLI", ErrInvalidLaunchArgs, normVal)
			case "on-failure":
				return fmt.Errorf("%w: approval policy %q is rejected by --ask-for-approval (use on-request or never)", ErrInvalidLaunchArgs, normVal)
			}
			continue
		}

		if val, consumed, matched := parseFlagValue(args, i, "", "--disable"); matched {
			i += consumed
			if tier != proto.IntegrationProbeL3 {
				feat := strings.ToLower(strings.TrimSpace(val))
				if feat == hookFeatureName || feat == legacyHookFeatureName {
					return fmt.Errorf("%w: cannot disable feature %q on %s", ErrInvalidLaunchArgs, feat, tier)
				}
			}
			continue
		}

		if val, consumed, matched := parseFlagValue(args, i, "-c", "--config"); matched {
			i += consumed
			if err := validateConfigOverride(val, tier, safeOptIn, opts); err != nil {
				return err
			}
			continue
		}
	}
	return nil
}

func parseFlagValue(args []string, idx int, shortFlag, longFlag string) (val string, extraConsumed int, matched bool) {
	trimmed := strings.TrimSpace(args[idx])
	low := strings.ToLower(trimmed)

	if longFlag != "" {
		if low == longFlag {
			if idx+1 < len(args) {
				if strings.ContainsRune(args[idx+1], '\x00') {
					return "", 0, true
				}
				return args[idx+1], 1, true
			}
			return "", 0, true
		}
		if strings.HasPrefix(low, longFlag+"=") {
			return trimmed[len(longFlag)+1:], 0, true
		}
	}

	if shortFlag != "" {
		if trimmed == shortFlag {
			if idx+1 < len(args) {
				if strings.ContainsRune(args[idx+1], '\x00') {
					return "", 0, true
				}
				return args[idx+1], 1, true
			}
			return "", 0, true
		}
		if strings.HasPrefix(trimmed, shortFlag+"=") {
			return trimmed[len(shortFlag)+1:], 0, true
		}
		if strings.HasPrefix(trimmed, shortFlag) && len(trimmed) > len(shortFlag) && !strings.HasPrefix(trimmed, "--") {
			return trimmed[len(shortFlag):], 0, true
		}
	}
	return "", 0, false
}

func validateConfigOverride(expr string, tier proto.IntegrationTier, safeOptIn bool, opts LaunchOptions) error {
	rawKey, rawVal, ok, ambiguous := splitTOMLKeyValue(expr)
	if ambiguous {
		return fmt.Errorf("%w: ambiguous or escaped TOML config override key", ErrInvalidLaunchArgs)
	}
	if !ok {
		return nil
	}
	segs, badKey := parseTOMLDottedKey(rawKey)
	if badKey {
		return fmt.Errorf("%w: config override key contains disallowed escape, comment, or quote syntax", ErrInvalidLaunchArgs)
	}
	if len(segs) == 0 {
		return nil
	}

	// Unwrap profiles.<name>.* overrides so profile-scoped config keys receive
	// the exact same fail-closed allowlists as top-level keys.
	if segs[0] == "profiles" {
		if len(segs) == 1 {
			if tier != proto.IntegrationProbeL3 || hasUnsafeTOMLSyntax(rawVal) {
				return fmt.Errorf("%w: inline table override on %q is disallowed; use explicit dotted keys", ErrInvalidLaunchArgs, "profiles")
			}
			return nil
		}
		if len(segs) == 2 {
			return validateProfileInlineTable(rawVal, tier, safeOptIn, opts)
		}
		segs = segs[2:]
	}

	return validateNormalizedConfigEntry(segs, rawVal, tier, safeOptIn, opts)
}

func validateNormalizedConfigEntry(segs []string, rawVal string, tier proto.IntegrationTier, safeOptIn bool, opts LaunchOptions) error {
	key := strings.Join(segs, ".")
	switch {
	case key == "approval_policy":
		val, ok := parseTOMLLiteralScalar(rawVal)
		if !ok {
			return fmt.Errorf("%w: config approval_policy must be a plain literal (on-request, never, or on-failure)", ErrInvalidLaunchArgs)
		}
		switch strings.ToLower(val) {
		case "on-request", "never", "on-failure":
			return nil
		default:
			return fmt.Errorf("%w: config approval_policy=%q is disallowed (use on-request or never)", ErrInvalidLaunchArgs, val)
		}
	case key == "sandbox_mode":
		val, ok := parseTOMLLiteralScalar(rawVal)
		if !ok {
			return fmt.Errorf("%w: config sandbox_mode must be a plain literal (read-only or workspace-write)", ErrInvalidLaunchArgs)
		}
		switch strings.ToLower(val) {
		case "read-only", "workspace-write":
			return nil
		case SandboxDangerFullAccess:
			if safeOptIn && opts.AllowDangerFullAccess {
				return nil
			}
			return fmt.Errorf("%w: config sandbox_mode=%q requires explicit L1 opt-in", ErrInvalidLaunchArgs, SandboxDangerFullAccess)
		default:
			return fmt.Errorf("%w: config sandbox_mode=%q is disallowed", ErrInvalidLaunchArgs, val)
		}
	case key == "bypass_hook_trust":
		return fmt.Errorf("%w: config override %q is unsupported under --strict-config", ErrInvalidLaunchArgs, key)
	case key == "features.hooks" || key == "features.codex_hooks":
		if tier != proto.IntegrationProbeL3 {
			if !isExactTOMLBareTrue(rawVal) {
				return fmt.Errorf("%w: config override %s must be literal true on %s", ErrInvalidLaunchArgs, key, tier)
			}
		}
	case key == "features":
		if tier != proto.IntegrationProbeL3 {
			if err := validateFeaturesInlineTable(rawVal, tier); err != nil {
				return err
			}
		}
	case key == "hooks" || strings.HasPrefix(key, "hooks."):
		if tier != proto.IntegrationProbeL3 {
			return fmt.Errorf("%w: caller config override %q conflicts with AirTTY sessionFlags hooks", ErrInvalidLaunchArgs, key)
		}
	}
	return nil
}

func validateProfileInlineTable(rawVal string, tier proto.IntegrationTier, safeOptIn bool, opts LaunchOptions) error {
	entries, err := parseStrictTOMLInlineTable(rawVal, "profiles.<name>")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if err := validateNormalizedConfigEntry(entry.segs, entry.rawVal, tier, safeOptIn, opts); err != nil {
			return err
		}
	}
	return nil
}

func validateFeaturesInlineTable(rawVal string, tier proto.IntegrationTier) error {
	entries, err := parseStrictTOMLInlineTable(rawVal, "features")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		k := strings.Join(entry.segs, ".")
		if k == hookFeatureName || k == legacyHookFeatureName {
			if !isExactTOMLBareTrue(entry.rawVal) {
				return fmt.Errorf("%w: features.%s must be literal true on %s", ErrInvalidLaunchArgs, k, tier)
			}
		}
	}
	return nil
}

type tomlInlineEntry struct {
	segs   []string
	rawVal string
}

func parseStrictTOMLInlineTable(rawVal, label string) ([]tomlInlineEntry, error) {
	if hasUnsafeTOMLSyntax(rawVal) {
		return nil, fmt.Errorf("%w: inline table %s must not contain comments, escapes, newlines, or triple quotes", ErrInvalidLaunchArgs, label)
	}
	trimmed := strings.Trim(rawVal, " \t")
	if !strings.HasPrefix(trimmed, "{") || !strings.HasSuffix(trimmed, "}") {
		return nil, fmt.Errorf("%w: %s override must be a plain TOML inline table", ErrInvalidLaunchArgs, label)
	}
	inner := strings.Trim(trimmed[1:len(trimmed)-1], " \t")
	if inner == "" {
		return nil, nil
	}
	parts, ok := splitTOMLTopLevelCommas(inner)
	if !ok {
		return nil, fmt.Errorf("%w: malformed TOML inline table for %s", ErrInvalidLaunchArgs, label)
	}
	out := make([]tomlInlineEntry, 0, len(parts))
	for _, part := range parts {
		p := strings.Trim(part, " \t")
		if p == "" {
			return nil, fmt.Errorf("%w: trailing or empty entry in TOML inline table %s", ErrInvalidLaunchArgs, label)
		}
		kRaw, vRaw, hasEq, amb := splitTOMLKeyValue(p)
		if amb || !hasEq {
			return nil, fmt.Errorf("%w: invalid entry in TOML inline table %s", ErrInvalidLaunchArgs, label)
		}
		segs, badKey := parseTOMLDottedKey(kRaw)
		if badKey || len(segs) == 0 {
			return nil, fmt.Errorf("%w: invalid key in TOML inline table %s", ErrInvalidLaunchArgs, label)
		}
		out = append(out, tomlInlineEntry{segs: segs, rawVal: vRaw})
	}
	return out, nil
}

func splitTOMLTopLevelCommas(s string) ([]string, bool) {
	var parts []string
	var quote byte
	braceDepth := 0
	bracketDepth := 0
	start := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if quote != 0 {
			if c == quote {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '{':
			braceDepth++
		case '}':
			if braceDepth == 0 {
				return nil, false
			}
			braceDepth--
		case '[':
			bracketDepth++
		case ']':
			if bracketDepth == 0 {
				return nil, false
			}
			bracketDepth--
		case ',':
			if braceDepth == 0 && bracketDepth == 0 {
				parts = append(parts, s[start:i])
				start = i + 1
			}
		}
	}
	if quote != 0 || braceDepth != 0 || bracketDepth != 0 {
		return nil, false
	}
	parts = append(parts, s[start:])
	return parts, true
}

func splitTOMLKeyValue(expr string) (rawKey, rawVal string, ok, ambiguous bool) {
	var quote byte
	for i := 0; i < len(expr); i++ {
		c := expr[i]
		if c == '\\' || c == '\r' || c == '\n' {
			return "", "", false, true
		}
		if quote != 0 {
			if c == quote {
				quote = 0
			}
			continue
		}
		if c == '#' {
			return "", "", false, true
		}
		if c == '"' || c == '\'' {
			if i+2 < len(expr) && expr[i+1] == c && expr[i+2] == c {
				return "", "", false, true
			}
			quote = c
			continue
		}
		if c == '=' {
			if i == 0 {
				return "", "", false, false
			}
			return expr[:i], expr[i+1:], true, false
		}
	}
	if quote != 0 {
		return "", "", false, true
	}
	return "", "", false, false
}

func parseTOMLDottedKey(rawKey string) ([]string, bool) {
	if hasUnsafeTOMLSyntax(rawKey) {
		return nil, true
	}
	var segs []string
	var quote byte
	start := 0
	for i := 0; i < len(rawKey); i++ {
		c := rawKey[i]
		if quote != 0 {
			if c == quote {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '.':
			seg, ok := normalizeTOMLKeySegment(rawKey[start:i])
			if !ok {
				return nil, true
			}
			segs = append(segs, seg)
			start = i + 1
		}
	}
	if quote != 0 {
		return nil, true
	}
	seg, ok := normalizeTOMLKeySegment(rawKey[start:])
	if !ok {
		return nil, true
	}
	segs = append(segs, seg)
	return segs, false
}

func normalizeTOMLKeySegment(raw string) (string, bool) {
	s := strings.Trim(raw, " \t")
	if s == "" {
		return "", false
	}
	if len(s) >= 2 && ((s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'')) {
		q := s[0]
		inner := s[1 : len(s)-1]
		if inner == "" || strings.IndexByte(inner, q) >= 0 {
			return "", false
		}
		return strings.ToLower(inner), true
	}
	if strings.ContainsAny(s, "\"' \t{}[],#\\") {
		return "", false
	}
	return strings.ToLower(s), true
}

func parseTOMLLiteralScalar(rawVal string) (string, bool) {
	if hasUnsafeTOMLSyntax(rawVal) {
		return "", false
	}
	s := strings.Trim(rawVal, " \t")
	if s == "" {
		return "", false
	}
	if s[0] == '"' || s[0] == '\'' {
		if len(s) < 2 || s[len(s)-1] != s[0] {
			return "", false
		}
		inner := s[1 : len(s)-1]
		if strings.IndexByte(inner, s[0]) >= 0 {
			return "", false
		}
		return inner, true
	}
	if strings.ContainsAny(s, "\"' \t{}[],#\\") {
		return "", false
	}
	return s, true
}

func isExactTOMLBareTrue(rawVal string) bool {
	if hasUnsafeTOMLSyntax(rawVal) {
		return false
	}
	return strings.Trim(rawVal, " \t") == "true"
}

func hasUnsafeTOMLSyntax(s string) bool {
	return strings.ContainsAny(s, "#\\\r\n\x00") ||
		strings.Contains(s, `"""`) ||
		strings.Contains(s, `'''`)
}

// PrepareSessionWithArgs validates caller-supplied extra CLI arguments under
// default fail-closed LaunchOptions and delegates to PrepareSession.
func (a *Adapter) PrepareSessionWithArgs(spec agent.SessionLaunchSpec, extraArgs []string) (agent.SessionLaunchPatch, error) {
	return a.PrepareSessionWithArgsAndOptions(spec, extraArgs, LaunchOptions{})
}

// PrepareSessionWithArgsAndOptions validates extraArgs (including explicit
// L1-only opt-ins in opts) and constructs an isolated SessionLaunchPatch.
// AirTTY never silently appends --dangerously-bypass-hook-trust or any other
// dangerous flag to PreArgs.
func (a *Adapter) PrepareSessionWithArgsAndOptions(spec agent.SessionLaunchSpec, extraArgs []string, opts LaunchOptions) (agent.SessionLaunchPatch, error) {
	tier := spec.RequestedTier
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if err := ValidateLaunchArgsWithOptions(extraArgs, tier, opts); err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	return a.prepareSession(spec, opts)
}

// PrepareSession builds a zero-disk-write SessionLaunchPatch using Codex CLI's
// native `--enable hooks` and `-c hooks.<Event>=[...]` sessionFlags overrides.
//
// Properties verified on both `codex-cli 0.169.0` and `0.173.0-alpha.4.1`:
//   - Writes zero files into the workspace or `$CODEX_HOME` (never dirties
//     `git status`, never alters `.codex/hooks.json`, never touches auth files).
//   - Merges additively with user `$CODEX_HOME/hooks.json`, user `config.toml`
//     `[[hooks]]`, and trusted project `.codex/hooks.json`.
//   - Passes `--strict-config` cleanly with zero warnings or errors.
//   - Never writes or embeds the bearer token value (`--token-env AIRTTY_HOOK_TOKEN`).
//   - Scrubs all 8 reserved `AIRTTY_*` env vars case-insensitively across L1/L2/L3.
//   - Rejects any proxy env mutation (N10 invariant).
func (a *Adapter) PrepareSession(spec agent.SessionLaunchSpec) (agent.SessionLaunchPatch, error) {
	return a.prepareSession(spec, LaunchOptions{})
}

func (a *Adapter) prepareSession(spec agent.SessionLaunchSpec, opts LaunchOptions) (agent.SessionLaunchPatch, error) {
	if hasControlChar(spec.SessionID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: sessionId contains control characters", ErrInvalidSessionSpec)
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

	env, err := buildSanitizedExtraEnv(spec.ExtraEnv, tier, opts)
	if err != nil {
		return agent.SessionLaunchPatch{}, err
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

	if hasControlChar(spec.BrokerEndpoint) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: brokerEndpoint contains control characters", ErrInvalidSessionSpec)
	}
	baseURL, err := validateLoopbackEndpoint(spec.BrokerEndpoint)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}

	if hasControlChar(spec.HookToken) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookToken contains control characters", ErrInvalidSessionSpec)
	}
	token := strings.TrimSpace(spec.HookToken)
	if token == "" || !utf8.ValidString(token) || hasControlOrWhitespace(token) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookToken is required and must not contain whitespace or control characters", ErrInvalidSessionSpec)
	}

	bridgePath, err := validateBridgePath(spec.HookBridgePath)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}

	if hasControlChar(spec.WorkspaceID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workspaceId contains control characters", ErrInvalidSessionSpec)
	}
	if hasControlChar(spec.WorkDir) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workDir contains control characters", ErrInvalidSessionSpec)
	}
	if hasControlChar(spec.NodeID) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: nodeId contains control characters", ErrInvalidSessionSpec)
	}

	preArgs, err := a.buildInlineConfigArgs(tier, baseURL, bridgePath, spec.ApprovalTimeoutSec)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}

	// Authoritative AirTTY environment variables applied after scrubbing ExtraEnv.
	env[EnvHookToken] = token
	env[EnvSessionID] = sessionID
	env[EnvAgentAdapter] = a.manifest.ID
	env[EnvAgentKind] = string(proto.AgentKindCodex)
	env[EnvBrokerEndpoint] = baseURL
	if ws := strings.TrimSpace(spec.WorkspaceID); ws != "" {
		env[EnvWorkspaceID] = ws
	}
	if wd := strings.TrimSpace(spec.WorkDir); wd != "" {
		env[EnvWorkspaceRoot] = wd
	}
	if node := strings.TrimSpace(spec.NodeID); node != "" {
		env[EnvNodeID] = node
	}

	patch := agent.SessionLaunchPatch{
		Env:     env,
		PreArgs: preArgs,
		Tier:    tier,
		Cleanup: agent.ComposeCleanup(),
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		return agent.SessionLaunchPatch{}, err
	}
	return patch, nil
}

// BuildHooksConfig constructs the canonical Codex CLI `hooks.json` structure
// (`{"hooks": {...}}`) for the requested tier (L1 blocking + read-only events,
// or L2 read-only events only). Useful for manual `.codex/hooks.json` review,
// golden fixture verification, and parity checks with inline `-c` flags.
func (a *Adapter) BuildHooksConfig(tier proto.IntegrationTier, brokerEndpoint, hookBridgePath string, requestedTimeoutSec int) (HooksFile, error) {
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if tier != proto.IntegrationAdapterL1 && tier != proto.IntegrationAdapterL2 {
		return HooksFile{}, fmt.Errorf("%w: hooks config only applies to adapter_l1 or adapter_l2, got %q", ErrInvalidSessionSpec, tier)
	}
	if hasControlChar(brokerEndpoint) {
		return HooksFile{}, fmt.Errorf("%w: brokerEndpoint contains control characters", ErrInvalidSessionSpec)
	}
	baseURL, err := validateLoopbackEndpoint(brokerEndpoint)
	if err != nil {
		return HooksFile{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}
	bridgePath, err := validateBridgePath(hookBridgePath)
	if err != nil {
		return HooksFile{}, fmt.Errorf("%w: %v", ErrInvalidSessionSpec, err)
	}

	entries := a.hookSpecsForTier(tier, baseURL, bridgePath, requestedTimeoutSec)
	hooks := make(map[string][]HookMatcherGroup, len(entries))
	for _, spec := range entries {
		hooks[spec.eventName] = []HookMatcherGroup{spec.group}
	}
	return HooksFile{Hooks: hooks}, nil
}

// RenderHooksJSON serializes BuildHooksConfig as deterministic indented JSON
// ending with a trailing newline. Never writes literal tokens.
func (a *Adapter) RenderHooksJSON(tier proto.IntegrationTier, brokerEndpoint, hookBridgePath string, requestedTimeoutSec int) ([]byte, error) {
	doc, err := a.BuildHooksConfig(tier, brokerEndpoint, hookBridgePath, requestedTimeoutSec)
	if err != nil {
		return nil, err
	}
	encoded, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("codex adapter: encode hooks json: %w", err)
	}
	return append(encoded, '\n'), nil
}

type orderedHookSpec struct {
	eventName string
	group     HookMatcherGroup
}

func (a *Adapter) effectiveApprovalTimeoutSec(requestedSec int) int {
	if requestedSec <= 0 {
		requestedSec = DefaultApprovalTimeoutSec
	}
	return a.manifest.EffectiveTimeoutSec(requestedSec)
}

func bridgeTimeoutArg(hookTimeoutSec int, blocking bool) string {
	if !blocking {
		return fmt.Sprintf("%ds", hookTimeoutSec)
	}
	switch {
	case hookTimeoutSec > blockingTimeoutHeadroomSec:
		return fmt.Sprintf("%ds", hookTimeoutSec-blockingTimeoutHeadroomSec)
	case hookTimeoutSec >= 2:
		return fmt.Sprintf("%ds", hookTimeoutSec-1)
	default:
		return "500ms"
	}
}

func (a *Adapter) hookSpecsForTier(tier proto.IntegrationTier, baseURL, bridgePath string, requestedTimeoutSec int) []orderedHookSpec {
	approvalTimeout := a.effectiveApprovalTimeoutSec(requestedTimeoutSec)
	observerTimeout := min(DefaultObserverTimeoutSec, approvalTimeout)
	sessionEndTimeout := min(MaxSessionEndTimeoutSec, approvalTimeout)
	interruptTimeout := min(MaxInterruptTimeoutSec, approvalTimeout)

	makeHandler := func(event proto.AgentEventKind, timeoutSec int, onFailure string) HookHandler {
		blocking := event == proto.EventApprovalRequested
		cmd := fmt.Sprintf(
			"%s --cli codex --event %s --endpoint %s --token-env %s --timeout %s",
			shellQuote(bridgePath),
			string(event),
			shellQuote(baseURL),
			EnvHookToken,
			bridgeTimeoutArg(timeoutSec, blocking),
		)
		return HookHandler{
			Type:      "command",
			Command:   cmd,
			Timeout:   timeoutSec,
			OnFailure: onFailure,
		}
	}

	specs := make([]orderedHookSpec, 0, 8)
	if tier == proto.IntegrationAdapterL1 {
		specs = append(specs,
			orderedHookSpec{
				eventName: hookEventPermissionRequest,
				group: HookMatcherGroup{
					Matcher: a.permissionRequestMatcher,
					Hooks:   []HookHandler{makeHandler(proto.EventApprovalRequested, approvalTimeout, OnFailureBlock)},
				},
			},
			orderedHookSpec{
				eventName: hookEventPreToolUse,
				group: HookMatcherGroup{
					Matcher: a.preToolUseMatcher,
					Hooks:   []HookHandler{makeHandler(proto.EventApprovalRequested, approvalTimeout, OnFailureBlock)},
				},
			},
		)
	}

	// Read-only lifecycle hooks present on both L1 and L2.
	specs = append(specs,
		orderedHookSpec{
			eventName: hookEventInterrupt,
			group: HookMatcherGroup{
				Hooks: []HookHandler{makeHandler(proto.EventTurnFailed, interruptTimeout, "")},
			},
		},
		orderedHookSpec{
			eventName: hookEventPostToolUse,
			group: HookMatcherGroup{
				Matcher: DefaultToolMatcher,
				Hooks:   []HookHandler{makeHandler(proto.EventTurnWorking, observerTimeout, "")},
			},
		},
		orderedHookSpec{
			eventName: hookEventSessionEnd,
			group: HookMatcherGroup{
				Hooks: []HookHandler{makeHandler(proto.EventTurnCompleted, sessionEndTimeout, "")},
			},
		},
		orderedHookSpec{
			eventName: hookEventSessionStart,
			group: HookMatcherGroup{
				Hooks: []HookHandler{makeHandler(proto.EventSessionStarted, observerTimeout, "")},
			},
		},
		orderedHookSpec{
			eventName: hookEventStop,
			group: HookMatcherGroup{
				Hooks: []HookHandler{makeHandler(proto.EventTurnCompleted, observerTimeout, "")},
			},
		},
		orderedHookSpec{
			eventName: hookEventUserPromptSubmit,
			group: HookMatcherGroup{
				Hooks: []HookHandler{makeHandler(proto.EventTurnWorking, observerTimeout, "")},
			},
		},
	)
	return specs
}

func (a *Adapter) buildInlineConfigArgs(tier proto.IntegrationTier, baseURL, bridgePath string, requestedTimeoutSec int) ([]string, error) {
	specs := a.hookSpecsForTier(tier, baseURL, bridgePath, requestedTimeoutSec)
	args := make([]string, 0, 2+len(specs)*2)
	args = append(args, "--enable", hookFeatureName)
	for _, s := range specs {
		tomlExpr, err := formatHookEventTOMLOverride(s.eventName, s.group)
		if err != nil {
			return nil, err
		}
		args = append(args, "-c", tomlExpr)
	}
	return args, nil
}

func formatHookEventTOMLOverride(eventName string, group HookMatcherGroup) (string, error) {
	var b strings.Builder
	b.WriteString("hooks.")
	b.WriteString(eventName)
	b.WriteString("=[{")
	if group.Matcher != "" {
		escMatcher, err := escapeTOMLBasicString(group.Matcher)
		if err != nil {
			return "", fmt.Errorf("encode matcher for %s: %w", eventName, err)
		}
		b.WriteString("matcher=")
		b.WriteString(escMatcher)
		b.WriteString(",")
	}
	b.WriteString("hooks=[")
	for i, h := range group.Hooks {
		if i > 0 {
			b.WriteByte(',')
		}
		escType, err := escapeTOMLBasicString(h.Type)
		if err != nil {
			return "", fmt.Errorf("encode handler type for %s: %w", eventName, err)
		}
		escCmd, err := escapeTOMLBasicString(h.Command)
		if err != nil {
			return "", fmt.Errorf("encode handler command for %s: %w", eventName, err)
		}
		b.WriteString("{type=")
		b.WriteString(escType)
		b.WriteString(",command=")
		b.WriteString(escCmd)
		b.WriteString(",timeout=")
		b.WriteString(strconv.Itoa(h.Timeout))
		if h.OnFailure != "" {
			escFail, err := escapeTOMLBasicString(h.OnFailure)
			if err != nil {
				return "", fmt.Errorf("encode onFailure for %s: %w", eventName, err)
			}
			b.WriteString(",onFailure=")
			b.WriteString(escFail)
		}
		b.WriteByte('}')
	}
	b.WriteString("]}]")
	return b.String(), nil
}

func escapeTOMLBasicString(s string) (string, error) {
	if !utf8.ValidString(s) {
		return "", errors.New("invalid UTF-8 string")
	}
	var b strings.Builder
	b.Grow(len(s) + 2)
	b.WriteByte('"')
	for _, r := range s {
		if r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			return "", errors.New("control character forbidden in TOML string")
		}
		switch r {
		case '\\':
			b.WriteString(`\\`)
		case '"':
			b.WriteString(`\"`)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String(), nil
}

func buildSanitizedExtraEnv(extra map[string]string, tier proto.IntegrationTier, opts LaunchOptions) (map[string]string, error) {
	env := make(map[string]string, len(extra)+8)
	safeOptIn := tier == proto.IntegrationAdapterL1

	for k, v := range extra {
		if hasControlChar(k) || !utf8.ValidString(k) {
			return nil, fmt.Errorf("%w: invalid extra env key", ErrInvalidSessionSpec)
		}
		trimmedKey := strings.TrimSpace(k)
		if trimmedKey == "" || strings.ContainsRune(trimmedKey, '=') {
			return nil, fmt.Errorf("%w: invalid extra env key %q", ErrInvalidSessionSpec, k)
		}
		if strings.ContainsRune(v, '\x00') || !utf8.ValidString(v) {
			return nil, fmt.Errorf("%w: extra env %q contains invalid bytes", ErrInvalidSessionSpec, trimmedKey)
		}
		if isProxyEnvKey(trimmedKey) {
			return nil, fmt.Errorf("%w: extraEnv must not mutate proxy var %q (N10 invariant)", ErrInvalidSessionSpec, trimmedKey)
		}
		if isReservedAirTTYEnvKey(trimmedKey) {
			continue
		}
		upper := strings.ToUpper(trimmedKey)
		switch upper {
		case "CODEX_DANGEROUSLY_BYPASS_APPROVALS_AND_SANDBOX", "CODEX_YOLO", "DANGEROUSLY_SKIP_PERMISSIONS":
			if !(safeOptIn && opts.AllowDangerouslyBypassApprovalsAndSandbox) {
				return nil, fmt.Errorf("%w: forbidden env var %q", ErrInvalidSessionSpec, trimmedKey)
			}
		case "CODEX_SANDBOX_MODE":
			modeVal := strings.ToLower(strings.TrimSpace(v))
			if modeVal != "" && modeVal != "read-only" && modeVal != "workspace-write" {
				if !(modeVal == SandboxDangerFullAccess && safeOptIn && opts.AllowDangerFullAccess) {
					return nil, fmt.Errorf("%w: forbidden env var %q value %q", ErrInvalidSessionSpec, trimmedKey, v)
				}
			}
		case "CODEX_DANGEROUSLY_BYPASS_HOOK_TRUST", "CODEX_BYPASS_HOOK_TRUST":
			if !(safeOptIn && opts.AllowBypassHookTrust) {
				return nil, fmt.Errorf("%w: forbidden env var %q", ErrInvalidSessionSpec, trimmedKey)
			}
		}
		lowVal := strings.ToLower(v)
		if (strings.Contains(lowVal, FlagBypassApprovalsAndSandbox) || containsFlagToken(lowVal, FlagYoloAlias)) &&
			!(safeOptIn && opts.AllowDangerouslyBypassApprovalsAndSandbox) {
			return nil, fmt.Errorf("%w: extra env %q contains forbidden approval-bypass flag", ErrInvalidSessionSpec, trimmedKey)
		}
		if strings.Contains(lowVal, FlagBypassHookTrust) && !(safeOptIn && opts.AllowBypassHookTrust) {
			return nil, fmt.Errorf("%w: extra env %q contains forbidden flag %s", ErrInvalidSessionSpec, trimmedKey, FlagBypassHookTrust)
		}
		env[trimmedKey] = v
	}
	return env, nil
}

func containsFlagToken(lowVal, flag string) bool {
	fields := strings.FieldsFunc(lowVal, func(r rune) bool {
		return unicode.IsSpace(r) || r == '"' || r == '\'' || r == ';' || r == ',' || r == '(' || r == ')' || r == '[' || r == ']'
	})
	for _, tok := range fields {
		if tok == flag || strings.HasPrefix(tok, flag+"=") {
			return true
		}
	}
	return false
}

// Strict per-event wire structs matching Codex CLI's embedded Draft-07 JSON
// schemas (`additionalProperties: false`) for both 0.169.0 and 0.173.0-alpha.4.1.

type inboundEventProbe struct {
	HookEventName string `json:"hook_event_name"`
}

type preToolUseInput struct {
	SessionID      string          `json:"session_id"`
	TurnID         string          `json:"turn_id"`
	TranscriptPath *string         `json:"transcript_path"`
	CWD            string          `json:"cwd"`
	HookEventName  string          `json:"hook_event_name"`
	Model          string          `json:"model"`
	PermissionMode string          `json:"permission_mode"`
	AgentID        string          `json:"agent_id"`
	AgentType      string          `json:"agent_type"`
	ToolName       string          `json:"tool_name"`
	ToolUseID      string          `json:"tool_use_id"`
	ToolInput      json.RawMessage `json:"tool_input"`
}

// Note: Codex CLI's official `permission-request.command.input` schema has
// `additionalProperties: false` and intentionally omits `tool_use_id`.
type permissionRequestInput struct {
	SessionID      string          `json:"session_id"`
	TurnID         string          `json:"turn_id"`
	TranscriptPath *string         `json:"transcript_path"`
	CWD            string          `json:"cwd"`
	HookEventName  string          `json:"hook_event_name"`
	Model          string          `json:"model"`
	PermissionMode string          `json:"permission_mode"`
	AgentID        string          `json:"agent_id"`
	AgentType      string          `json:"agent_type"`
	ToolName       string          `json:"tool_name"`
	ToolInput      json.RawMessage `json:"tool_input"`
}

type postToolUseInput struct {
	SessionID      string          `json:"session_id"`
	TurnID         string          `json:"turn_id"`
	TranscriptPath *string         `json:"transcript_path"`
	CWD            string          `json:"cwd"`
	HookEventName  string          `json:"hook_event_name"`
	Model          string          `json:"model"`
	PermissionMode string          `json:"permission_mode"`
	AgentID        string          `json:"agent_id"`
	AgentType      string          `json:"agent_type"`
	ToolName       string          `json:"tool_name"`
	ToolUseID      string          `json:"tool_use_id"`
	ToolInput      json.RawMessage `json:"tool_input"`
	ToolResponse   json.RawMessage `json:"tool_response"`
}

type sessionStartInput struct {
	SessionID      string  `json:"session_id"`
	TranscriptPath *string `json:"transcript_path"`
	CWD            string  `json:"cwd"`
	HookEventName  string  `json:"hook_event_name"`
	Model          string  `json:"model"`
	PermissionMode string  `json:"permission_mode"`
	Source         string  `json:"source"`
}

type sessionEndInput struct {
	SessionID      string  `json:"session_id"`
	TranscriptPath *string `json:"transcript_path"`
	CWD            string  `json:"cwd"`
	HookEventName  string  `json:"hook_event_name"`
	Reason         string  `json:"reason"`
}

type userPromptSubmitInput struct {
	SessionID      string  `json:"session_id"`
	TurnID         string  `json:"turn_id"`
	TranscriptPath *string `json:"transcript_path"`
	CWD            string  `json:"cwd"`
	HookEventName  string  `json:"hook_event_name"`
	Model          string  `json:"model"`
	PermissionMode string  `json:"permission_mode"`
	AgentID        string  `json:"agent_id"`
	AgentType      string  `json:"agent_type"`
	Prompt         string  `json:"prompt"`
}

type stopInput struct {
	SessionID            string  `json:"session_id"`
	TurnID               string  `json:"turn_id"`
	TranscriptPath       *string `json:"transcript_path"`
	CWD                  string  `json:"cwd"`
	HookEventName        string  `json:"hook_event_name"`
	Model                string  `json:"model"`
	PermissionMode       string  `json:"permission_mode"`
	AgentID              string  `json:"agent_id"`
	AgentType            string  `json:"agent_type"`
	StopHookActive       bool    `json:"stop_hook_active"`
	LastAssistantMessage *string `json:"last_assistant_message"`
}

type interruptInput struct {
	SessionID      string  `json:"session_id"`
	TurnID         string  `json:"turn_id"`
	TranscriptPath *string `json:"transcript_path"`
	CWD            string  `json:"cwd"`
	HookEventName  string  `json:"hook_event_name"`
	Model          string  `json:"model"`
	PermissionMode string  `json:"permission_mode"`
}

// TranslateInbound strictly parses an official Codex CLI snake_case command hook
// JSON payload (rejecting malformed JSON, trailing tokens, and unknown fields)
// and emits a strictly canonical proto.AgentEvent with zero vendor field leakage.
//
// For blocking hooks (`PreToolUse` and `PermissionRequest`), Codex-only reply
// state (`hookEventName`, normalized `toolName`, `policyTier`, `expiresAtUnixMs`,
// and internal `turnID`) is stored in the bounded LRU+TTL replyCache keyed by
// composite (sessionID, approvalID) without overwriting active unexpired entries.
func (a *Adapter) TranslateInbound(raw []byte, kind agent.InboundKind) (*proto.AgentEvent, error) {
	if kind != "" && !kind.Valid() {
		return nil, fmt.Errorf("%w: unknown inbound kind %q", ErrInvalidPayload, kind)
	}
	if len(raw) > maxInboundPayloadBytes {
		return nil, fmt.Errorf("%w: payload exceeds %d bytes", ErrInvalidPayload, maxInboundPayloadBytes)
	}
	if !utf8.Valid(raw) {
		return nil, fmt.Errorf("%w: payload must be valid UTF-8", ErrInvalidPayload)
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, fmt.Errorf("%w: empty payload", ErrInvalidPayload)
	}
	if trimmed[0] != '{' {
		return nil, fmt.Errorf("%w: expected JSON object", ErrInvalidPayload)
	}

	var probe inboundEventProbe
	if err := decodeSingleJSON(trimmed, &probe, false); err != nil {
		return nil, err
	}
	if hasControlChar(probe.HookEventName) {
		return nil, fmt.Errorf("%w: hook_event_name contains control characters", ErrInvalidPayload)
	}
	eventName, err := resolveHookEventName(strings.TrimSpace(probe.HookEventName), kind)
	if err != nil {
		return nil, err
	}

	now := a.now()
	nowMs := now.UnixMilli()
	if nowMs <= 0 {
		nowMs = 1
	}

	ev := &proto.AgentEvent{
		EventID:          newID("evt-codex", now),
		AgentKind:        proto.AgentKindCodex,
		Source:           proto.IntegrationAdapterL1,
		OccurredAtUnixMs: nowMs,
	}

	switch eventName {
	case hookEventPreToolUse:
		var in preToolUseInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, cwd, turnID, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		if err := a.populateApprovalEvent(ev, hookEventPreToolUse, in.ToolName, in.ToolUseID, in.ToolInput, cwd, turnID, now); err != nil {
			return nil, err
		}

	case hookEventPermissionRequest:
		var in permissionRequestInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, cwd, turnID, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		if err := a.populateApprovalEvent(ev, hookEventPermissionRequest, in.ToolName, "", in.ToolInput, cwd, turnID, now); err != nil {
			return nil, err
		}

	case hookEventPostToolUse:
		var in postToolUseInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		if in.ToolUseID != "" {
			if _, err := resolveApprovalID(in.ToolUseID, now); err != nil {
				return nil, err
			}
		}
		parsed, err := parseToolFields(in.ToolName, in.ToolInput)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		errMsg, isErr := extractToolResponseError(in.ToolResponse)
		if isErr || kind == agent.InboundError {
			ev.Kind = proto.EventTurnFailed
			ev.TurnState = proto.TurnStateError
			msg := fmt.Sprintf("tool %s failed", parsed.toolName)
			if errMsg != "" {
				msg = fmt.Sprintf("tool %s failed: %s", parsed.toolName, errMsg)
			}
			ev.SummaryRedacted = proto.RedactPreview(msg, proto.DefaultMaxSummaryRunes)
		} else {
			ev.Kind = proto.EventTurnWorking
			ev.TurnState = proto.TurnStateThinking
			ev.SummaryRedacted = buildToolSummary("completed", parsed.toolName, parsed.rawCmd, parsed.preview, parsed.primaryTarget)
		}

	case hookEventSessionStart:
		var in sessionStartInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, "", in.PermissionMode)
		if err != nil {
			return nil, err
		}
		if hasControlChar(in.Source) {
			return nil, fmt.Errorf("%w: source contains control characters", ErrInvalidPayload)
		}
		src := strings.TrimSpace(in.Source)
		if src != "" && !isValidSessionStartSource(src) {
			return nil, fmt.Errorf("%w: invalid session_start source %q", ErrInvalidPayload, src)
		}
		ev.SessionID = sessionID
		ev.Kind = proto.EventSessionStarted
		ev.TurnState = proto.TurnStateIdle
		summary := "session started"
		if src != "" {
			summary = "session started (" + src + ")"
		}
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventSessionEnd:
		var in sessionEndInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, "", "")
		if err != nil {
			return nil, err
		}
		if hasControlChar(in.Reason) {
			return nil, fmt.Errorf("%w: reason contains control characters", ErrInvalidPayload)
		}
		ev.SessionID = sessionID
		ev.Kind = proto.EventTurnCompleted
		ev.TurnState = proto.TurnStateIdle
		summary := "session ended"
		if r := strings.TrimSpace(in.Reason); r != "" {
			summary = "session ended (" + r + ")"
		}
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventUserPromptSubmit:
		var in userPromptSubmitInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
		summary := firstNonEmpty(strings.TrimSpace(in.Prompt), "user prompt submitted")
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventStop:
		var in stopInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		ev.Kind = proto.EventTurnCompleted
		ev.TurnState = proto.TurnStateTurnDone
		lastMsg := ""
		if in.LastAssistantMessage != nil {
			lastMsg = strings.TrimSpace(*in.LastAssistantMessage)
		}
		ev.SummaryRedacted = proto.RedactPreview(firstNonEmpty(lastMsg, "turn completed"), proto.DefaultMaxSummaryRunes)

	case hookEventInterrupt:
		var in interruptInput
		if err := decodeSingleJSON(trimmed, &in, true); err != nil {
			return nil, err
		}
		sessionID, _, _, err := validateCommonFields(in.SessionID, in.CWD, in.TurnID, in.PermissionMode)
		if err != nil {
			return nil, err
		}
		ev.SessionID = sessionID
		ev.Kind = proto.EventTurnFailed
		ev.TurnState = proto.TurnStateError
		ev.SummaryRedacted = "turn interrupted"

	default:
		return nil, fmt.Errorf("%w: unsupported hook_event_name %q", ErrInvalidPayload, eventName)
	}

	if err := ev.Validate(); err != nil {
		return nil, fmt.Errorf("%w: canonical validation failed: %v", ErrInvalidPayload, err)
	}
	return ev, nil
}

func decodeSingleJSON(data []byte, dst any, disallowUnknown bool) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	if disallowUnknown {
		dec.DisallowUnknownFields()
	}
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("%w: decode json: %v", ErrInvalidPayload, err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return fmt.Errorf("%w: trailing data after JSON object", ErrInvalidPayload)
	}
	return nil
}

func validateCommonFields(rawSessionID, rawCWD, rawTurnID, rawPermMode string) (sessionID, cwd, turnID string, err error) {
	if hasControlChar(rawSessionID) {
		return "", "", "", fmt.Errorf("%w: session_id contains control characters", ErrInvalidPayload)
	}
	sessionID = strings.TrimSpace(rawSessionID)
	if sessionID == "" || len(sessionID) > maxSessionIDBytes || !utf8.ValidString(sessionID) || hasControlOrWhitespace(sessionID) {
		return "", "", "", fmt.Errorf("%w: missing or invalid session_id", ErrInvalidPayload)
	}
	if hasControlChar(rawCWD) {
		return "", "", "", fmt.Errorf("%w: cwd contains control characters", ErrInvalidPayload)
	}
	cwd = strings.TrimSpace(rawCWD)
	if hasControlChar(rawTurnID) {
		return "", "", "", fmt.Errorf("%w: turn_id contains control characters", ErrInvalidPayload)
	}
	turnID = strings.TrimSpace(rawTurnID)
	if len(turnID) > maxTurnIDBytes || hasControlOrWhitespace(turnID) {
		return "", "", "", fmt.Errorf("%w: invalid turn_id", ErrInvalidPayload)
	}
	if hasControlChar(rawPermMode) {
		return "", "", "", fmt.Errorf("%w: permission_mode contains control characters", ErrInvalidPayload)
	}
	perm := strings.TrimSpace(rawPermMode)
	if perm != "" && !isValidPermissionMode(perm) {
		return "", "", "", fmt.Errorf("%w: invalid permission_mode %q", ErrInvalidPayload, perm)
	}
	return sessionID, cwd, turnID, nil
}

func isValidPermissionMode(mode string) bool {
	switch mode {
	case "default", "acceptEdits", "plan", "dontAsk", "bypassPermissions":
		return true
	default:
		return false
	}
}

func isValidSessionStartSource(src string) bool {
	switch src {
	case "startup", "resume", "clear", "compact", "fork":
		return true
	default:
		return false
	}
}

func (a *Adapter) populateApprovalEvent(
	ev *proto.AgentEvent,
	hookEvent string,
	rawToolName string,
	rawToolUseID string,
	rawToolInput json.RawMessage,
	workspaceRoot string,
	turnID string,
	now time.Time,
) error {
	parsed, err := parseToolFields(rawToolName, rawToolInput)
	if err != nil {
		return err
	}
	approvalID, err := resolveApprovalID(rawToolUseID, now)
	if err != nil {
		return err
	}

	verdict, escalatedTarget := a.evaluateToolPolicy(parsed, workspaceRoot)
	actionKind, riskLevel, policyTier, ruleID := applyManifestRiskDefaults(a.manifest.DefaultRiskRules, parsed.toolName, verdict)
	if parsed.truncatedCommand {
		if tierRank(policyTier) < tierRank(proto.PolicyTierCEscalate) {
			policyTier = proto.PolicyTierCEscalate
			ruleID = "codex.command_arg_limit_exceeded"
		}
		if riskLevel.Rank() < proto.RiskHigh.Rank() {
			riskLevel = proto.RiskHigh
		}
	}
	if parsed.truncatedPaths {
		if isEditActionTool(actionKind, parsed.toolName) {
			// File #257+ in a truncated patch/edit could touch a secret path or
			// escape the workspace, so escalate fail-closed to Tier C.
			if tierRank(policyTier) < tierRank(proto.PolicyTierCEscalate) {
				policyTier = proto.PolicyTierCEscalate
				ruleID = "codex.patch_path_limit_exceeded"
			}
			if riskLevel.Rank() < proto.RiskHigh.Rank() {
				riskLevel = proto.RiskHigh
			}
		} else if tierRank(policyTier) < tierRank(proto.PolicyTierBAsk) {
			policyTier = proto.PolicyTierBAsk
			if riskLevel.Rank() < proto.RiskMedium.Rank() {
				riskLevel = proto.RiskMedium
			}
			ruleID = "codex.path_limit_exceeded"
		}
	}
	if parsed.unverifiedPaths && tierRank(policyTier) < tierRank(proto.PolicyTierBAsk) {
		policyTier = proto.PolicyTierBAsk
		if riskLevel.Rank() < proto.RiskMedium.Rank() {
			riskLevel = proto.RiskMedium
		}
		ruleID = "codex.unverified_file_uri"
	}

	targetForEnvelope := firstNonEmpty(escalatedTarget, parsed.primaryTarget)
	nowMs := ev.OccurredAtUnixMs
	expiresAtMs := nowMs + proto.DefaultApprovalTTLMs
	redactedPreview := proto.RedactPreview(parsed.preview, proto.DefaultMaxPreviewRunes)
	redactedTarget := sanitizeTargetPath(targetForEnvelope)

	ev.Kind = proto.EventApprovalRequested
	ev.TurnState = proto.TurnStateWaitingApproval
	ev.SummaryRedacted = buildApprovalSummary(parsed.toolName, redactedPreview, redactedTarget)
	ev.Approval = &proto.ApprovalEnvelope{
		ApprovalID:             approvalID,
		SessionID:              ev.SessionID,
		AgentKind:              proto.AgentKindCodex,
		ToolName:               parsed.toolName,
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
		hookEventName:   hookEvent,
		toolName:        parsed.toolName,
		policyTier:      policyTier,
		expiresAtUnixMs: expiresAtMs,
		turnID:          turnID,
	})
	if !inserted {
		return fmt.Errorf("%w: duplicate active approval id %q", ErrInvalidPayload, approvalID)
	}
	return nil
}

func (a *Adapter) evaluateToolPolicy(parsed parsedToolInput, workspaceRoot string) (agent.PolicyVerdict, string) {
	policyTool := policyAliasToolName(parsed.toolName)
	targets := parsed.targetPaths

	var best agent.PolicyVerdict
	bestTarget := ""
	if len(targets) == 0 {
		best = a.policy.EvaluateForWorkspace("", policyTool, parsed.rawCmd, "", workspaceRoot, nil)
	} else {
		hasBest := false
		for _, t := range targets {
			v := a.policy.EvaluateForWorkspace("", policyTool, parsed.rawCmd, t, workspaceRoot, nil)
			if !hasBest || isStricterVerdict(v, best) {
				best = v
				bestTarget = t
				hasBest = true
			}
		}
	}
	if parsed.shellWorkdir != "" {
		// Never widen workspaceRoot to tool_input.workdir. Check both write-path
		// rules (outside workspace / secret dir for non-auto shell calls) and
		// secret-dir read rules (e.g. `cat config` inside ~/.ssh or ~/.aws even
		// when the command itself looks Tier A).
		if best.AllowAuto {
			for _, candidate := range shellWorkdirReadCandidates(parsed.shellWorkdir, parsed.rawCmd) {
				rdVerdict := a.policy.EvaluateForWorkspace("", "read_file", "", candidate, workspaceRoot, nil)
				if isStricterVerdict(rdVerdict, best) {
					best = rdVerdict
					bestTarget = candidate
				}
			}
		} else {
			wdVerdict := a.policy.EvaluateForWorkspace("", "edit_file", "", parsed.shellWorkdir, workspaceRoot, nil)
			if wdVerdict.Tier == proto.PolicyTierCEscalate && isStricterVerdict(wdVerdict, best) {
				best = wdVerdict
				bestTarget = parsed.shellWorkdir
			}
		}
	}
	return best, bestTarget
}

func shellWorkdirReadCandidates(workdir, rawCmd string) []string {
	wd := strings.TrimSpace(workdir)
	if wd == "" {
		return nil
	}
	out := []string{wd}
	norm := strings.ToLower(strings.ReplaceAll(wd, "\\", "/"))
	for _, seg := range strings.Split(norm, "/") {
		switch seg {
		case ".aws":
			out = append(out, filepath.Join(wd, "credentials"))
		case ".kube":
			out = append(out, filepath.Join(wd, "config"))
		}
	}
	fields := strings.Fields(rawCmd)
	for i := 1; i < len(fields) && i <= maxCommandArrayItems; i++ {
		tok := strings.Trim(fields[i], "\"'")
		if tok == "" || strings.HasPrefix(tok, "-") || filepath.IsAbs(tok) {
			continue
		}
		out = append(out, filepath.Join(wd, tok))
	}
	return out
}

func isEditActionTool(actionKind, toolName string) bool {
	if actionKind == "edit" {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(toolName)) {
	case "apply_patch", "edit_file", "write_file", "edit", "write", "delete_file":
		return true
	default:
		return false
	}
}

func isStricterVerdict(candidate, current agent.PolicyVerdict) bool {
	if tierRank(candidate.Tier) != tierRank(current.Tier) {
		return tierRank(candidate.Tier) > tierRank(current.Tier)
	}
	if candidate.AllowAuto != current.AllowAuto {
		return !candidate.AllowAuto
	}
	return candidate.RiskLevel.Rank() > current.RiskLevel.Rank()
}

func policyAliasToolName(toolName string) string {
	switch strings.ToLower(strings.TrimSpace(toolName)) {
	case "exec_command", "shell_command", "local_shell", "write_stdin":
		return "bash"
	case "view_image", "read_mcp_resource":
		return "read_file"
	case "list_mcp_resources", "list_mcp_resource_templates", "tool_search":
		return "list_dir"
	default:
		return toolName
	}
}

// Codex CLI official command-hook stdout wire structs (strictly internal).
// Matches `pre-tool-use.command.output` and `permission-request.command.output`
// (`additionalProperties: false`).
type codexHookResponse struct {
	HookSpecificOutput any `json:"hookSpecificOutput"`
}

type preToolUseDenyOutput struct {
	HookEventName            string `json:"hookEventName"`
	PermissionDecision       string `json:"permissionDecision"`
	PermissionDecisionReason string `json:"permissionDecisionReason"`
}

type permissionRequestOutput struct {
	HookEventName string                    `json:"hookEventName"`
	Decision      permissionRequestDecision `json:"decision"`
}

// Note: `interrupt`, `updatedInput`, and `updatedPermissions` are intentionally
// absent because Codex CLI 0.169.0 and 0.173.0-alpha.4.1 fail closed when any
// of them is present in PermissionRequest output.
type permissionRequestDecision struct {
	Behavior string `json:"behavior"`
	Message  string `json:"message,omitempty"`
}

func (a *Adapter) peekCachedContext(sessionID, approvalID string) (replyContext, bool) {
	return a.replyCache.peek(replyKey{
		sessionID:  strings.TrimSpace(sessionID),
		approvalID: strings.TrimSpace(approvalID),
	})
}

func denyJSONForHook(hookEvent, message string) []byte {
	msg := ensureNonEmptyReason(message, "Denied by AirTTY.")
	if hookEvent == hookEventPermissionRequest {
		return mustMarshalPermissionDeny(msg)
	}
	return mustMarshalPreToolDeny(msg)
}

// TranslateDecision translates a canonical ApprovalDecision into Codex CLI's
// official single-line compact JSON stdout payload and command-hook exit code:
//
//   - Valid `PreToolUse` allow: `{}` + exit `0` (verified: Codex rejects bare
//     `permissionDecision:"allow"` without `updatedInput`, `decision:"approve"`,
//     and `permissionDecision:"ask"`).
//   - Valid `PreToolUse` deny: `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"<non-empty>"}}`
//   - exit `2`.
//   - Valid `PermissionRequest` allow: `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`
//   - exit `0` (omits `interrupt`, `updatedInput`, `updatedPermissions`).
//   - Valid `PermissionRequest` deny: `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"<non-empty>"}}}`
//   - exit `2` (omits `interrupt`).
//   - Any validation failure, agentKind/approvalId/sessionId/toolName mismatch,
//     terminal non-approved envelope on allow, `auto_policy` allow on a Tier C
//     approval (envelope OR cached), expired/tampered TTL (envelope OR cached),
//     or cache miss/eviction/replay fails closed with exit `2`, hook-accurate
//     single-line deny JSON, and a non-nil error.
//
// Note for command-bridge callers: on exit `2`, write the denial reason to
// stderr as well, matching Codex's diagnostic contract.
func (a *Adapter) TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) ([]byte, int, error) {
	peeked, hasPeek := a.peekCachedContext(envelope.SessionID, envelope.ApprovalID)
	hookHint := hookEventPreToolUse
	if hasPeek && peeked.hookEventName != "" {
		hookHint = peeked.hookEventName
	}

	if err := envelope.Validate(); err != nil {
		return denyJSONForHook(hookHint, "invalid approval envelope; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: envelope: %v", ErrInvalidDecision, err)
	}
	if envelope.AgentKind != proto.AgentKindCodex {
		return denyJSONForHook(hookHint, "unexpected agent kind; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: agentKind %q is not codex", ErrInvalidDecision, envelope.AgentKind)
	}
	normalizedTool, err := normalizeToolName(envelope.ToolName)
	if err != nil {
		return denyJSONForHook(hookHint, "invalid toolName; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if err := decision.Validate(); err != nil {
		return denyJSONForHook(hookHint, "invalid approval decision; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if decision.ApprovalID != envelope.ApprovalID {
		return denyJSONForHook(hookHint, "approvalId mismatch; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: decision approvalId %q != envelope %q", ErrInvalidDecision, decision.ApprovalID, envelope.ApprovalID)
	}

	if decision.Allow {
		if rej := validateAllowAgainstEnvelope(envelope, decision, a.now().UnixMilli()); rej != nil {
			return denyJSONForHook(hookHint, rej.userMsg), ExitBlockDeny, rej.err
		}
	}

	key := replyKey{sessionID: envelope.SessionID, approvalID: envelope.ApprovalID}
	var cachedReject *allowReject
	replyCtx, found, mismatch := a.replyCache.takeIfMatch(key, func(rc replyContext, lockNow time.Time) bool {
		if rc.sessionID != envelope.SessionID || !canonicalToolEqual(rc.toolName, normalizedTool) {
			return false
		}
		if decision.Allow {
			if rej := validateAllowAgainstCached(envelope, decision, rc, lockNow.UnixMilli()); rej != nil {
				// Leave legitimate pending approval intact on any mismatch,
				// Tier C auto_policy downgrade, tampered TTL, or expiry check
				// evaluated atomically under replyCache.mu.
				cachedReject = rej
				return false
			}
		}
		return true
	})
	if mismatch {
		if cachedReject != nil {
			return denyJSONForHook(replyCtx.hookEventName, cachedReject.userMsg), ExitBlockDeny, cachedReject.err
		}
		return denyJSONForHook(replyCtx.hookEventName, "approval toolName mismatch; denied fail-closed"), ExitBlockDeny, fmt.Errorf("%w: envelope toolName %q does not match cached %q", ErrInvalidDecision, normalizedTool, replyCtx.toolName)
	}

	defaultDenyReason := "Denied by AirTTY."
	if decision.Source == proto.DecisionTimeoutDeny {
		defaultDenyReason = "Approval timed out; denied fail-closed by AirTTY."
	}
	reason := ensureNonEmptyReason(proto.RedactPreview(strings.TrimSpace(decision.Reason), proto.DefaultMaxSummaryRunes), defaultDenyReason)

	// Fail closed on cache miss (eviction, TTL expiry, or replay) for BOTH allow
	// and deny so stale or replayed decisions never exit 0.
	if !found {
		if decision.Allow {
			return mustMarshalPreToolDeny("Missing or expired approval context; denied fail-closed by AirTTY."), ExitBlockDeny, ErrMissingApprovalContext
		}
		return mustMarshalPreToolDeny(reason), ExitBlockDeny, ErrMissingApprovalContext
	}

	hookEvent := replyCtx.hookEventName
	if hookEvent == "" {
		hookEvent = hookEventPreToolUse
	}

	if decision.Allow {
		if hookEvent == hookEventPermissionRequest {
			body, marshalErr := json.Marshal(codexHookResponse{
				HookSpecificOutput: permissionRequestOutput{
					HookEventName: hookEventPermissionRequest,
					Decision: permissionRequestDecision{
						Behavior: "allow",
					},
				},
			})
			if marshalErr != nil {
				return mustMarshalPermissionDeny("failed to encode allow decision; denied fail-closed"), ExitBlockDeny, marshalErr
			}
			return body, ExitAllowOrJSON, nil
		}
		// PreToolUse passthrough allow: empty JSON object `{}` passes
		// pre-tool-use.command.output without triggering Codex's rejection of
		// bare `permissionDecision:"allow"` without `updatedInput`.
		return []byte("{}"), ExitAllowOrJSON, nil
	}

	return denyJSONForHook(hookEvent, reason), ExitBlockDeny, nil
}

type allowReject struct {
	userMsg string
	err     error
}

func isTierCAutoApproval(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision, cachedTier proto.PolicyTier) bool {
	isTierC := envelope.PolicyTier == proto.PolicyTierCEscalate || cachedTier == proto.PolicyTierCEscalate
	return isTierC && (decision.Source == proto.DecisionAutoPolicy ||
		envelope.Status == proto.ApprovalAutoApproved ||
		envelope.DecisionSource == proto.DecisionAutoPolicy)
}

func validateAllowAgainstEnvelope(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision, nowMs int64) *allowReject {
	if envelope.Status.IsTerminal() &&
		envelope.Status != proto.ApprovalApproved &&
		envelope.Status != proto.ApprovalAutoApproved {
		return &allowReject{
			userMsg: "terminal non-approved envelope cannot allow; denied fail-closed",
			err:     fmt.Errorf("%w: cannot allow envelope in status %q", ErrInvalidDecision, envelope.Status),
		}
	}
	if isTierCAutoApproval(envelope, decision, "") {
		return &allowReject{
			userMsg: "tier_c_escalate action cannot be auto-approved; denied fail-closed",
			err:     fmt.Errorf("%w: auto_policy cannot allow tier_c_escalate approval", ErrInvalidDecision),
		}
	}
	if (envelope.Status == proto.ApprovalPending && nowMs >= envelope.ExpiresAtUnixMs) ||
		decision.DecidedAtUnixMs >= envelope.ExpiresAtUnixMs {
		return &allowReject{
			userMsg: "approval expired; denied fail-closed",
			err:     fmt.Errorf("%w: approval %q expired before allow decision", ErrInvalidDecision, envelope.ApprovalID),
		}
	}
	return nil
}

func validateAllowAgainstCached(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision, cached replyContext, nowMs int64) *allowReject {
	if isTierCAutoApproval(envelope, decision, cached.policyTier) {
		return &allowReject{
			userMsg: "tier_c_escalate action cannot be auto-approved; denied fail-closed",
			err:     fmt.Errorf("%w: auto_policy cannot allow cached tier_c_escalate approval", ErrInvalidDecision),
		}
	}
	if cached.expiresAtUnixMs > 0 {
		if envelope.ExpiresAtUnixMs > cached.expiresAtUnixMs {
			return &allowReject{
				userMsg: "approval expiry mismatch; denied fail-closed",
				err:     fmt.Errorf("%w: envelope expiresAtUnixMs (%d) exceeds cached (%d)", ErrInvalidDecision, envelope.ExpiresAtUnixMs, cached.expiresAtUnixMs),
			}
		}
		if (envelope.Status == proto.ApprovalPending && nowMs >= cached.expiresAtUnixMs) ||
			decision.DecidedAtUnixMs >= cached.expiresAtUnixMs {
			return &allowReject{
				userMsg: "approval expired; denied fail-closed",
				err:     fmt.Errorf("%w: approval %q expired against cached deadline", ErrInvalidDecision, envelope.ApprovalID),
			}
		}
	}
	return nil
}

func mustMarshalPreToolDeny(reason string) []byte {
	msg := ensureNonEmptyReason(reason, "Denied by AirTTY.")
	body, err := json.Marshal(codexHookResponse{
		HookSpecificOutput: preToolUseDenyOutput{
			HookEventName:            hookEventPreToolUse,
			PermissionDecision:       "deny",
			PermissionDecisionReason: msg,
		},
	})
	if err != nil {
		return []byte(`{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Denied by AirTTY."}}`)
	}
	return body
}

func mustMarshalPermissionDeny(message string) []byte {
	msg := ensureNonEmptyReason(message, "Denied by AirTTY.")
	body, err := json.Marshal(codexHookResponse{
		HookSpecificOutput: permissionRequestOutput{
			HookEventName: hookEventPermissionRequest,
			Decision: permissionRequestDecision{
				Behavior: "deny",
				Message:  msg,
			},
		},
	})
	if err != nil {
		return []byte(`{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by AirTTY."}}}`)
	}
	return body
}

func ensureNonEmptyReason(reason, fallback string) string {
	s := strings.TrimSpace(reason)
	if s == "" {
		return fallback
	}
	return s
}

func resolveHookEventName(rawName string, kind agent.InboundKind) (string, error) {
	if rawName == "" {
		switch kind {
		case agent.InboundApprovalRequest:
			return hookEventPermissionRequest, nil
		case agent.InboundToolBefore:
			return hookEventPreToolUse, nil
		case agent.InboundToolAfter, agent.InboundError:
			return hookEventPostToolUse, nil
		case agent.InboundTurnStop:
			return hookEventStop, nil
		case agent.InboundTurnStart:
			return hookEventUserPromptSubmit, nil
		case agent.InboundSessionStart:
			return hookEventSessionStart, nil
		default:
			return "", fmt.Errorf("%w: missing hook_event_name", ErrInvalidPayload)
		}
	}

	if kind != "" {
		switch rawName {
		case hookEventPermissionRequest:
			if kind != agent.InboundApprovalRequest {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventPreToolUse:
			if kind != agent.InboundToolBefore && kind != agent.InboundApprovalRequest {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventPostToolUse:
			if kind != agent.InboundToolAfter && kind != agent.InboundError {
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
		case hookEventUserPromptSubmit:
			if kind != agent.InboundTurnStart {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventStop:
			if kind != agent.InboundTurnStop {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventInterrupt:
			if kind != agent.InboundError && kind != agent.InboundTurnStop {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		default:
			return "", fmt.Errorf("%w: unsupported hook_event_name %q", ErrInvalidPayload, rawName)
		}
	}
	return rawName, nil
}

type parsedToolInput struct {
	toolName         string
	rawCmd           string
	preview          string
	primaryTarget    string
	targetPaths      []string
	shellWorkdir     string
	truncatedPaths   bool
	truncatedCommand bool
	unverifiedPaths  bool
}

func parseToolFields(rawToolName string, rawToolInput json.RawMessage) (parsedToolInput, error) {
	toolName, err := normalizeToolName(rawToolName)
	if err != nil {
		return parsedToolInput{}, err
	}
	out := parsedToolInput{toolName: toolName}

	raw := bytes.TrimSpace(rawToolInput)
	var rawMap map[string]json.RawMessage
	var rawStringInput string
	if len(raw) > 0 && !bytes.Equal(raw, []byte("null")) {
		switch raw[0] {
		case '{':
			if err := json.Unmarshal(raw, &rawMap); err != nil {
				return parsedToolInput{}, fmt.Errorf("%w: invalid tool_input object: %v", ErrInvalidPayload, err)
			}
		case '"':
			if err := json.Unmarshal(raw, &rawStringInput); err != nil {
				return parsedToolInput{}, fmt.Errorf("%w: invalid tool_input string: %v", ErrInvalidPayload, err)
			}
		default:
			// Schema allows arbitrary JSON (`"tool_input": true`); non-object/non-string
			// values (arrays/numbers/booleans) stay safe without failing translation.
		}
	}

	command, cmdTrunc1 := extractCommandField(rawMap, "command")
	cmd, cmdTrunc2 := extractCommandField(rawMap, "cmd")
	if cmdTrunc1 || cmdTrunc2 {
		out.truncatedCommand = true
	}
	description := strings.TrimSpace(extractJSONString(rawMap, "description"))
	justification := strings.TrimSpace(extractJSONString(rawMap, "justification"))
	filePath := strings.TrimSpace(extractJSONString(rawMap, "file_path"))
	pathVal := strings.TrimSpace(extractJSONString(rawMap, "path"))
	targetVal := strings.TrimSpace(extractJSONString(rawMap, "target_path"))
	uriVal := strings.TrimSpace(extractJSONString(rawMap, "uri"))
	urlVal := strings.TrimSpace(extractJSONString(rawMap, "url"))
	query := strings.TrimSpace(extractJSONString(rawMap, "query"))
	pattern := strings.TrimSpace(extractJSONString(rawMap, "pattern"))
	workdir := strings.TrimSpace(firstNonEmpty(
		extractJSONString(rawMap, "workdir"),
		extractJSONString(rawMap, "working_directory"),
		extractJSONString(rawMap, "cwd"),
	))
	chars := strings.TrimSpace(extractJSONString(rawMap, "chars"))

	addTarget := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		for _, existing := range out.targetPaths {
			if existing == p {
				return
			}
		}
		if len(out.targetPaths) >= maxPatchPaths {
			out.truncatedPaths = true
			return
		}
		out.targetPaths = append(out.targetPaths, p)
	}

	for _, candidate := range []string{filePath, targetVal, pathVal} {
		addTarget(candidate)
	}
	for _, uriCandidate := range []string{uriVal, urlVal} {
		fps, unverified := extractFileURIPaths(uriCandidate)
		if unverified {
			out.unverifiedPaths = true
		}
		for _, fp := range fps {
			addTarget(fp)
		}
	}

	lowTool := strings.ToLower(toolName)
	switch lowTool {
	case "bash", "exec_command", "shell", "shell_command", "local_shell":
		out.rawCmd = strings.TrimSpace(firstNonEmpty(command, cmd))
		out.shellWorkdir = workdir
		out.preview = firstNonEmpty(out.rawCmd, justification, description)
	case "write_stdin":
		out.rawCmd = chars
		out.preview = firstNonEmpty(chars, justification, description, "write stdin")
	case "apply_patch":
		patchText := firstNonEmpty(
			extractJSONString(rawMap, "input"),
			extractJSONString(rawMap, "patch"),
			rawStringInput,
		)
		patchPaths, truncated := extractApplyPatchPaths(patchText)
		if truncated {
			out.truncatedPaths = true
		}
		for _, p := range patchPaths {
			addTarget(p)
		}
		for _, mapKey := range []string{"changes", "fileChanges", "file_changes"} {
			if changeKeys, trunc := extractObjectKeys(rawMap[mapKey], maxPatchPaths); len(changeKeys) > 0 || trunc {
				if trunc {
					out.truncatedPaths = true
				}
				for _, ck := range changeKeys {
					addTarget(ck)
				}
			}
		}
		// Never copy raw diff hunks or source code into preview (N7).
		out.preview = summarizePatchPreview(out.targetPaths, out.truncatedPaths, firstNonEmpty(justification, description))
	case "edit_file", "write_file", "edit", "write":
		// Never copy raw file contents / old_string / new_string into preview (N7).
		out.preview = firstNonEmpty(justification, description, firstSlice(out.targetPaths))
	case "read_file", "view_image", "read":
		out.preview = firstNonEmpty(firstSlice(out.targetPaths), description)
	case "read_mcp_resource":
		out.preview = firstNonEmpty(uriVal, firstSlice(out.targetPaths), description)
	case "grep_search", "glob", "list_dir", "grep", "ls":
		out.preview = joinNonEmpty(" in ", pattern, firstSlice(out.targetPaths))
	case "web_search", "websearch":
		out.preview = firstNonEmpty(query, urlVal, description)
	case "web_fetch", "webfetch", "network_access":
		out.preview = firstNonEmpty(urlVal, extractJSONString(rawMap, "host"), description)
	case "request_permissions":
		out.preview = firstNonEmpty(
			extractJSONString(rawMap, "reason"),
			justification,
			description,
			"request additional permissions",
		)
	default:
		out.rawCmd = strings.TrimSpace(firstNonEmpty(command, cmd))
		out.preview = firstNonEmpty(
			out.rawCmd,
			urlVal,
			uriVal,
			query,
			justification,
			description,
			firstSlice(out.targetPaths),
		)
	}

	out.primaryTarget = firstSlice(out.targetPaths)
	return out, nil
}

func extractJSONString(m map[string]json.RawMessage, key string) string {
	if len(m) == 0 {
		return ""
	}
	raw, ok := m[key]
	if !ok {
		return ""
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '"' {
		return ""
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err != nil {
		return ""
	}
	return s
}

func extractCommandField(m map[string]json.RawMessage, key string) (string, bool) {
	if len(m) == 0 {
		return "", false
	}
	raw, ok := m[key]
	if !ok {
		return "", false
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return "", false
	}
	if trimmed[0] == '"' {
		var s string
		if err := json.Unmarshal(trimmed, &s); err == nil {
			return s, false
		}
		return "", false
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if err := json.Unmarshal(trimmed, &items); err != nil || len(items) == 0 {
			return "", false
		}
		truncated := false
		if len(items) > maxCommandArrayItems {
			items = items[:maxCommandArrayItems]
			truncated = true
		}
		parts := make([]string, 0, len(items))
		for _, it := range items {
			itTrim := bytes.TrimSpace(it)
			if len(itTrim) == 0 || itTrim[0] != '"' {
				return "", truncated
			}
			var s string
			if err := json.Unmarshal(itTrim, &s); err != nil {
				return "", truncated
			}
			parts = append(parts, s)
		}
		// Unwrap legacy Codex shell array form ["bash", "-lc", "<script>"] so
		// PolicyEngine evaluates the actual inner shell command accurately.
		if !truncated && len(parts) == 3 && isShellBinary(parts[0]) && (parts[1] == "-c" || parts[1] == "-lc") {
			return parts[2], false
		}
		return strings.Join(parts, " "), truncated
	}
	return "", false
}

func isShellBinary(tok string) bool {
	base := strings.ToLower(filepath.Base(strings.TrimSpace(tok)))
	switch base {
	case "sh", "bash", "zsh", "dash", "ksh", "ash":
		return true
	default:
		return false
	}
}

func extractApplyPatchPaths(patchText string) ([]string, bool) {
	if patchText == "" {
		return nil, false
	}
	prefixes := []string{
		"*** Update File:",
		"*** Add File:",
		"*** Delete File:",
		"*** Move to:",
	}
	var out []string
	seen := make(map[string]struct{})
	truncated := false

	normalized := strings.ReplaceAll(patchText, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")
	for _, line := range strings.Split(normalized, "\n") {
		for _, pref := range prefixes {
			if strings.HasPrefix(line, pref) {
				p := strings.TrimSpace(strings.TrimPrefix(line, pref))
				if p == "" {
					break
				}
				if _, dup := seen[p]; dup {
					break
				}
				if len(out) >= maxPatchPaths {
					truncated = true
					break
				}
				seen[p] = struct{}{}
				out = append(out, p)
				break
			}
		}
	}
	return out, truncated
}

func extractObjectKeys(raw json.RawMessage, limit int) ([]string, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil, false
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &m); err != nil {
		return nil, false
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		k = strings.TrimSpace(k)
		if k != "" {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	if len(keys) > limit {
		return keys[:limit], true
	}
	return keys, false
}

func summarizePatchPreview(paths []string, truncated bool, fallback string) string {
	switch len(paths) {
	case 0:
		return firstNonEmpty(fallback, "apply patch")
	case 1:
		if truncated {
			return fmt.Sprintf("patch %s (+more files)", paths[0])
		}
		return "patch " + paths[0]
	default:
		if truncated {
			return fmt.Sprintf("patch %s (+%d+ files)", paths[0], len(paths)-1)
		}
		return fmt.Sprintf("patch %s (+%d files)", paths[0], len(paths)-1)
	}
}

func extractFileURIPaths(raw string) ([]string, bool) {
	s := strings.TrimSpace(raw)
	if s == "" || !strings.HasPrefix(strings.ToLower(s), "file:") {
		return nil, false
	}
	u, err := url.Parse(s)
	if err != nil || !strings.EqualFold(u.Scheme, "file") {
		return nil, true
	}

	var out []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		for _, existing := range out {
			if existing == p {
				return
			}
		}
		out = append(out, p)
	}
	unescapeAndAdd := func(seg string) bool {
		if seg == "" {
			return true
		}
		decoded, uErr := url.PathUnescape(seg)
		if uErr != nil {
			return false
		}
		add(decoded)
		if strings.ContainsRune(decoded, '%') {
			if decoded2, uErr2 := url.PathUnescape(decoded); uErr2 == nil {
				add(decoded2)
			} else {
				return false
			}
		}
		return true
	}

	unverified := false
	if u.Opaque != "" {
		if !unescapeAndAdd(u.Opaque) {
			unverified = true
		}
	}
	if u.Host != "" && !strings.EqualFold(u.Host, "localhost") {
		hostDec, hErr := url.PathUnescape(u.Host)
		if hErr != nil {
			unverified = true
		} else {
			rawPath := u.RawPath
			if rawPath == "" {
				rawPath = u.Path
			}
			pathDec, pErr := url.PathUnescape(rawPath)
			if pErr != nil {
				unverified = true
			} else {
				if pathDec != "" {
					add(hostDec + pathDec)
					add(pathDec)
				} else {
					add(hostDec)
				}
			}
		}
	} else {
		rawPath := u.RawPath
		if rawPath == "" {
			rawPath = u.Path
		}
		if rawPath != "" {
			if !unescapeAndAdd(rawPath) {
				unverified = true
			}
		}
	}

	if len(out) == 0 {
		unverified = true
	}
	return out, unverified
}

func extractToolResponseError(raw json.RawMessage) (string, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return "", false
	}
	if trimmed[0] != '{' {
		return "", false
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &m); err != nil {
		return "", false
	}

	if errRaw, ok := m["error"]; ok {
		et := bytes.TrimSpace(errRaw)
		if len(et) > 0 && !bytes.Equal(et, []byte("null")) && !bytes.Equal(et, []byte("false")) {
			switch et[0] {
			case '"':
				var s string
				if err := json.Unmarshal(et, &s); err == nil && strings.TrimSpace(s) != "" {
					return strings.TrimSpace(s), true
				}
			case '{':
				var em map[string]json.RawMessage
				if err := json.Unmarshal(et, &em); err == nil {
					msg := firstNonEmpty(
						strings.TrimSpace(extractJSONString(em, "message")),
						strings.TrimSpace(extractJSONString(em, "type")),
						strings.TrimSpace(extractJSONString(em, "code")),
					)
					return msg, true
				}
				return "", true
			default:
				return "", true
			}
		}
	}

	if extractJSONBool(m, "is_error") || extractJSONBool(m, "isError") {
		msg := firstNonEmpty(
			strings.TrimSpace(extractJSONString(m, "message")),
			strings.TrimSpace(extractJSONString(m, "stderr")),
		)
		return msg, true
	}

	if okVal, present := extractJSONBoolPresence(m, "success"); present && !okVal {
		msg := firstNonEmpty(
			strings.TrimSpace(extractJSONString(m, "message")),
			strings.TrimSpace(extractJSONString(m, "stderr")),
		)
		return msg, true
	}

	for _, codeKey := range []string{"exit_code", "exitCode"} {
		if code, present := extractJSONInt(m, codeKey); present && code != 0 {
			msg := strings.TrimSpace(extractJSONString(m, "stderr"))
			if msg != "" {
				return fmt.Sprintf("exit code %d: %s", code, msg), true
			}
			return fmt.Sprintf("exit code %d", code), true
		}
	}

	status := strings.ToLower(strings.TrimSpace(extractJSONString(m, "status")))
	if status == "error" || status == "failed" {
		return strings.TrimSpace(extractJSONString(m, "message")), true
	}
	return "", false
}

func extractJSONBool(m map[string]json.RawMessage, key string) bool {
	v, ok := extractJSONBoolPresence(m, key)
	return ok && v
}

func extractJSONBoolPresence(m map[string]json.RawMessage, key string) (bool, bool) {
	raw, ok := m[key]
	if !ok {
		return false, false
	}
	var b bool
	if err := json.Unmarshal(bytes.TrimSpace(raw), &b); err != nil {
		return false, false
	}
	return b, true
}

func extractJSONInt(m map[string]json.RawMessage, key string) (int, bool) {
	raw, ok := m[key]
	if !ok {
		return 0, false
	}
	var n int
	if err := json.Unmarshal(bytes.TrimSpace(raw), &n); err != nil {
		return 0, false
	}
	return n, true
}

func normalizeToolName(raw string) (string, error) {
	if hasControlChar(raw) {
		return "", fmt.Errorf("%w: tool_name contains control characters", ErrInvalidPayload)
	}
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > maxToolNameBytes || !utf8.ValidString(s) {
		return "", fmt.Errorf("%w: missing or invalid tool_name", ErrInvalidPayload)
	}
	switch strings.ToLower(s) {
	case "bash":
		return "Bash", nil
	case "exec_command":
		return "exec_command", nil
	case "shell":
		return "shell", nil
	case "shell_command":
		return "shell_command", nil
	case "local_shell":
		return "local_shell", nil
	case "write_stdin":
		return "write_stdin", nil
	case "apply_patch":
		return "apply_patch", nil
	case "edit_file":
		return "edit_file", nil
	case "write_file":
		return "write_file", nil
	case "read_file":
		return "read_file", nil
	case "view_image":
		return "view_image", nil
	case "read_mcp_resource":
		return "read_mcp_resource", nil
	case "list_mcp_resources":
		return "list_mcp_resources", nil
	case "list_mcp_resource_templates":
		return "list_mcp_resource_templates", nil
	case "request_permissions":
		return "request_permissions", nil
	case "web_search", "websearch":
		return "web_search", nil
	case "web_fetch", "webfetch":
		return "web_fetch", nil
	case "network_access":
		return "network_access", nil
	case "grep_search":
		return "grep_search", nil
	case "glob":
		return "glob", nil
	case "list_dir":
		return "list_dir", nil
	case "tool_search":
		return "tool_search", nil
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
		// Hardcoded Tier C and explicit Tier A auto verdicts from PolicyEngine
		// remain authoritative; manifest rules never downgrade PolicyEngine's
		// tier (e.g. secret-path reads remain tier_b_ask) and only fill defaults
		// or elevate risk/tier for non-auto verdicts.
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
	return proto.RedactPreview(s, maxTargetPathRunes)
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

func resolveApprovalID(toolUseID string, now time.Time) (string, error) {
	if hasControlChar(toolUseID) {
		return "", fmt.Errorf("%w: tool_use_id contains control characters", ErrInvalidPayload)
	}
	id := strings.TrimSpace(toolUseID)
	if id == "" {
		return newID("apr-codex", now), nil
	}
	if len(id) > maxApprovalIDBytes || hasControlOrWhitespace(id) || !utf8.ValidString(id) {
		return "", fmt.Errorf("%w: invalid tool_use_id", ErrInvalidPayload)
	}
	return id, nil
}

func validateMatcher(matcher, label string) error {
	if hasControlChar(matcher) || !utf8.ValidString(matcher) {
		return fmt.Errorf("codex adapter: %s contains invalid characters", label)
	}
	if strings.TrimSpace(matcher) == "" {
		return fmt.Errorf("codex adapter: %s must not be empty", label)
	}
	if _, err := regexp.Compile(matcher); err != nil {
		return fmt.Errorf("codex adapter: invalid %s regex: %w", label, err)
	}
	return nil
}

func validateBridgePath(raw string) (string, error) {
	if hasControlChar(raw) || !utf8.ValidString(raw) {
		return "", errors.New("hookBridgePath contains invalid characters")
	}
	s := strings.TrimSpace(raw)
	if s == "" {
		return DefaultHookBridgeBinary, nil
	}
	if strings.HasPrefix(s, "-") {
		return "", errors.New("hookBridgePath must not start with '-'")
	}
	// Reject '$' and '`' so no pre-shell variable or command expansion can ever
	// break out of POSIX single-quoted hook commands.
	if strings.ContainsAny(s, "$`") {
		return "", errors.New("hookBridgePath must not contain '$' or '`'")
	}
	return s, nil
}

func validateLoopbackEndpoint(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("brokerEndpoint is required")
	}
	if !utf8.ValidString(s) || hasControlOrWhitespace(s) {
		return "", errors.New("brokerEndpoint must not contain whitespace or control characters")
	}
	if strings.ContainsAny(s, "$`") {
		return "", errors.New("brokerEndpoint must not contain '$' or '`'")
	}
	if strings.ContainsAny(s, "?#") {
		return "", errors.New("brokerEndpoint must not contain query or fragment components")
	}
	u, err := url.Parse(s)
	if err != nil {
		// Never echo raw input in case a malformed URL contains userinfo credentials.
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
		EnvAgentAdapter,
		EnvAgentKind,
		EnvBrokerEndpoint:
		return true
	default:
		return false
	}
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

func firstSlice(vals []string) string {
	if len(vals) == 0 {
		return ""
	}
	return vals[0]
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
