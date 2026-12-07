package proto

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// AirTTY Agent Protocol v1 versioning constants (Master Plan N7, Section 5.3).
// This file strictly defines vendor-neutral canonical schemas; vendor-specific
// tool or hook payloads must stay isolated inside adapter implementations.
const (
	AgentProtocolVersion     = "1.0"
	ClientMinProtocolVersion = "1.0"

	DefaultMaxPreviewRunes = 240
	DefaultMaxSummaryRunes = 280
	DefaultApprovalTTLMs   = 5 * 60 * 1000

	maxRedactInputBytes = 64 * 1024
	redactedToken       = "[REDACTED]"
)

// CompatResult expresses the outcome of comparing two protocol versions.
type CompatResult string

const (
	Compatible      CompatResult = "compatible"
	Degraded        CompatResult = "degraded"
	UpgradeRequired CompatResult = "upgrade_required"
)

// Valid reports whether r is a recognized compatibility result.
func (r CompatResult) Valid() bool {
	switch r {
	case Compatible, Degraded, UpgradeRequired:
		return true
	default:
		return false
	}
}

// ProtocolHandshake carries version negotiation metadata between AirTTY peers.
type ProtocolHandshake struct {
	ProtocolVersion    string   `json:"protocolVersion"`
	MinProtocolVersion string   `json:"minProtocolVersion"`
	ClientKind         string   `json:"clientKind,omitempty"`
	ClientVersion      string   `json:"clientVersion,omitempty"`
	Capabilities       []string `json:"capabilities,omitempty"`
}

// DefaultProtocolHandshake returns the local AirTTY Agent Protocol v1 handshake.
func DefaultProtocolHandshake(clientKind, clientVersion string, capabilities ...string) ProtocolHandshake {
	var caps []string
	if len(capabilities) > 0 {
		caps = append([]string(nil), capabilities...)
	}
	return ProtocolHandshake{
		ProtocolVersion:    AgentProtocolVersion,
		MinProtocolVersion: ClientMinProtocolVersion,
		ClientKind:         strings.TrimSpace(clientKind),
		ClientVersion:      strings.TrimSpace(clientVersion),
		Capabilities:       caps,
	}
}

// Validate checks that the handshake carries well-formed protocol versions and
// that MinProtocolVersion does not exceed ProtocolVersion.
func (h ProtocolHandshake) Validate() error {
	cur, err := parseProtoVersion(h.ProtocolVersion)
	if err != nil {
		return fmt.Errorf("protocolVersion: %w", err)
	}
	minV, err := parseProtoVersion(h.MinProtocolVersion)
	if err != nil {
		return fmt.Errorf("minProtocolVersion: %w", err)
	}
	if compareProtoVersion(minV, cur) > 0 {
		return fmt.Errorf("minProtocolVersion %q exceeds protocolVersion %q", h.MinProtocolVersion, h.ProtocolVersion)
	}
	return nil
}

// EvaluateCompat compares local and remote AirTTY Agent Protocol version strings
// (major.minor or major.minor.patch). Any parse error or major-version mismatch
// fails closed to UpgradeRequired; same major with different minor returns Degraded.
func EvaluateCompat(local, remote string) CompatResult {
	lv, err := parseProtoVersion(local)
	if err != nil {
		return UpgradeRequired
	}
	rv, err := parseProtoVersion(remote)
	if err != nil {
		return UpgradeRequired
	}
	if lv.major != rv.major {
		return UpgradeRequired
	}
	if lv.minor != rv.minor {
		return Degraded
	}
	return Compatible
}

// EvaluateHandshake evaluates mutual compatibility taking each peer's minimum
// supported protocol version into account.
func EvaluateHandshake(local, remote ProtocolHandshake) CompatResult {
	if err := local.Validate(); err != nil {
		return UpgradeRequired
	}
	if err := remote.Validate(); err != nil {
		return UpgradeRequired
	}
	lv, _ := parseProtoVersion(local.ProtocolVersion)
	lmin, _ := parseProtoVersion(local.MinProtocolVersion)
	rv, _ := parseProtoVersion(remote.ProtocolVersion)
	rmin, _ := parseProtoVersion(remote.MinProtocolVersion)
	if compareProtoVersion(rv, lmin) < 0 || compareProtoVersion(lv, rmin) < 0 {
		return UpgradeRequired
	}
	return EvaluateCompat(local.ProtocolVersion, remote.ProtocolVersion)
}

