// Package claude implements the isolated, pure-stdlib AirTTY AgentAdapter for
// Anthropic Claude Code (`claude`, verified against local `2.1.337`).
//
// Strictly conforms to Master Plan N7 (zero third-party SDKs, zero vendor field
// leakage above the adapter boundary) and N10 (zero host proxy env mutation).
package claude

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

// Loopback HTTP hook paths emitted by PrepareSession when using Claude Code's
// native `type: "http"` hook transport (default when HookBridgePath is empty).
const (
	HookPathPermissionRequest = "/hooks/claude/permission-request"
	HookPathPreToolUse        = "/hooks/claude/pre-tool-use"
	HookPathPostToolUse       = "/hooks/claude/post-tool-use"
	HookPathNotification      = "/hooks/claude/notification"
	HookPathStop              = "/hooks/claude/stop"
	HookPathUserPromptSubmit  = "/hooks/claude/user-prompt-submit"

	// Environment variables injected into isolated Claude Code sessions.
	// Proxy variables (HTTP_PROXY/HTTPS_PROXY/ALL_PROXY/NO_PROXY) are NEVER set.
	EnvHookToken      = "AIRTTY_HOOK_TOKEN"
	EnvSessionID      = "AIRTTY_SESSION_ID"
	EnvWorkspaceID    = "AIRTTY_WORKSPACE_ID"
	EnvWorkspaceRoot  = "AIRTTY_WORKSPACE_ROOT"
	EnvNodeID         = "AIRTTY_NODE_ID"
	EnvAgentAdapter   = "AIRTTY_AGENT_ADAPTER"
	EnvBrokerEndpoint = "AIRTTY_BROKER_ENDPOINT"

	// Hook exit codes for Claude Code `type: "command"` hooks.
	ExitAllowOrJSON = 0
	ExitBlockDeny   = 2

	hookEventPermissionRequest  = "PermissionRequest"
	hookEventPreToolUse         = "PreToolUse"
	hookEventPostToolUse        = "PostToolUse"
	hookEventPostToolUseFailure = "PostToolUseFailure"
	hookEventNotification       = "Notification"
	hookEventStop               = "Stop"
	hookEventUserPromptSubmit   = "UserPromptSubmit"
	hookEventSessionStart       = "SessionStart"

	toolExitPlanMode = "ExitPlanMode"

	maxInboundPayloadBytes = 512 * 1024
	maxApprovalIDBytes     = 128
	maxToolNameBytes       = 128
	maxSessionIDBytes      = 256
	defaultEventTimeoutSec = 10
)

// Sentinel errors returned by Adapter validation and fail-closed decision paths.
var (
	ErrInvalidPayload         = errors.New("claude adapter: invalid hook payload")
	ErrInvalidSessionSpec     = errors.New("claude adapter: invalid session launch spec")
	ErrInvalidDecision        = errors.New("claude adapter: invalid approval decision")
	ErrMissingApprovalContext = errors.New("claude adapter: missing or expired cached approval context")
	ErrMissingExitPlanInput   = errors.New("claude adapter: missing cached ExitPlanMode updatedInput")
)

var _ agent.AgentAdapter = (*Adapter)(nil)

// Option configures an Adapter instance (primarily for deterministic testing).
type Option func(*adapterConfig)