type protoVersion struct {
	major int
	minor int
	patch int
}

func parseProtoVersion(raw string) (protoVersion, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return protoVersion{}, errors.New("version is required")
	}
	parts := strings.Split(s, ".")
	if len(parts) < 2 || len(parts) > 3 {
		return protoVersion{}, fmt.Errorf("invalid version %q: expected major.minor[.patch]", raw)
	}
	nums := make([]int, len(parts))
	for i, p := range parts {
		if p == "" {
			return protoVersion{}, fmt.Errorf("invalid version %q: empty component", raw)
		}
		for _, r := range p {
			if r < '0' || r > '9' {
				return protoVersion{}, fmt.Errorf("invalid version %q: non-numeric component", raw)
			}
		}
		v, err := strconv.Atoi(p)
		if err != nil || v < 0 {
			return protoVersion{}, fmt.Errorf("invalid version %q", raw)
		}
		nums[i] = v
	}
	pv := protoVersion{major: nums[0], minor: nums[1]}
	if len(nums) == 3 {
		pv.patch = nums[2]
	}
	return pv, nil
}

func compareProtoVersion(a, b protoVersion) int {
	if a.major != b.major {
		if a.major < b.major {
			return -1
		}
		return 1
	}
	if a.minor != b.minor {
		if a.minor < b.minor {
			return -1
		}
		return 1
	}
	if a.patch != b.patch {
		if a.patch < b.patch {
			return -1
		}
		return 1
	}
	return 0
}

// AgentEventKind is strictly restricted to the 6 canonical protocol event kinds.
type AgentEventKind string

const (
	EventSessionStarted    AgentEventKind = "session.started"
	EventTurnWorking       AgentEventKind = "turn.working"
	EventApprovalRequested AgentEventKind = "approval.requested"
	EventApprovalResolved  AgentEventKind = "approval.resolved"
	EventTurnCompleted     AgentEventKind = "turn.completed"
	EventTurnFailed        AgentEventKind = "turn.failed"
)

// CanonicalAgentEventKinds returns a fresh slice containing all 6 canonical kinds.
func CanonicalAgentEventKinds() []AgentEventKind {
	return []AgentEventKind{
		EventSessionStarted,
		EventTurnWorking,
		EventApprovalRequested,
		EventApprovalResolved,
		EventTurnCompleted,
		EventTurnFailed,
	}
}

// Valid reports whether k is one of the 6 canonical event kinds.
func (k AgentEventKind) Valid() bool {
	switch k {
	case EventSessionStarted,
		EventTurnWorking,
		EventApprovalRequested,
		EventApprovalResolved,
		EventTurnCompleted,
		EventTurnFailed:
		return true
	default:
		return false
	}
}

// AgentKind identifies which agent family is active inside a terminal session.
type AgentKind string

const (
	AgentKindNone     AgentKind = "none"
	AgentKindClaude   AgentKind = "claude"
	AgentKindCodex    AgentKind = "codex"
	AgentKindGemini   AgentKind = "gemini"
	AgentKindAgy      AgentKind = "agy"
	AgentKindOpenCode AgentKind = "opencode"
	AgentKindOther    AgentKind = "other"
)

// Valid reports whether k is a canonical AgentKind.
func (k AgentKind) Valid() bool {
	switch k {
	case AgentKindNone,
		AgentKindClaude,
		AgentKindCodex,
		AgentKindGemini,
		AgentKindAgy,
		AgentKindOpenCode,
		AgentKindOther:
		return true
	default:
		return false
	}
}

// IntegrationTier identifies which level of the 3-tier adapter fallback chain
// produced an event or manages a session.
type IntegrationTier string

const (
	IntegrationAdapterL1 IntegrationTier = "adapter_l1"
	IntegrationAdapterL2 IntegrationTier = "adapter_l2"
	IntegrationProbeL3   IntegrationTier = "probe_l3"
)

// Valid reports whether t is a canonical IntegrationTier.
func (t IntegrationTier) Valid() bool {
	switch t {
	case IntegrationAdapterL1, IntegrationAdapterL2, IntegrationProbeL3:
		return true
	default:
		return false
	}
}

// TurnState models the optional orthogonal agent turn state within a PTY session.
type TurnState string

const (
	TurnStateNone            TurnState = "none"
	TurnStateIdle            TurnState = "idle"
	TurnStateThinking        TurnState = "thinking"
	TurnStateToolRunning     TurnState = "tool_running"
	TurnStateWaitingApproval TurnState = "waiting_approval"
	TurnStateWaitingInput    TurnState = "waiting_input"
	TurnStateTurnDone        TurnState = "turn_done"
	TurnStateError           TurnState = "error"
)

// Valid reports whether s is a canonical TurnState.
func (s TurnState) Valid() bool {
	switch s {
	case TurnStateNone,
		TurnStateIdle,
		TurnStateThinking,
		TurnStateToolRunning,
		TurnStateWaitingApproval,
		TurnStateWaitingInput,
		TurnStateTurnDone,
		TurnStateError:
		return true
	default:
		return false
	}
}

// RiskLevel classifies the potential blast radius of an approval request.
type RiskLevel string

const (
	RiskLow      RiskLevel = "low"
	RiskMedium   RiskLevel = "medium"
	RiskHigh     RiskLevel = "high"
	RiskCritical RiskLevel = "critical"
)

// Valid reports whether r is a canonical RiskLevel.
func (r RiskLevel) Valid() bool {
	switch r {
	case RiskLow, RiskMedium, RiskHigh, RiskCritical:
		return true
	default:
		return false
	}
}

// Rank returns a sortable severity integer (1=low .. 4=critical, 0=invalid).
func (r RiskLevel) Rank() int {
	switch r {
	case RiskLow:
		return 1
	case RiskMedium:
		return 2
	case RiskHigh:
		return 3
	case RiskCritical:
		return 4
	default:
		return 0
	}
}

// ApprovalStatus records the lifecycle status of an ApprovalEnvelope.
type ApprovalStatus string

const (
	ApprovalPending      ApprovalStatus = "pending"
	ApprovalAutoApproved ApprovalStatus = "auto_approved"
	ApprovalApproved     ApprovalStatus = "approved"
	ApprovalDenied       ApprovalStatus = "denied"
	ApprovalExpired      ApprovalStatus = "expired"
	ApprovalSuperseded   ApprovalStatus = "superseded"
)

// Valid reports whether s is a canonical ApprovalStatus.
func (s ApprovalStatus) Valid() bool {
	switch s {
	case ApprovalPending,
		ApprovalAutoApproved,
		ApprovalApproved,
		ApprovalDenied,
		ApprovalExpired,
		ApprovalSuperseded:
		return true
	default:
		return false
	}
}

// IsTerminal reports whether the approval has left the pending state permanently.
func (s ApprovalStatus) IsTerminal() bool {
	switch s {
	case ApprovalAutoApproved, ApprovalApproved, ApprovalDenied, ApprovalExpired, ApprovalSuperseded:
		return true
	default:
		return false
	}
}

// DecisionSource records what authorized or terminated an approval request.
type DecisionSource string

const (
	DecisionAutoPolicy  DecisionSource = "auto_policy"
	DecisionUserMac     DecisionSource = "user_mac"
	DecisionUserMobile  DecisionSource = "user_mobile"
	DecisionTimeoutDeny DecisionSource = "timeout_deny"
)

// Valid reports whether s is a canonical DecisionSource.
func (s DecisionSource) Valid() bool {
	switch s {
	case DecisionAutoPolicy, DecisionUserMac, DecisionUserMobile, DecisionTimeoutDeny:
		return true
	default:
		return false
	}
}

// PolicyTier identifies the tiered auto-approval engine classification.
type PolicyTier string

const (
	PolicyTierAAuto     PolicyTier = "tier_a_auto"
	PolicyTierBAsk      PolicyTier = "tier_b_ask"
	PolicyTierCEscalate PolicyTier = "tier_c_escalate"
)