type adapterConfig struct {
	now             func() time.Time
	maxCacheEntries int
	cacheTTL        time.Duration
	maxInputBytes   int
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
// Claude-only reply context (such as ExitPlanMode `updatedInput`).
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

// WithMaxInputBytes sets the maximum compacted JSON byte size accepted for a
// cached ExitPlanMode `tool_input` payload.
func WithMaxInputBytes(limit int) Option {
	return func(cfg *adapterConfig) {
		if limit > 0 {
			cfg.maxInputBytes = limit
		}
	}
}

// WithTempDir overrides the parent directory for isolated per-session settings
// temp files. Leave empty to use os.TempDir().
func WithTempDir(dir string) Option {
	return func(cfg *adapterConfig) {
		cfg.tempDir = strings.TrimSpace(dir)
	}
}

// Adapter implements agent.AgentAdapter for Claude Code using only Go stdlib
// and internal sshmon/mesh packages.
type Adapter struct {
	manifest      agent.AdapterManifest
	now           func() time.Time
	tempDir       string
	maxInputBytes int
	policy        *agent.PolicyEngine
	replyCache    *replyCache
}

// New embeds, parses, and validates manifest.json and returns a ready Adapter.
func New(opts ...Option) (*Adapter, error) {
	manifest, err := agent.ParseManifestJSON(embeddedManifestJSON)
	if err != nil {
		return nil, fmt.Errorf("claude adapter: load embedded manifest: %w", err)
	}
	cfg := adapterConfig{
		now:             time.Now,
		maxCacheEntries: defaultMaxCacheEntries,
		cacheTTL:        defaultCacheTTL,
		maxInputBytes:   defaultMaxInputBytes,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}
	return &Adapter{
		manifest:      manifest,
		now:           cfg.now,
		tempDir:       cfg.tempDir,
		maxInputBytes: cfg.maxInputBytes,
		policy:        agent.NewPolicyEngine(),
		replyCache:    newReplyCache(cfg.maxCacheEntries, cfg.cacheTTL, cfg.now),
	}, nil
}

// Manifest returns a defensive copy of the embedded Claude Code AdapterManifest.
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

// Probe discovers the local `claude` binary and checks its version against the
// manifest using runner (defaulting to agent.ExecRunner when nil).
func (a *Adapter) Probe(ctx context.Context, runner agent.CommandRunner) agent.ProbeResult {
	return agent.ProbeManifest(ctx, a.Manifest(), runner)
}

// PrepareSession creates an isolated `0600` temp JSON settings file passed via
// `claude --settings <tmpPath>`, leaving user global (`~/.claude/settings.json`)
// and repository (`.claude/settings*.json`) files untouched.
//
// When spec.HookBridgePath is empty, hooks use Claude Code's native `type: "http"`
// handler referencing `$AIRTTY_HOOK_TOKEN` via `allowedEnvVars` (zero secrets
// written to disk). When spec.HookBridgePath is provided, hooks fall back to
// `type: "command"` invoking `airtty-hook-bridge --cli claude --event ...`.
func (a *Adapter) PrepareSession(spec agent.SessionLaunchSpec) (agent.SessionLaunchPatch, error) {
	sessionID := strings.TrimSpace(spec.SessionID)
	if sessionID == "" || len(sessionID) > maxSessionIDBytes || hasControlOrWhitespace(sessionID) {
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
	// and stripping all reserved AIRTTY_* keys (case-insensitive) so caller
	// extras can never spoof workspace/session/auth context (including when spec
	// fields are empty or tier is L3).
	env := make(map[string]string, len(spec.ExtraEnv)+7)
	for k, v := range spec.ExtraEnv {
		trimmedKey := strings.TrimSpace(k)
		if trimmedKey == "" || strings.ContainsAny(trimmedKey, "=\x00\r\n") {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: invalid extra env key %q", ErrInvalidSessionSpec, k)
		}
		if isProxyEnvKey(trimmedKey) {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: extraEnv must not mutate proxy var %q (N10 invariant)", ErrInvalidSessionSpec, k)
		}
		if strings.ContainsRune(v, '\x00') {
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: extra env %q contains NUL byte", ErrInvalidSessionSpec, k)
		}
		if isReservedAirTTYEnvKey(trimmedKey) {
			continue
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
	token := strings.TrimSpace(spec.HookToken)
	if token == "" || hasControlOrWhitespace(token) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookToken is required and must not contain whitespace or control characters", ErrInvalidSessionSpec)
	}
	bridgePath := strings.TrimSpace(spec.HookBridgePath)
	if hasControlChar(bridgePath) {
		return agent.SessionLaunchPatch{}, fmt.Errorf("%w: hookBridgePath must not contain control characters", ErrInvalidSessionSpec)
	}

	approvalTimeout := a.manifest.FormatTimeout(spec.ApprovalTimeoutSec)
	eventTimeout := defaultEventTimeoutSec
	if approvalTimeout < eventTimeout {
		eventTimeout = approvalTimeout
	}

	settingsDoc := buildClaudeSettings(tier, baseURL, bridgePath, approvalTimeout, eventTimeout)
	encoded, err := json.MarshalIndent(settingsDoc, "", "  ")
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("claude adapter: encode settings json: %w", err)
	}
	encoded = append(encoded, '\n')

	dirPath, filePath, err := writeIsolatedTempSettings(a.tempDir, encoded)
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("claude adapter: write temp settings: %w", err)
	}

	// Set reserved AirTTY env vars after ExtraEnv so caller extras cannot spoof them.
	env[EnvHookToken] = token
	env[EnvSessionID] = sessionID
	env[EnvAgentAdapter] = a.manifest.ID
	env[EnvBrokerEndpoint] = baseURL
	if ws := strings.TrimSpace(spec.WorkspaceID); ws != "" {
		if hasControlChar(ws) {
			_ = removeIsolatedTempSettings(dirPath, filePath)
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workspaceId contains control characters", ErrInvalidSessionSpec)
		}
		env[EnvWorkspaceID] = ws
	}
	if wd := strings.TrimSpace(spec.WorkDir); wd != "" {
		if strings.ContainsRune(wd, '\x00') {
			_ = removeIsolatedTempSettings(dirPath, filePath)
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: workDir contains NUL byte", ErrInvalidSessionSpec)
		}
		env[EnvWorkspaceRoot] = wd
	}
	if node := strings.TrimSpace(spec.NodeID); node != "" {
		if hasControlChar(node) {
			_ = removeIsolatedTempSettings(dirPath, filePath)
			return agent.SessionLaunchPatch{}, fmt.Errorf("%w: nodeId contains control characters", ErrInvalidSessionSpec)
		}
		env[EnvNodeID] = node
	}

	patch := agent.SessionLaunchPatch{
		Env:       env,
		PreArgs:   []string{"--settings", filePath},
		TempPaths: []string{filePath, dirPath},
		Tier:      tier,
		Cleanup: agent.ComposeCleanup(func() error {
			return removeIsolatedTempSettings(dirPath, filePath)
		}),
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		_ = patch.SafeCleanup()
		return agent.SessionLaunchPatch{}, err
	}
	return patch, nil
}

// claudeSettingsFile mirrors the official Claude Code `--settings` hooks schema.
type claudeSettingsFile struct {
	Hooks map[string][]claudeHookGroup `json:"hooks"`
}

type claudeHookGroup struct {
	Matcher string              `json:"matcher,omitempty"`
	Hooks   []claudeHookHandler `json:"hooks"`
}

type claudeHookHandler struct {
	Type           string            `json:"type"`
	URL            string            `json:"url,omitempty"`
	Command        string            `json:"command,omitempty"`
	Timeout        int               `json:"timeout"`
	Headers        map[string]string `json:"headers,omitempty"`
	AllowedEnvVars []string          `json:"allowedEnvVars,omitempty"`
}

func buildClaudeSettings(tier proto.IntegrationTier, baseURL, bridgePath string, approvalTimeout, eventTimeout int) claudeSettingsFile {
	makeHandler := func(httpPath string, canonicalEvent proto.AgentEventKind, timeoutSec int) claudeHookHandler {
		if bridgePath != "" {
			cmd := fmt.Sprintf(
				"%s --cli claude --event %s --endpoint %s --token-env %s --timeout %ds",
				shellQuote(bridgePath),
				string(canonicalEvent),
				shellQuote(baseURL),
				EnvHookToken,
				timeoutSec,
			)
			return claudeHookHandler{
				Type:    "command",
				Command: cmd,
				Timeout: timeoutSec,
			}
		}
		return claudeHookHandler{
			Type:    "http",
			URL:     baseURL + httpPath,
			Timeout: timeoutSec,
			Headers: map[string]string{
				"Authorization":       "Bearer $" + EnvHookToken,
				"X-AirTTY-Session-ID": "$" + EnvSessionID,
			},
			AllowedEnvVars: []string{EnvHookToken, EnvSessionID},
		}
	}

	hooks := map[string][]claudeHookGroup{
		hookEventPostToolUse: {
			{Matcher: "*", Hooks: []claudeHookHandler{makeHandler(HookPathPostToolUse, proto.EventTurnWorking, eventTimeout)}},
		},
		hookEventNotification: {
			{Hooks: []claudeHookHandler{makeHandler(HookPathNotification, proto.EventTurnWorking, eventTimeout)}},
		},
		hookEventStop: {
			{Hooks: []claudeHookHandler{makeHandler(HookPathStop, proto.EventTurnCompleted, eventTimeout)}},
		},
		hookEventUserPromptSubmit: {
			{Hooks: []claudeHookHandler{makeHandler(HookPathUserPromptSubmit, proto.EventTurnWorking, eventTimeout)}},
		},
	}

	if tier == proto.IntegrationAdapterL1 {
		hooks[hookEventPermissionRequest] = []claudeHookGroup{
			{Matcher: "*", Hooks: []claudeHookHandler{makeHandler(HookPathPermissionRequest, proto.EventApprovalRequested, approvalTimeout)}},
		}
		preToolTimeout := approvalTimeout
		if bridgePath != "" {
			preToolTimeout = eventTimeout
		}
		hooks[hookEventPreToolUse] = []claudeHookGroup{
			{Matcher: "*", Hooks: []claudeHookHandler{makeHandler(HookPathPreToolUse, proto.EventTurnWorking, preToolTimeout)}},
		}
	}

	return claudeSettingsFile{Hooks: hooks}
}

func writeIsolatedTempSettings(baseDir string, data []byte) (dirPath, filePath string, err error) {
	dirPath, err = os.MkdirTemp(baseDir, "airtty-claude-*")
	if err != nil {
		return "", "", err
	}
	if chmodErr := os.Chmod(dirPath, 0o700); chmodErr != nil {
		_ = os.RemoveAll(dirPath)
		return "", "", chmodErr
	}

	tmpFile, err := os.CreateTemp(dirPath, "settings-*.tmp")
	if err != nil {
		_ = os.RemoveAll(dirPath)
		return "", "", err
	}
	tmpPath := tmpFile.Name()
	cleanupOnErr := func() {
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
	}

	if chmodErr := tmpFile.Chmod(0o600); chmodErr != nil {
		cleanupOnErr()
		return "", "", chmodErr
	}
	if _, writeErr := tmpFile.Write(data); writeErr != nil {
		cleanupOnErr()
		return "", "", writeErr
	}
	if closeErr := tmpFile.Close(); closeErr != nil {
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
		return "", "", closeErr
	}

	filePath = filepath.Join(dirPath, "settings.json")
	if renameErr := os.Rename(tmpPath, filePath); renameErr != nil {
		_ = os.Remove(tmpPath)
		_ = os.Remove(dirPath)
		return "", "", renameErr
	}
	return dirPath, filePath, nil
}

func removeIsolatedTempSettings(dirPath, filePath string) error {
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
		return fmt.Errorf("claude adapter: refusing to clean non-directory temp path %q", dirPath)
	}
	var errs []error
	if filePath != "" {
		if rmErr := os.Remove(filePath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			errs = append(errs, rmErr)
		}
	}
	if rmErr := os.Remove(dirPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
		errs = append(errs, rmErr)
	}
	return errors.Join(errs...)
}