// Valid reports whether t is a canonical PolicyTier.
func (t PolicyTier) Valid() bool {
	switch t {
	case PolicyTierAAuto, PolicyTierBAsk, PolicyTierCEscalate:
		return true
	default:
		return false
	}
}

// ApprovalScope determines whether an allow decision applies once or is stored
// as a scoped workspace grant (never overriding hardcoded Tier C blocks).
type ApprovalScope string

const (
	ApprovalScopeOnce      ApprovalScope = "once"
	ApprovalScopeWorkspace ApprovalScope = "workspace"
)

// Valid reports whether s is a canonical ApprovalScope.
func (s ApprovalScope) Valid() bool {
	switch s {
	case ApprovalScopeOnce, ApprovalScopeWorkspace:
		return true
	default:
		return false
	}
}

// AgentEvent is the canonical, vendor-neutral event emitted by adapters,
// brokers, and probes across AirTTY Agent Protocol v1.
type AgentEvent struct {
	EventID          string            `json:"eventId"`
	SessionID        string            `json:"sessionId"`
	WorkspaceID      string            `json:"workspaceId,omitempty"`
	NodeID           string            `json:"nodeId,omitempty"`
	Seq              int64             `json:"seq"`
	Kind             AgentEventKind    `json:"kind"`
	AgentKind        AgentKind         `json:"agentKind"`
	Source           IntegrationTier   `json:"source"`
	TurnState        TurnState         `json:"turnState"`
	SummaryRedacted  string            `json:"summaryRedacted,omitempty"`
	OccurredAtUnixMs int64             `json:"occurredAtUnixMs"`
	Approval         *ApprovalEnvelope `json:"approval,omitempty"`
}

// Validate checks required fields, enum invariants, and approval consistency.
func (e AgentEvent) Validate() error {
	if strings.TrimSpace(e.EventID) == "" {
		return errors.New("eventId is required")
	}
	if strings.TrimSpace(e.SessionID) == "" {
		return errors.New("sessionId is required")
	}
	if e.Seq < 0 {
		return fmt.Errorf("seq must be non-negative, got %d", e.Seq)
	}
	if !e.Kind.Valid() {
		return fmt.Errorf("invalid event kind %q", e.Kind)
	}
	if !e.AgentKind.Valid() {
		return fmt.Errorf("invalid agentKind %q", e.AgentKind)
	}
	if !e.Source.Valid() {
		return fmt.Errorf("invalid source %q", e.Source)
	}
	if !e.TurnState.Valid() {
		return fmt.Errorf("invalid turnState %q", e.TurnState)
	}
	if !utf8.ValidString(e.SummaryRedacted) {
		return errors.New("summaryRedacted must be valid UTF-8")
	}
	if e.OccurredAtUnixMs <= 0 {
		return fmt.Errorf("occurredAtUnixMs must be positive, got %d", e.OccurredAtUnixMs)
	}

	switch e.Kind {
	case EventApprovalRequested:
		if e.Approval == nil {
			return errors.New("approval is required for approval.requested")
		}
		if err := e.Approval.Validate(); err != nil {
			return fmt.Errorf("approval: %w", err)
		}
		if e.Approval.SessionID != e.SessionID {
			return fmt.Errorf("approval.sessionId %q does not match event sessionId %q", e.Approval.SessionID, e.SessionID)
		}
		if e.Approval.Status != ApprovalPending {
			return fmt.Errorf("approval.requested requires status %q, got %q", ApprovalPending, e.Approval.Status)
		}
	case EventApprovalResolved:
		if e.Approval == nil {
			return errors.New("approval is required for approval.resolved")
		}
		if err := e.Approval.Validate(); err != nil {
			return fmt.Errorf("approval: %w", err)
		}
		if e.Approval.SessionID != e.SessionID {
			return fmt.Errorf("approval.sessionId %q does not match event sessionId %q", e.Approval.SessionID, e.SessionID)
		}
		if !e.Approval.Status.IsTerminal() {
			return fmt.Errorf("approval.resolved requires a terminal status, got %q", e.Approval.Status)
		}
	default:
		if e.Approval != nil {
			return fmt.Errorf("approval must be omitted for event kind %q", e.Kind)
		}
	}

	return nil
}

// ApprovalEnvelope represents a vendor-neutral approval request and its audit state.
type ApprovalEnvelope struct {
	ApprovalID             string         `json:"approvalId"`
	SessionID              string         `json:"sessionId"`
	WorkspaceID            string         `json:"workspaceId,omitempty"`
	NodeID                 string         `json:"nodeId,omitempty"`
	AgentKind              AgentKind      `json:"agentKind"`
	ToolName               string         `json:"toolName"`
	ActionKind             string         `json:"actionKind,omitempty"`
	CommandPreviewRedacted string         `json:"commandPreviewRedacted,omitempty"`
	TargetPath             string         `json:"targetPath,omitempty"`
	RiskLevel              RiskLevel      `json:"riskLevel"`
	PolicyTier             PolicyTier     `json:"policyTier"`
	PolicyRuleID           string         `json:"policyRuleId,omitempty"`
	Status                 ApprovalStatus `json:"status"`
	DecisionSource         DecisionSource `json:"decisionSource,omitempty"`
	DecisionSignature      string         `json:"decisionSignature,omitempty"`
	CreatedAtUnixMs        int64          `json:"createdAtUnixMs"`
	ExpiresAtUnixMs        int64          `json:"expiresAtUnixMs"`
}

// Validate checks required fields, enum invariants, and timestamp ordering.
func (a ApprovalEnvelope) Validate() error {
	if strings.TrimSpace(a.ApprovalID) == "" {
		return errors.New("approvalId is required")
	}
	if strings.TrimSpace(a.SessionID) == "" {
		return errors.New("sessionId is required")
	}
	if !a.AgentKind.Valid() || a.AgentKind == AgentKindNone {
		return fmt.Errorf("invalid agentKind %q for approval", a.AgentKind)
	}
	if strings.TrimSpace(a.ToolName) == "" {
		return errors.New("toolName is required")
	}
	if !utf8.ValidString(a.CommandPreviewRedacted) {
		return errors.New("commandPreviewRedacted must be valid UTF-8")
	}
	if !utf8.ValidString(a.TargetPath) {
		return errors.New("targetPath must be valid UTF-8")
	}
	if !a.RiskLevel.Valid() {
		return fmt.Errorf("invalid riskLevel %q", a.RiskLevel)
	}
	if !a.PolicyTier.Valid() {
		return fmt.Errorf("invalid policyTier %q", a.PolicyTier)
	}
	if !a.Status.Valid() {
		return fmt.Errorf("invalid status %q", a.Status)
	}
	if a.Status == ApprovalPending {
		if a.DecisionSource != "" {
			return fmt.Errorf("pending approval must not set decisionSource %q", a.DecisionSource)
		}
	} else {
		if a.Status != ApprovalSuperseded && a.DecisionSource == "" {
			return fmt.Errorf("terminal status %q requires decisionSource", a.Status)
		}
		if a.DecisionSource != "" && !a.DecisionSource.Valid() {
			return fmt.Errorf("invalid decisionSource %q", a.DecisionSource)
		}
	}
	if a.CreatedAtUnixMs <= 0 {
		return fmt.Errorf("createdAtUnixMs must be positive, got %d", a.CreatedAtUnixMs)
	}
	if a.ExpiresAtUnixMs < a.CreatedAtUnixMs {
		return fmt.Errorf("expiresAtUnixMs (%d) must be >= createdAtUnixMs (%d)", a.ExpiresAtUnixMs, a.CreatedAtUnixMs)
	}
	return nil
}

// ApprovalDecision represents an explicit allow/deny outcome applied to a pending approval.
type ApprovalDecision struct {
	ApprovalID      string         `json:"approvalId"`
	Allow           bool           `json:"allow"`
	Scope           ApprovalScope  `json:"scope,omitempty"`
	Reason          string         `json:"reason,omitempty"`
	Source          DecisionSource `json:"source"`
	Signature       string         `json:"signature,omitempty"`
	DecidedAtUnixMs int64          `json:"decidedAtUnixMs"`
	ActorDeviceID   string         `json:"actorDeviceId,omitempty"`
}