// claudeInboundPayload parses official Claude Code snake_case hook JSON.
type claudeInboundPayload struct {
	SessionID            string          `json:"session_id"`
	CWD                  string          `json:"cwd"`
	HookEventName        string          `json:"hook_event_name"`
	ToolName             string          `json:"tool_name"`
	ToolUseID            string          `json:"tool_use_id"`
	ToolInput            json.RawMessage `json:"tool_input"`
	Error                string          `json:"error"`
	Message              string          `json:"message"`
	Title                string          `json:"title"`
	NotificationType     string          `json:"notification_type"`
	LastAssistantMessage string          `json:"last_assistant_message"`
	Prompt               string          `json:"prompt"`
	Source               string          `json:"source"`
}

// TranslateInbound parses an official Claude Code hook JSON payload and emits a
// strictly canonical proto.AgentEvent (zero vendor-specific fields).
//
// For blocking approval hooks (`PermissionRequest` and blocking `PreToolUse`),
// Claude-only reply context (including compacted `ExitPlanMode` `tool_input`)
// is retained strictly inside the adapter's bounded LRU+TTL reply cache keyed
// by (sessionID, approvalID) without overwriting active unexpired entries.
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

	var payload claudeInboundPayload
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(&payload); err != nil {
		return nil, fmt.Errorf("%w: decode json: %v", ErrInvalidPayload, err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("%w: trailing data after JSON object", ErrInvalidPayload)
	}

	sessionID := strings.TrimSpace(payload.SessionID)
	if sessionID == "" || len(sessionID) > maxSessionIDBytes || hasControlOrWhitespace(sessionID) {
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
		EventID:          newID("evt-claude", now),
		SessionID:        sessionID,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		OccurredAtUnixMs: nowMs,
	}

	switch eventName {
	case hookEventPermissionRequest:
		if err := a.populateApprovalEvent(ev, payload, hookEventPermissionRequest, now); err != nil {
			return nil, err
		}

	case hookEventPreToolUse:
		if kind == agent.InboundApprovalRequest {
			if err := a.populateApprovalEvent(ev, payload, hookEventPreToolUse, now); err != nil {
				return nil, err
			}
		} else {
			toolName, rawCmd, preview, targetPath, _, err := parseToolFields(payload)
			if err != nil {
				return nil, err
			}
			ev.Kind = proto.EventTurnWorking
			ev.TurnState = proto.TurnStateToolRunning
			ev.SummaryRedacted = buildToolSummary("running", toolName, rawCmd, preview, targetPath)
		}

	case hookEventPostToolUse:
		toolName, rawCmd, preview, targetPath, _, err := parseToolFields(payload)
		if err != nil {
			return nil, err
		}
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
		ev.SummaryRedacted = buildToolSummary("completed", toolName, rawCmd, preview, targetPath)

	case hookEventPostToolUseFailure:
		toolName, err := normalizeToolName(payload.ToolName)
		if err != nil {
			return nil, err
		}
		msg := strings.TrimSpace(payload.Error)
		if msg == "" {
			msg = fmt.Sprintf("tool %s failed", toolName)
		} else {
			msg = fmt.Sprintf("tool %s failed: %s", toolName, msg)
		}
		ev.Kind = proto.EventTurnFailed
		ev.TurnState = proto.TurnStateError
		ev.SummaryRedacted = proto.RedactPreview(msg, proto.DefaultMaxSummaryRunes)

	case hookEventNotification:
		populateNotificationEvent(ev, payload)

	case hookEventStop:
		if errMsg := strings.TrimSpace(payload.Error); errMsg != "" {
			ev.Kind = proto.EventTurnFailed
			ev.TurnState = proto.TurnStateError
			ev.SummaryRedacted = proto.RedactPreview(errMsg, proto.DefaultMaxSummaryRunes)
		} else {
			ev.Kind = proto.EventTurnCompleted
			ev.TurnState = proto.TurnStateTurnDone
			summary := firstNonEmpty(strings.TrimSpace(payload.LastAssistantMessage), "turn completed")
			ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)
		}

	case hookEventUserPromptSubmit:
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
		summary := firstNonEmpty(strings.TrimSpace(payload.Prompt), "user prompt submitted")
		ev.SummaryRedacted = proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes)

	case hookEventSessionStart:
		ev.Kind = proto.EventSessionStarted
		ev.TurnState = proto.TurnStateIdle
		summary := "session started"
		if src := strings.TrimSpace(payload.Source); src != "" {
			summary = "session started (" + src + ")"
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

func (a *Adapter) populateApprovalEvent(ev *proto.AgentEvent, payload claudeInboundPayload, hookEvent string, now time.Time) error {
	toolName, rawCmd, preview, targetPath, compactedInput, err := parseToolFields(payload)
	if err != nil {
		return err
	}

	approvalID, err := resolveApprovalID(payload.ToolUseID, now)
	if err != nil {
		return err
	}

	var cachedInput []byte
	hasInput := false
	if hookEvent == hookEventPermissionRequest && strings.EqualFold(toolName, toolExitPlanMode) {
		if len(compactedInput) > a.maxInputBytes {
			return fmt.Errorf("%w: ExitPlanMode tool_input exceeds %d byte limit", ErrInvalidPayload, a.maxInputBytes)
		}
		if len(compactedInput) > 0 {
			cachedInput = compactedInput
			hasInput = true
		}
	}

	verdict := a.policy.EvaluateForWorkspace("", toolName, rawCmd, targetPath, strings.TrimSpace(payload.CWD), nil)
	actionKind, riskLevel, policyTier, ruleID := applyManifestRiskDefaults(a.manifest.DefaultRiskRules, toolName, verdict)

	nowMs := ev.OccurredAtUnixMs
	redactedPreview := proto.RedactPreview(preview, proto.DefaultMaxPreviewRunes)
	redactedTarget := sanitizeTargetPath(targetPath)

	ev.Kind = proto.EventApprovalRequested
	ev.TurnState = proto.TurnStateWaitingApproval
	ev.SummaryRedacted = buildApprovalSummary(toolName, redactedPreview, redactedTarget)
	ev.Approval = &proto.ApprovalEnvelope{
		ApprovalID:             approvalID,
		SessionID:              ev.SessionID,
		AgentKind:              proto.AgentKindClaude,
		ToolName:               toolName,
		ActionKind:             actionKind,
		CommandPreviewRedacted: redactedPreview,
		TargetPath:             redactedTarget,
		RiskLevel:              riskLevel,
		PolicyTier:             policyTier,
		PolicyRuleID:           ruleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        nowMs,
		ExpiresAtUnixMs:        nowMs + proto.DefaultApprovalTTLMs,
	}

	if err := ev.Validate(); err != nil {
		return fmt.Errorf("%w: canonical validation failed: %v", ErrInvalidPayload, err)
	}

	key := replyKey{sessionID: ev.SessionID, approvalID: approvalID}
	inserted := a.replyCache.putIfAbsent(key, replyContext{
		sessionID:       ev.SessionID,
		hookEventName:   hookEvent,
		toolName:        toolName,
		updatedInput:    cachedInput,
		hasUpdatedInput: hasInput,
	})
	if !inserted {
		return fmt.Errorf("%w: duplicate active approval id %q", ErrInvalidPayload, approvalID)
	}
	return nil
}

func populateNotificationEvent(ev *proto.AgentEvent, payload claudeInboundPayload) {
	notifType := strings.ToLower(strings.TrimSpace(payload.NotificationType))
	rawSummary := firstNonEmpty(
		joinNonEmpty(": ", strings.TrimSpace(payload.Title), strings.TrimSpace(payload.Message)),
		notifType,
		"notification",
	)
	ev.SummaryRedacted = proto.RedactPreview(rawSummary, proto.DefaultMaxSummaryRunes)

	switch notifType {
	case "idle_prompt", "elicitation_dialog":
		ev.Kind = proto.EventTurnCompleted
		ev.TurnState = proto.TurnStateWaitingInput
	case "permission_prompt":
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateWaitingApproval
	case "auth_success":
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateIdle
	default:
		ev.Kind = proto.EventTurnWorking
		ev.TurnState = proto.TurnStateThinking
	}
}

// Claude Code official hook response wire structs (strictly internal to adapter).
type claudeHookResponse struct {
	HookSpecificOutput any `json:"hookSpecificOutput"`
}

type permissionRequestOutput struct {
	HookEventName string                    `json:"hookEventName"`
	Decision      permissionRequestDecision `json:"decision"`
}

type permissionRequestDecision struct {
	Behavior     string          `json:"behavior"`
	UpdatedInput json.RawMessage `json:"updatedInput,omitempty"`
	Message      string          `json:"message,omitempty"`
	Interrupt    bool            `json:"interrupt,omitempty"`
}

type preToolUseOutput struct {
	HookEventName            string `json:"hookEventName"`
	PermissionDecision       string `json:"permissionDecision"`
	PermissionDecisionReason string `json:"permissionDecisionReason,omitempty"`
}

func (a *Adapter) peekHookEvent(sessionID, approvalID string) string {
	key := replyKey{
		sessionID:  strings.TrimSpace(sessionID),
		approvalID: strings.TrimSpace(approvalID),
	}
	if rc, ok := a.replyCache.peek(key); ok && rc.hookEventName != "" {
		return rc.hookEventName
	}
	return hookEventPermissionRequest
}

func denyJSONForHook(hookEvent, message string) []byte {
	if hookEvent == hookEventPreToolUse {
		return mustMarshalPreToolDeny(message)
	}
	return mustMarshalPermissionDeny(message)
}

// TranslateDecision translates a canonical ApprovalDecision into Claude Code's
// official `hookSpecificOutput` JSON response and command-hook exit code:
//
//   - Valid `PermissionRequest` allow/deny (matching cached session & tool):
//     exit `0` + `PermissionRequest` `hookSpecificOutput` JSON (including
//     preserved `updatedInput` for `ExitPlanMode` allow).
//   - Timeout fail-closed deny (`DecisionTimeoutDeny`): exit `2` +
//     hook-accurate deny JSON (`err == nil` when context was active).
//   - `PreToolUse` allow: exit `0` + `PreToolUse` `permissionDecision: "allow"`.
//   - `PreToolUse` deny: exit `2` + `PreToolUse` `permissionDecision: "deny"`.
//   - Empty, malformed, mismatched (`approvalId`/`sessionId`/`toolName`),
//     expired allow, Tier C `auto_policy` allow, missing/evicted cache context,
//     or missing `ExitPlanMode` `updatedInput`: fail-closed with exit `2`,
//     hook-accurate deny JSON (peeking active cache without consuming on
//     validation/mismatch errors), and a non-nil error.
//
// Note: HTTP hook responders always write `body` with HTTP 200 OK so Claude Code
// applies the JSON decision rather than treating non-2xx as fail-open; if
// errors.Is(err, ErrMissingApprovalContext), a PreToolUse HTTP route should
// synthesize a PreToolUse deny JSON payload.
func (a *Adapter) TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) ([]byte, int, error) {
	hookHint := a.peekHookEvent(envelope.SessionID, envelope.ApprovalID)

	if err := envelope.Validate(); err != nil {
		msg := "invalid approval envelope; denied fail-closed"
		return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: envelope: %v", ErrInvalidDecision, err)
	}
	if envelope.AgentKind != proto.AgentKindClaude {
		msg := "unexpected agent kind; denied fail-closed"
		return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: agentKind %q is not claude", ErrInvalidDecision, envelope.AgentKind)
	}
	normalizedTool, err := normalizeToolName(envelope.ToolName)
	if err != nil {
		msg := "invalid toolName; denied fail-closed"
		return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if err := decision.Validate(); err != nil {
		msg := "invalid approval decision; denied fail-closed"
		return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: %v", ErrInvalidDecision, err)
	}
	if decision.ApprovalID != envelope.ApprovalID {
		msg := "approvalId mismatch; denied fail-closed"
		return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: decision approvalId %q != envelope %q", ErrInvalidDecision, decision.ApprovalID, envelope.ApprovalID)
	}
	if decision.Allow {
		if envelope.Status.IsTerminal() &&
			envelope.Status != proto.ApprovalApproved &&
			envelope.Status != proto.ApprovalAutoApproved {
			msg := "terminal non-approved envelope cannot allow; denied fail-closed"
			return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: cannot allow envelope in status %q", ErrInvalidDecision, envelope.Status)
		}
		if envelope.PolicyTier == proto.PolicyTierCEscalate &&
			(decision.Source == proto.DecisionAutoPolicy || envelope.Status == proto.ApprovalAutoApproved) {
			msg := "tier_c_escalate action cannot be auto-approved; denied fail-closed"
			return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: auto_policy cannot allow tier_c_escalate approval", ErrInvalidDecision)
		}
		nowMs := a.now().UnixMilli()
		if (envelope.Status == proto.ApprovalPending && nowMs >= envelope.ExpiresAtUnixMs) ||
			decision.DecidedAtUnixMs >= envelope.ExpiresAtUnixMs {
			msg := "approval expired; denied fail-closed"
			return denyJSONForHook(hookHint, msg), ExitBlockDeny, fmt.Errorf("%w: approval %q expired before allow decision", ErrInvalidDecision, envelope.ApprovalID)
		}
	}

	key := replyKey{sessionID: envelope.SessionID, approvalID: envelope.ApprovalID}
	replyCtx, found, mismatch := a.replyCache.takeIfMatch(key, func(rc replyContext) bool {
		return rc.sessionID == envelope.SessionID && canonicalToolEqual(rc.toolName, normalizedTool)
	})
	if mismatch {
		msg := "approval toolName mismatch; denied fail-closed"
		return denyJSONForHook(replyCtx.hookEventName, msg), ExitBlockDeny, fmt.Errorf("%w: envelope toolName %q does not match cached %q", ErrInvalidDecision, normalizedTool, replyCtx.toolName)
	}

	reason := proto.RedactPreview(strings.TrimSpace(decision.Reason), proto.DefaultMaxSummaryRunes)
	if !decision.Allow && reason == "" {
		if decision.Source == proto.DecisionTimeoutDeny {
			reason = "Approval timed out; denied fail-closed by AirTTY."
		} else {
			reason = "Denied by AirTTY."
		}
	}

	// Never fail open on cache miss (eviction, TTL expiry, or replay): command
	// hooks always exit 2, and HTTP callers receive ErrMissingApprovalContext so
	// route-specific PreToolUse handlers can synthesize exact deny JSON.
	if !found {
		if decision.Allow {
			if isExitPlanMode(normalizedTool, "") {
				return mustMarshalPermissionDeny("Missing cached ExitPlanMode input; denied fail-closed by AirTTY."), ExitBlockDeny, fmt.Errorf("%w: %w", ErrMissingExitPlanInput, ErrMissingApprovalContext)
			}
			return mustMarshalPermissionDeny("Missing or expired approval context; denied fail-closed by AirTTY."), ExitBlockDeny, ErrMissingApprovalContext
		}
		return mustMarshalPermissionDeny(reason), ExitBlockDeny, ErrMissingApprovalContext
	}

	hookEvent := replyCtx.hookEventName
	if hookEvent == "" {
		hookEvent = hookEventPermissionRequest
	}

	if hookEvent == hookEventPreToolUse {
		if decision.Allow {
			body, err := json.Marshal(claudeHookResponse{
				HookSpecificOutput: preToolUseOutput{
					HookEventName:            hookEventPreToolUse,
					PermissionDecision:       "allow",
					PermissionDecisionReason: reason,
				},
			})
			if err != nil {
				return mustMarshalPreToolDeny("failed to encode allow decision; denied fail-closed"), ExitBlockDeny, err
			}
			return body, ExitAllowOrJSON, nil
		}
		return mustMarshalPreToolDeny(reason), ExitBlockDeny, nil
	}

	// PermissionRequest flow.
	if decision.Allow {
		decPayload := permissionRequestDecision{
			Behavior: "allow",
		}
		if isExitPlanMode(normalizedTool, replyCtx.toolName) {
			if !replyCtx.hasUpdatedInput || len(replyCtx.updatedInput) == 0 {
				return mustMarshalPermissionDeny("Missing cached ExitPlanMode input; denied fail-closed by AirTTY."), ExitBlockDeny, ErrMissingExitPlanInput
			}
			decPayload.UpdatedInput = json.RawMessage(replyCtx.updatedInput)
		}
		body, err := json.Marshal(claudeHookResponse{
			HookSpecificOutput: permissionRequestOutput{
				HookEventName: hookEventPermissionRequest,
				Decision:      decPayload,
			},
		})
		if err != nil {
			return mustMarshalPermissionDeny("failed to encode allow decision; denied fail-closed"), ExitBlockDeny, err
		}
		return body, ExitAllowOrJSON, nil
	}

	exitCode := ExitAllowOrJSON
	if decision.Source == proto.DecisionTimeoutDeny {
		exitCode = ExitBlockDeny
	}
	return mustMarshalPermissionDeny(reason), exitCode, nil
}

func mustMarshalPermissionDeny(message string) []byte {
	body, err := json.Marshal(claudeHookResponse{
		HookSpecificOutput: permissionRequestOutput{
			HookEventName: hookEventPermissionRequest,
			Decision: permissionRequestDecision{
				Behavior:  "deny",
				Message:   message,
				Interrupt: true,
			},
		},
	})
	if err != nil {
		return []byte(`{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by AirTTY.","interrupt":true}}}`)
	}
	return body
}

func mustMarshalPreToolDeny(reason string) []byte {
	body, err := json.Marshal(claudeHookResponse{
		HookSpecificOutput: preToolUseOutput{
			HookEventName:            hookEventPreToolUse,
			PermissionDecision:       "deny",
			PermissionDecisionReason: reason,
		},
	})
	if err != nil {
		return []byte(`{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Denied by AirTTY."}}`)
	}
	return body
}

func resolveHookEventName(rawName string, kind agent.InboundKind) (string, error) {
	if rawName == "" {
		switch kind {
		case agent.InboundApprovalRequest:
			return hookEventPermissionRequest, nil
		case agent.InboundToolBefore:
			return hookEventPreToolUse, nil
		case agent.InboundToolAfter:
			return hookEventPostToolUse, nil
		case agent.InboundNotification:
			return hookEventNotification, nil
		case agent.InboundTurnStop:
			return hookEventStop, nil
		case agent.InboundTurnStart:
			return hookEventUserPromptSubmit, nil
		case agent.InboundSessionStart:
			return hookEventSessionStart, nil
		case agent.InboundError:
			return hookEventPostToolUseFailure, nil
		default:
			return "", fmt.Errorf("%w: missing hook_event_name", ErrInvalidPayload)
		}
	}

	// Reject explicit contradictions between hook_event_name and InboundKind.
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
			if kind != agent.InboundToolAfter {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventPostToolUseFailure:
			if kind != agent.InboundToolAfter && kind != agent.InboundError {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventNotification:
			if kind != agent.InboundNotification {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventStop:
			if kind != agent.InboundTurnStop && kind != agent.InboundError {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventUserPromptSubmit:
			if kind != agent.InboundTurnStart {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		case hookEventSessionStart:
			if kind != agent.InboundSessionStart {
				return "", fmt.Errorf("%w: hook_event_name %q mismatches inbound kind %q", ErrInvalidPayload, rawName, kind)
			}
		default:
			return "", fmt.Errorf("%w: unsupported hook_event_name %q", ErrInvalidPayload, rawName)
		}
	}
	return rawName, nil
}

func parseToolFields(payload claudeInboundPayload) (toolName, rawCmd, preview, targetPath string, compactedInput []byte, err error) {
	toolName, err = normalizeToolName(payload.ToolName)
	if err != nil {
		return "", "", "", "", nil, err
	}

	var rawMap map[string]json.RawMessage
	rawInput := bytes.TrimSpace(payload.ToolInput)
	if len(rawInput) > 0 && !bytes.Equal(rawInput, []byte("null")) {
		if rawInput[0] != '{' {
			return "", "", "", "", nil, fmt.Errorf("%w: tool_input must be a JSON object", ErrInvalidPayload)
		}
		var compactBuf bytes.Buffer
		if err := json.Compact(&compactBuf, rawInput); err != nil {
			return "", "", "", "", nil, fmt.Errorf("%w: invalid tool_input json: %v", ErrInvalidPayload, err)
		}
		compactedInput = compactBuf.Bytes()
		// Decode into a generic RawMessage map so non-string fields on MCP or
		// third-party tools (e.g. object `query` or numeric `path`) never fail
		// translation and falsely trip the L1 circuit breaker.
		if err := json.Unmarshal(compactedInput, &rawMap); err != nil {
			return "", "", "", "", nil, fmt.Errorf("%w: decode tool_input object: %v", ErrInvalidPayload, err)
		}
	}

	command := extractJSONString(rawMap, "command")
	cmd := extractJSONString(rawMap, "cmd")
	description := extractJSONString(rawMap, "description")
	filePath := extractJSONString(rawMap, "file_path")
	pathVal := extractJSONString(rawMap, "path")
	notebookPath := extractJSONString(rawMap, "notebook_path")
	pattern := extractJSONString(rawMap, "pattern")
	urlVal := extractJSONString(rawMap, "url")
	query := extractJSONString(rawMap, "query")
	plan := extractJSONString(rawMap, "plan")
	allowed := rawMap["allowedPrompts"]

	targetPath = firstNonEmpty(
		strings.TrimSpace(filePath),
		strings.TrimSpace(notebookPath),
		strings.TrimSpace(pathVal),
	)

	switch toolName {
	case "Bash":
		rawCmd = strings.TrimSpace(firstNonEmpty(command, cmd))
		preview = firstNonEmpty(rawCmd, strings.TrimSpace(description))
	case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit":
		// Never copy raw old_string/new_string/content source code into previews (N7).
		preview = firstNonEmpty(strings.TrimSpace(description), targetPath)
	case "Glob", "Grep", "LS":
		preview = joinNonEmpty(" in ", strings.TrimSpace(pattern), targetPath)
	case "WebFetch":
		preview = strings.TrimSpace(urlVal)
	case "WebSearch":
		preview = strings.TrimSpace(query)
	case toolExitPlanMode:
		preview = summarizePlanPreview(plan, allowed)
	default:
		rawCmd = strings.TrimSpace(firstNonEmpty(command, cmd))
		preview = firstNonEmpty(
			rawCmd,
			strings.TrimSpace(urlVal),
			strings.TrimSpace(query),
			strings.TrimSpace(description),
			targetPath,
		)
	}
	return toolName, rawCmd, preview, targetPath, compactedInput, nil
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

func summarizePlanPreview(plan string, allowedRaw json.RawMessage) string {
	trimmed := strings.TrimSpace(plan)
	firstLine := trimmed
	if idx := strings.IndexAny(trimmed, "\r\n"); idx >= 0 {
		firstLine = strings.TrimSpace(trimmed[:idx])
	}
	firstLine = strings.TrimLeft(firstLine, "# ")

	var allowed []json.RawMessage
	if len(allowedRaw) > 0 {
		_ = json.Unmarshal(allowedRaw, &allowed)
	}
	switch {
	case firstLine != "" && len(allowed) > 0:
		return fmt.Sprintf("exit plan: %s (%d requested permissions)", firstLine, len(allowed))
	case firstLine != "":
		return "exit plan: " + firstLine
	case len(allowed) > 0:
		return fmt.Sprintf("exit plan (%d requested permissions)", len(allowed))
	default:
		return "exit plan mode"
	}
}

func normalizeToolName(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > maxToolNameBytes || !utf8.ValidString(s) || hasControlChar(s) {
		return "", fmt.Errorf("%w: missing or invalid tool_name", ErrInvalidPayload)
	}
	switch strings.ToLower(s) {
	case "bash":
		return "Bash", nil
	case "read":
		return "Read", nil
	case "edit":
		return "Edit", nil
	case "multiedit", "multi_edit":
		return "MultiEdit", nil
	case "write":
		return "Write", nil
	case "notebookedit", "notebook_edit":
		return "NotebookEdit", nil
	case "glob":
		return "Glob", nil
	case "grep":
		return "Grep", nil
	case "ls":
		return "LS", nil
	case "webfetch", "web_fetch":
		return "WebFetch", nil
	case "websearch", "web_search":
		return "WebSearch", nil
	case "exitplanmode", "exit_plan_mode":
		return toolExitPlanMode, nil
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

func isExitPlanMode(envelopeTool, cachedTool string) bool {
	if n, err := normalizeToolName(envelopeTool); err == nil && strings.EqualFold(n, toolExitPlanMode) {
		return true
	}
	if n, err := normalizeToolName(cachedTool); err == nil && strings.EqualFold(n, toolExitPlanMode) {
		return true
	}
	return false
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
		// remain authoritative; manifest rules only fill defaults or elevate Tier B risk.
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

func resolveApprovalID(toolUseID string, now time.Time) (string, error) {
	id := strings.TrimSpace(toolUseID)
	if id == "" {
		return newID("apr-claude", now), nil
	}
	if len(id) > maxApprovalIDBytes || hasControlOrWhitespace(id) || !utf8.ValidString(id) {
		return "", fmt.Errorf("%w: invalid tool_use_id", ErrInvalidPayload)
	}
	return id, nil
}

func validateLoopbackEndpoint(raw string) (string, error) {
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
		// Do not echo raw input in case a malformed URL contains userinfo credentials.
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