// Validate checks required fields and fail-closed decision invariants.
func (d ApprovalDecision) Validate() error {
	if strings.TrimSpace(d.ApprovalID) == "" {
		return errors.New("approvalId is required")
	}
	if d.Scope != "" && !d.Scope.Valid() {
		return fmt.Errorf("invalid scope %q", d.Scope)
	}
	if !d.Source.Valid() {
		return fmt.Errorf("invalid source %q", d.Source)
	}
	if d.Source == DecisionTimeoutDeny && d.Allow {
		return errors.New("timeout_deny decision cannot allow")
	}
	if !utf8.ValidString(d.Reason) {
		return errors.New("reason must be valid UTF-8")
	}
	if d.DecidedAtUnixMs <= 0 {
		return fmt.Errorf("decidedAtUnixMs must be positive, got %d", d.DecidedAtUnixMs)
	}
	return nil
}

// EffectiveScope returns d.Scope when set, defaulting to ApprovalScopeOnce.
func (d ApprovalDecision) EffectiveScope() ApprovalScope {
	if d.Scope == "" {
		return ApprovalScopeOnce
	}
	return d.Scope
}

var (
	ansiCSIRegex    = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]`)
	ansiOSCRegex    = regexp.MustCompile(`\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)`)
	pemBlockRegex   = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)
	pemHeaderRegex  = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[^\s]*`)
	bearerAuthRegex = regexp.MustCompile(`(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{4,}`)
	urlCredsRegex   = regexp.MustCompile(`(?i)\b([a-z][a-z0-9+.-]*://)([^\s/@]+)@`)
	jwtRegex        = regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b`)
	keyPrefixRegex  = regexp.MustCompile(`\b(?:sk-(?:proj-|live-|test-|ant-[A-Za-z0-9_-]+-)?[A-Za-z0-9_-]{10,}|(?:pk|rk)_(?:live|test)_[A-Za-z0-9_-]{10,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,})\b`)
	kvSecretRegex   = regexp.MustCompile(`(?i)\b((?:[A-Za-z0-9_-]*[_-])?(?:password|passwd|pwd|secret[_-]?access[_-]?key|secret|token|api[_-]?key|access[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|private[_-]?key|auth[_-]?token|session[_-]?key|signing[_-]?key))(\s*[:=]\s*)("[^"\r\n]*"|'[^'\r\n]*'|[^\s;,&|)]+)`)
	opaqueWordRegex = regexp.MustCompile(`[A-Za-z0-9_+/=-]{32,}`)
)

// RedactPreview scrubs credentials, API tokens, secret key-value assignments,
// long opaque secret-like tokens, ANSI escape codes, and control characters,
// then safely truncates on UTF-8 rune boundaries to maxRunes (defaulting to
// DefaultMaxPreviewRunes when maxRunes <= 0).
func RedactPreview(raw string, maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = DefaultMaxPreviewRunes
	}
	if raw == "" {
		return ""
	}
	s := clampBytesUTF8(raw, maxRedactInputBytes)

	// Strip terminal escape sequences before token scanning.
	s = ansiOSCRegex.ReplaceAllString(s, "")
	s = ansiCSIRegex.ReplaceAllString(s, "")

	// Scrub multi-line private key blocks before normalizing whitespace.
	s = pemBlockRegex.ReplaceAllString(s, redactedToken)
	s = pemHeaderRegex.ReplaceAllString(s, redactedToken)

	// Scrub URL credentials, Authorization headers, JWTs, known API key prefixes, and kv secrets.
	s = urlCredsRegex.ReplaceAllString(s, "${1}"+redactedToken+"@")
	s = bearerAuthRegex.ReplaceAllStringFunc(s, func(match string) string {
		fields := strings.Fields(match)
		if len(fields) == 0 {
			return redactedToken
		}
		return fields[0] + " " + redactedToken
	})
	s = jwtRegex.ReplaceAllString(s, redactedToken)
	s = keyPrefixRegex.ReplaceAllString(s, redactedToken)
	s = kvSecretRegex.ReplaceAllString(s, "${1}${2}"+redactedToken)

	// Scrub remaining long opaque high-entropy secret tokens while keeping normal
	// file paths and plain prose identifiers intact.
	s = opaqueWordRegex.ReplaceAllStringFunc(s, func(tok string) string {
		if looksLikeSecretToken(tok) {
			return redactedToken
		}
		return tok
	})

	// Remove invalid UTF-8 sequences and control characters; normalize whitespace.
	s = stripControlAndCollapseWS(s)

	return truncateRunes(s, maxRunes)
}

func looksLikeSecretToken(tok string) bool {
	if len(tok) < 32 {
		return false
	}
	if strings.Contains(tok, "[REDACTED]") {
		return false
	}
	// Preserve ordinary absolute filesystem paths (e.g. /Users/foo/bar/file)
	// unless a token looks like a slash-bearing base64/AWS secret key.
	if looksLikeFilesystemPath(tok) {
		return false
	}

	var hasLower, hasUpper, hasDigit, hasSymbol bool
	allHex := true
	for i := 0; i < len(tok); i++ {
		c := tok[i]
		switch {
		case c >= 'a' && c <= 'z':
			hasLower = true
			if c > 'f' {
				allHex = false
			}
		case c >= 'A' && c <= 'Z':
			hasUpper = true
			if c > 'F' {
				allHex = false
			}
		case c >= '0' && c <= '9':
			hasDigit = true
		default:
			hasSymbol = true
			allHex = false
		}
	}

	classes := 0
	if hasLower {
		classes++
	}
	if hasUpper {
		classes++
	}
	if hasDigit {
		classes++
	}
	if hasSymbol {
		classes++
	}

	// Base64-like or multi-class token >= 32 chars (must contain digits to avoid
	// redacting long CamelCase_Snake_Case code identifiers).
	if hasDigit && classes >= 3 {
		return true
	}
	// Long pure hex key (>= 48 chars with both letters and digits; leaves standard 40-char git SHAs readable).
	if allHex && len(tok) >= 48 && hasDigit && (hasLower || hasUpper) {
		return true
	}
	// Very long mixed alphanumeric token (>= 48 chars with digits and letters).
	if len(tok) >= 48 && hasDigit && (hasLower || hasUpper) && !strings.Contains(tok, "/") {
		return true
	}
	return false
}

// looksLikeFilesystemPath distinguishes ordinary file paths such as
// /Users/alice/workspace/airtty/mesh/proto/agent_protocol from slash-bearing
// base64/AWS secret keys such as wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY.
func looksLikeFilesystemPath(tok string) bool {
	if strings.HasSuffix(tok, "=") || strings.Contains(tok, "+") {
		return false
	}
	slashCount := strings.Count(tok, "/")
	if slashCount < 2 {
		return false
	}
	// If any segment mixes uppercase, lowercase, and digits with substantial length
	// (characteristic of base64/AWS secret keys), do not treat as a safe path.
	for _, seg := range strings.Split(tok, "/") {
		if len(seg) < 8 {
			continue
		}
		var lo, up, dig bool
		for i := 0; i < len(seg); i++ {
			c := seg[i]
			switch {
			case c >= 'a' && c <= 'z':
				lo = true
			case c >= 'A' && c <= 'Z':
				up = true
			case c >= '0' && c <= '9':
				dig = true
			}
		}
		if lo && up && dig {
			return false
		}
	}
	return strings.HasPrefix(tok, "/") || slashCount >= 3
}

func clampBytesUTF8(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

func stripControlAndCollapseWS(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	lastSpace := true
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		if r == utf8.RuneError && size == 1 {
			i++
			continue
		}
		i += size
		if r == '\r' || r == '\n' || r == '\t' || unicode.IsSpace(r) {
			if !lastSpace {
				b.WriteByte(' ')
				lastSpace = true
			}
			continue
		}
		if unicode.IsControl(r) || r == '\u200b' || r == '\ufeff' {
			continue
		}
		b.WriteRune(r)
		lastSpace = false
	}
	return strings.TrimSpace(b.String())
}

func truncateRunes(s string, maxRunes int) string {
	if maxRunes <= 0 || utf8.RuneCountInString(s) <= maxRunes {
		return s
	}
	if maxRunes == 1 {
		for _, r := range s {
			return string(r)
		}
	}
	var b strings.Builder
	count := 0
	for _, r := range s {
		if count >= maxRunes-1 {
			break
		}
		b.WriteRune(r)
		count++
	}
	b.WriteRune('…')
	return b.String()
}
