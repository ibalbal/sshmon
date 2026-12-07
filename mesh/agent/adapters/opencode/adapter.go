// Package opencode implements the isolated thin AgentAdapter and pure-stdlib
// loopback HTTP/SSE client for OpenCode (anomalyco/opencode, embedded server).
//
// Architectural invariants (Master Plan N7 & N10):
//   - Zero third-party SDKs and strictly NO @opencode-ai/plugin or dormant
//     permission.ask hooks (skipped by PermissionNext, upstream #7006/#9229).
//   - TranslateInbound emits strictly canonical proto.AgentEvent values (the 6
//     canonical event kinds only) and keeps OpenCode requestID / sessionID
//     mappings encapsulated inside bounded, thread-safe maps.
//   - PrepareSession mutates zero repository files and never touches inherited
//     HTTP_PROXY / HTTPS_PROXY / ALL_PROXY / NO_PROXY environment variables.
package opencode

import (
	"bytes"
	"container/list"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	_ "embed"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

//go:embed manifest.json
var embeddedManifestJSON []byte

const (
	// ServerPasswordEnv is the OpenCode Basic Auth password environment variable
	// injected per session by PrepareSession.
	ServerPasswordEnv = "OPENCODE_SERVER_PASSWORD"
	// ServerUsernameEnv is the OpenCode Basic Auth username environment variable.
	ServerUsernameEnv = "OPENCODE_SERVER_USERNAME"
	// ListenPortExtraEnvKey is the optional SessionLaunchSpec.ExtraEnv key used
	// by callers to select an explicit loopback listen port (0..65535). It is
	// translated into --port <port> and not forwarded to the child process.
	ListenPortExtraEnvKey = "AIRTTY_OPENCODE_PORT"

	// DefaultServerUsername is OpenCode's default HTTP Basic Auth username.
	DefaultServerUsername = "opencode"
	// DefaultListenHost pins OpenCode's embedded HTTP server to IPv4 loopback.
	DefaultListenHost = "127.0.0.1"
	// DefaultListenPort requests an OS-assigned ephemeral loopback port.
	DefaultListenPort = "0"

	// ServerPasswordBytes is the CSPRNG entropy size (256 bits) for per-session
	// OPENCODE_SERVER_PASSWORD values (64 lowercase hex characters).
	ServerPasswordBytes = 32

	// DefaultMaxTrackedEntries caps each internal ID/context mapping table so
	// long-lived adapters cannot leak memory.
	DefaultMaxTrackedEntries = 4096
	// MaxInboundEventBytes bounds raw JSON payloads accepted by TranslateInbound.
	MaxInboundEventBytes = 2 * 1024 * 1024

	maxTargetPathRunes = 512
)

// ReplyInfo holds the vendor-scoped OpenCode identifiers required to POST a
// permission reply. Callers must keep this inside transport wiring and never
// emit raw RequestID or SessionID fields in canonical proto.AgentEvent values.
type ReplyInfo struct {
	ApprovalID string
	RequestID  string
	SessionID  string
}

// Option customizes an Adapter created by New.
type Option func(*Adapter)

// WithMaxTrackedEntries sets the capacity cap for the adapter's internal
// approval, session-binding, metadata, and sequence maps. Values <= 0 use
// DefaultMaxTrackedEntries.
func WithMaxTrackedEntries(n int) Option {
	return func(a *Adapter) {
		if n > 0 {
			a.maxEntries = n
		}
	}
}

// WithDefaultSessionContext configures fallback canonical identifiers attached
// to translated events when no PrepareSession / BindSession record matches.
func WithDefaultSessionContext(sessionID, workspaceID, nodeID string) Option {
	return func(a *Adapter) {
		a.defaultSessionID = strings.TrimSpace(sessionID)
		a.defaultWorkspaceID = strings.TrimSpace(workspaceID)
		a.defaultNodeID = strings.TrimSpace(nodeID)
	}
}

// WithIntegrationTier overrides the IntegrationTier tagged on emitted events
// (defaults to proto.IntegrationAdapterL1).
func WithIntegrationTier(tier proto.IntegrationTier) Option {
	return func(a *Adapter) {
		if tier.Valid() {
			a.defaultSource = tier
		}
	}
}

// WithListenPort sets the default loopback listen port (0..65535) passed via
// --port in PrepareSession when spec.ExtraEnv[ListenPortExtraEnvKey] is unset.
func WithListenPort(port int) Option {
	return func(a *Adapter) {
		a.defaultPort = port
		a.hasDefaultPort = true
	}
}

// WithApprovalTTL sets the default approval envelope TTL, clamped to the
// manifest's TimeoutCeilingSec. Values <= 0 use proto.DefaultApprovalTTLMs.
func WithApprovalTTL(ttl time.Duration) Option {
	return func(a *Adapter) {
		if ttl > 0 {
			a.approvalTTL = ttl
		}
	}
}

// WithClock overrides the clock used for event timestamps (primarily for tests).
func WithClock(now func() time.Time) Option {
	return func(a *Adapter) {
		if now != nil {
			a.now = now
		}
	}
}

// WithRandReader overrides the CSPRNG reader used for per-session passwords and
// event IDs (primarily for deterministic failure tests).
func WithRandReader(r io.Reader) Option {
	return func(a *Adapter) {
		if r != nil {
			a.randReader = r
		}
	}
}

// WithPolicyEngine overrides the agent.PolicyEngine used to evaluate inbound
// permission.asked events (defaults to agent.NewPolicyEngine()).
func WithPolicyEngine(p *agent.PolicyEngine) Option {
	return func(a *Adapter) {
		if p != nil {
			a.policy = p
		}
	}
}

type sessionRequestKey struct {
	sessionID string
	requestID string
}

type approvalRecord struct {
	reply                  ReplyInfo
	canonicalSessionID     string
	workspaceID            string
	nodeID                 string
	toolName               string
	actionKind             string
	commandPreviewRedacted string
	targetPath             string
	riskLevel              proto.RiskLevel
	policyTier             proto.PolicyTier
	policyRuleID           string
	createdAtUnixMs        int64
	expiresAtUnixMs        int64
	elem                   *list.Element
}

type sessionMeta struct {
	workspaceID string
	nodeID      string
	workDir     string
	source      proto.IntegrationTier
	approvalTTL time.Duration
	elem        *list.Element
}

type sessionBinding struct {
	canonicalID string
	openCodeID  string
	elem        *list.Element
}

type seqEntry struct {
	canonicalID string
	seq         int64
	elem        *list.Element
}

// Adapter implements agent.AgentAdapter for OpenCode's embedded HTTP/SSE server.
type Adapter struct {
	manifest agent.AdapterManifest
	policy   *agent.PolicyEngine

	maxEntries         int
	defaultSessionID   string
	defaultWorkspaceID string
	defaultNodeID      string
	defaultSource      proto.IntegrationTier
	defaultPort        int
	hasDefaultPort     bool
	approvalTTL        time.Duration
	now                func() time.Time
	randReader         io.Reader
	eventCounter       atomic.Uint64

	mu            sync.RWMutex
	approvals     map[string]*approvalRecord
	approvalOrder *list.List
	sessReqIndex  map[sessionRequestKey]string
	reqOnlyIndex  map[string]string
	ocToCanonical map[string]*sessionBinding
	canonicalToOC map[string]string
	bindingOrder  *list.List
	metaBySession map[string]*sessionMeta
	metaOrder     *list.List
	seqBySession  map[string]*seqEntry
	seqOrder      *list.List
}

var _ agent.AgentAdapter = (*Adapter)(nil)

// New parses and validates the embedded OpenCode manifest and returns a ready
// thread-safe Adapter.
func New(opts ...Option) (*Adapter, error) {
	m, err := agent.ParseManifestJSON(embeddedManifestJSON)
	if err != nil {
		return nil, fmt.Errorf("parse embedded opencode manifest: %w", err)
	}
	a := &Adapter{
		manifest:      m,
		policy:        agent.NewPolicyEngine(),
		maxEntries:    DefaultMaxTrackedEntries,
		defaultSource: proto.IntegrationAdapterL1,
		approvalTTL:   time.Duration(proto.DefaultApprovalTTLMs) * time.Millisecond,
		now:           time.Now,
		randReader:    rand.Reader,
		approvals:     make(map[string]*approvalRecord),
		approvalOrder: list.New(),
		sessReqIndex:  make(map[sessionRequestKey]string),
		reqOnlyIndex:  make(map[string]string),
		ocToCanonical: make(map[string]*sessionBinding),
		canonicalToOC: make(map[string]string),
		bindingOrder:  list.New(),
		metaBySession: make(map[string]*sessionMeta),
		metaOrder:     list.New(),
		seqBySession:  make(map[string]*seqEntry),
		seqOrder:      list.New(),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(a)
		}
	}
	ceiling := time.Duration(m.TimeoutCeilingSec) * time.Second
	if ceiling > 0 && a.approvalTTL > ceiling {
		a.approvalTTL = ceiling
	}
	if a.hasDefaultPort && (a.defaultPort < 0 || a.defaultPort > 65535) {
		return nil, fmt.Errorf("invalid default listen port %d: must be in 0..65535", a.defaultPort)
	}
	return a, nil
}

// Manifest returns a defensive copy of the embedded OpenCode AdapterManifest.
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

// Probe checks whether the opencode binary is installed and meets minVersion.
func (a *Adapter) Probe(ctx context.Context, runner agent.CommandRunner) agent.ProbeResult {
	return agent.ProbeManifest(ctx, a.manifest, runner)
}

// PrepareSession builds a zero-file-mutation, proxy-safe SessionLaunchPatch
// that launches OpenCode with an embedded loopback HTTP/SSE server bound to
// 127.0.0.1 and protected by a fresh 256-bit random OPENCODE_SERVER_PASSWORD.
func (a *Adapter) PrepareSession(spec agent.SessionLaunchSpec) (agent.SessionLaunchPatch, error) {
	sessionID := strings.TrimSpace(spec.SessionID)
	if sessionID == "" {
		return agent.SessionLaunchPatch{}, errors.New("sessionID is required")
	}

	tier := spec.RequestedTier
	if tier == "" {
		tier = proto.IntegrationAdapterL1
	}
	if !tier.Valid() {
		return agent.SessionLaunchPatch{}, fmt.Errorf("invalid requestedTier %q", spec.RequestedTier)
	}

	// Enforce N10 before inspecting any caller-provided extra environment keys.
	for k := range spec.ExtraEnv {
		if isProxyEnvVar(k) {
			return agent.SessionLaunchPatch{}, fmt.Errorf("extraEnv must not mutate proxy env var %q (N10 invariant)", k)
		}
	}

	if tier == proto.IntegrationProbeL3 {
		return agent.SessionLaunchPatch{
			Tier:    proto.IntegrationProbeL3,
			Cleanup: agent.ComposeCleanup(),
		}, nil
	}

	portStr := DefaultListenPort
	if a.hasDefaultPort {
		portStr = strconv.Itoa(a.defaultPort)
	}
	if rawPort, ok := spec.ExtraEnv[ListenPortExtraEnvKey]; ok && strings.TrimSpace(rawPort) != "" {
		validated, err := validateListenPort(rawPort)
		if err != nil {
			return agent.SessionLaunchPatch{}, err
		}
		portStr = validated
	}

	username := DefaultServerUsername
	if rawUser, ok := spec.ExtraEnv[ServerUsernameEnv]; ok && strings.TrimSpace(rawUser) != "" {
		u := strings.TrimSpace(rawUser)
		if err := validateBasicAuthUsername(u); err != nil {
			return agent.SessionLaunchPatch{}, err
		}
		username = u
	}

	password, err := a.generatePassword()
	if err != nil {
		return agent.SessionLaunchPatch{}, fmt.Errorf("generate %s: %w", ServerPasswordEnv, err)
	}

	env := map[string]string{
		ServerUsernameEnv: username,
		ServerPasswordEnv: password,
	}

	ttl := a.approvalTTL
	if spec.ApprovalTimeoutSec > 0 {
		ttl = time.Duration(a.manifest.EffectiveTimeoutSec(spec.ApprovalTimeoutSec)) * time.Second
	}
	a.recordSessionMeta(sessionID, sessionMeta{
		workspaceID: strings.TrimSpace(spec.WorkspaceID),
		nodeID:      strings.TrimSpace(spec.NodeID),
		workDir:     strings.TrimSpace(spec.WorkDir),
		source:      tier,
		approvalTTL: ttl,
	})

	patch := agent.SessionLaunchPatch{
		Env:     env,
		PreArgs: []string{"--port", portStr, "--hostname", DefaultListenHost},
		Tier:    tier,
		Cleanup: agent.ComposeCleanup(func() error {
			a.clearSessionState(sessionID)
			return nil
		}),
	}
	if err := patch.ValidateNoProxyMutation(); err != nil {
		_ = patch.SafeCleanup()
		return agent.SessionLaunchPatch{}, err
	}
	return patch, nil
}

// BindSession associates a vendor OpenCode sessionID with a canonical AirTTY
// sessionID inside the adapter's bounded mapping table.
func (a *Adapter) BindSession(canonicalSessionID, openCodeSessionID string) error {
	cid := strings.TrimSpace(canonicalSessionID)
	oid := strings.TrimSpace(openCodeSessionID)
	if cid == "" {
		return errors.New("canonical sessionID is required")
	}
	if err := validatePathSegmentID(oid); err != nil {
		return fmt.Errorf("invalid opencode sessionID: %w", err)
	}

	a.mu.Lock()
	defer a.mu.Unlock()
	a.bindSessionLocked(cid, oid)
	return nil
}

// UnbindSession removes any session binding associated with canonicalSessionID.
func (a *Adapter) UnbindSession(canonicalSessionID string) {
	cid := strings.TrimSpace(canonicalSessionID)
	if cid == "" {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if oid, ok := a.canonicalToOC[cid]; ok {
		delete(a.canonicalToOC, cid)
		if b, exists := a.ocToCanonical[oid]; exists {
			a.bindingOrder.Remove(b.elem)
			delete(a.ocToCanonical, oid)
		}
	}
}

// LookupReplyInfo returns the vendor OpenCode identifiers mapped to canonical
// approvalID, if still tracked in the adapter's bounded map.
func (a *Adapter) LookupReplyInfo(approvalID string) (ReplyInfo, bool) {
	id := strings.TrimSpace(approvalID)
	if id == "" {
		return ReplyInfo{}, false
	}
	a.mu.RLock()
	defer a.mu.RUnlock()
	rec, ok := a.approvals[id]
	if !ok {
		return ReplyInfo{}, false
	}
	return rec.reply, true
}

// ForgetApproval deletes the tracked OpenCode reply mapping for approvalID.
func (a *Adapter) ForgetApproval(approvalID string) {
	id := strings.TrimSpace(approvalID)
	if id == "" {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.removeApprovalLocked(id)
}

// TrackedApprovals returns the number of currently tracked approval mappings.
func (a *Adapter) TrackedApprovals() int {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return len(a.approvals)
}

type cachedApprovalMeta struct {
	canonicalSessionID string
	policyTier         proto.PolicyTier
	expiresAtUnixMs    int64
}

// lookupApprovalDecisionMeta returns stored security metadata for approvalID if tracked.
func (a *Adapter) lookupApprovalDecisionMeta(approvalID string) (cachedApprovalMeta, bool) {
	a.mu.RLock()
	defer a.mu.RUnlock()
	rec, ok := a.approvals[strings.TrimSpace(approvalID)]
	if !ok {
		return cachedApprovalMeta{}, false
	}
	return cachedApprovalMeta{
		canonicalSessionID: rec.canonicalSessionID,
		policyTier:         rec.policyTier,
		expiresAtUnixMs:    rec.expiresAtUnixMs,
	}, true
}

// TranslateInbound decodes a raw OpenCode Bus/SSE event payload (either flat
// {"type":...,"properties":...} or /global/event wrapped
// {"directory":...,"payload":{"type":...,"properties":...}}) and translates it
// strictly into a canonical proto.AgentEvent.
//
// Benign non-canonical OpenCode SSE events (such as server.connected,
// server.heartbeat, message.part.updated, file.edited, or user message echoes)
// return (nil, nil) so streaming callers can skip them safely. Malformed JSON,
// oversized payloads, or schema violations on canonical events return an error.
func (a *Adapter) TranslateInbound(raw []byte, kind agent.InboundKind) (*proto.AgentEvent, error) {
	if kind != "" && !kind.Valid() {
		return nil, fmt.Errorf("invalid inbound kind %q", kind)
	}
	if len(raw) > MaxInboundEventBytes {
		return nil, fmt.Errorf("inbound payload exceeds %d byte limit", MaxInboundEventBytes)
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, errors.New("empty inbound payload")
	}

	busEv, err := unwrapBusEvent(trimmed)
	if err != nil {
		return nil, err
	}

	nowMs := a.now().UnixMilli()
	if nowMs <= 0 {
		nowMs = 1
	}

	switch busEv.Type {
	case "permission.asked":
		return a.translatePermissionAsked(busEv.Properties, busEv.Directory, busEv.TimestampMs, nowMs)
	case "permission.replied":
		return a.translatePermissionReplied(busEv.Properties, busEv.TimestampMs, nowMs)
	case "session.created":
		return a.translateSessionCreated(busEv.Properties, busEv.TimestampMs, nowMs)
	case "session.status":
		return a.translateSessionStatus(busEv.Properties, busEv.TimestampMs, nowMs)
	case "session.idle":
		return a.translateSessionIdle(busEv.Properties, busEv.TimestampMs, nowMs)
	case "session.error":
		return a.translateSessionError(busEv.Properties, busEv.TimestampMs, nowMs)
	case "message.updated":
		return a.translateMessageUpdated(busEv.Properties, busEv.TimestampMs, nowMs)
	default:
		// Ignore known/future non-canonical OpenCode SSE noise (heartbeats,
		// deltas, file watcher events, etc.) without failing the stream.
		return nil, nil
	}
}

type permissionReplyBody struct {
	Reply   string `json:"reply"`
	Message string `json:"message,omitempty"`
}

// TranslateDecision translates a canonical ApprovalDecision into OpenCode's
// permission reply JSON body ({"reply":"once"|"always"|"reject"} + optional
// redacted "message" on deny) and exit code 0.
//
// Fail-closed security invariants:
//   - Rejects allow decisions on terminal non-approved envelopes (denied,
//     expired, superseded), expired envelopes (decidedAt >= expiresAt, or
//     pending with now >= expiresAt), mismatched session IDs, or auto_policy
//     decisions targeting PolicyTierCEscalate.
//   - Only emits "always" when the effective PolicyTier (merged strictly across
//     envelope and any tracked adapter record) is explicitly known to be
//     PolicyTierAAuto or PolicyTierBAsk. Unknown/evicted tiers and
//     PolicyTierCEscalate always downgrade workspace scope to "once".
func (a *Adapter) TranslateDecision(envelope proto.ApprovalEnvelope, decision proto.ApprovalDecision) ([]byte, int, error) {
	if err := decision.Validate(); err != nil {
		return nil, 0, fmt.Errorf("invalid approval decision: %w", err)
	}
	decisionID := strings.TrimSpace(decision.ApprovalID)
	if envID := strings.TrimSpace(envelope.ApprovalID); envID != "" && envID != decisionID {
		return nil, 0, fmt.Errorf("approvalId mismatch: envelope %q vs decision %q", envelope.ApprovalID, decision.ApprovalID)
	}
	if envelope.AgentKind != "" && envelope.AgentKind != proto.AgentKindOpenCode {
		return nil, 0, fmt.Errorf("unsupported agentKind %q for opencode adapter", envelope.AgentKind)
	}
	if envelope.PolicyTier != "" && !envelope.PolicyTier.Valid() {
		return nil, 0, fmt.Errorf("invalid policyTier %q", envelope.PolicyTier)
	}
	if envelope.Status != "" && !envelope.Status.Valid() {
		return nil, 0, fmt.Errorf("invalid approval status %q", envelope.Status)
	}

	cached, hasCached := a.lookupApprovalDecisionMeta(decisionID)
	if hasCached {
		if envSID := strings.TrimSpace(envelope.SessionID); envSID != "" && envSID != cached.canonicalSessionID {
			return nil, 0, fmt.Errorf("sessionId mismatch: envelope %q vs tracked %q", envelope.SessionID, cached.canonicalSessionID)
		}
	}

	effectiveTier := stricterPolicyTier(envelope.PolicyTier, cached.policyTier)
	expiresAt := stricterExpiryMs(envelope.ExpiresAtUnixMs, cached.expiresAtUnixMs)

	var payload permissionReplyBody
	if decision.Allow {
		if envelope.Status.IsTerminal() &&
			envelope.Status != proto.ApprovalApproved &&
			envelope.Status != proto.ApprovalAutoApproved {
			return nil, 0, fmt.Errorf("cannot allow approval in terminal status %q", envelope.Status)
		}
		if expiresAt > 0 {
			if decision.DecidedAtUnixMs >= expiresAt {
				return nil, 0, fmt.Errorf("%w: decidedAtUnixMs (%d) >= expiresAtUnixMs (%d)", agent.ErrApprovalExpired, decision.DecidedAtUnixMs, expiresAt)
			}
			if (envelope.Status == "" || envelope.Status == proto.ApprovalPending) && a.now().UnixMilli() >= expiresAt {
				return nil, 0, fmt.Errorf("%w: pending approval expired at %d", agent.ErrApprovalExpired, expiresAt)
			}
		}
		if decision.Source == proto.DecisionAutoPolicy && effectiveTier == proto.PolicyTierCEscalate {
			return nil, 0, errors.New("auto_policy decision cannot allow a tier_c_escalate approval")
		}

		scope := decision.EffectiveScope()
		if scope == proto.ApprovalScopeWorkspace &&
			(effectiveTier == proto.PolicyTierAAuto || effectiveTier == proto.PolicyTierBAsk) {
			payload.Reply = "always"
		} else {
			payload.Reply = "once"
		}
	} else {
		payload.Reply = "reject"
		if msg := proto.RedactPreview(decision.Reason, proto.DefaultMaxSummaryRunes); msg != "" {
			payload.Message = msg
		}
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return nil, 0, fmt.Errorf("marshal opencode reply: %w", err)
	}
	return body, 0, nil
}

// --- OpenCode wire envelope parsing (kept strictly unexported) ---

type rawEnvelope struct {
	Directory  string          `json:"directory"`
	Payload    json.RawMessage `json:"payload"`
	Type       string          `json:"type"`
	Properties json.RawMessage `json:"properties"`
	Timestamp  json.RawMessage `json:"timestamp"`
}

type rawBusEvent struct {
	Directory   string
	Type        string
	Properties  json.RawMessage
	TimestampMs int64
}

func unwrapBusEvent(trimmed []byte) (rawBusEvent, error) {
	if trimmed[0] != '{' {
		return rawBusEvent{}, errors.New("inbound event must be a JSON object")
	}
	var env rawEnvelope
	if err := decodeSingleJSON(trimmed, &env); err != nil {
		return rawBusEvent{}, fmt.Errorf("decode inbound event: %w", err)
	}

	if strings.TrimSpace(env.Type) == "" && len(bytes.TrimSpace(env.Payload)) > 0 {
		p := bytes.TrimSpace(env.Payload)
		if p[0] != '{' {
			return rawBusEvent{}, errors.New("wrapped event payload must be a JSON object")
		}
		var inner struct {
			Type       string          `json:"type"`
			Properties json.RawMessage `json:"properties"`
			Timestamp  json.RawMessage `json:"timestamp"`
		}
		if err := decodeSingleJSON(p, &inner); err != nil {
			return rawBusEvent{}, fmt.Errorf("decode wrapped event payload: %w", err)
		}
		evType := strings.TrimSpace(inner.Type)
		if evType == "" {
			return rawBusEvent{}, errors.New("missing event type in wrapped payload")
		}
		ts := parseFlexibleTimestampMs(inner.Timestamp)
		if ts <= 0 {
			ts = parseFlexibleTimestampMs(env.Timestamp)
		}
		return rawBusEvent{
			Directory:   strings.TrimSpace(env.Directory),
			Type:        evType,
			Properties:  inner.Properties,
			TimestampMs: ts,
		}, nil
	}

	evType := strings.TrimSpace(env.Type)
	if evType == "" {
		return rawBusEvent{}, errors.New("missing event type")
	}
	return rawBusEvent{
		Directory:   strings.TrimSpace(env.Directory),
		Type:        evType,
		Properties:  env.Properties,
		TimestampMs: parseFlexibleTimestampMs(env.Timestamp),
	}, nil
}

func decodeSingleJSON(data []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	if err := dec.Decode(dst); err != nil {
		return err
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		if err == nil {
			return errors.New("unexpected trailing JSON data")
		}
		return fmt.Errorf("trailing JSON data: %w", err)
	}
	return nil
}

func decodePropertiesObject(raw json.RawMessage, dst any) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return errors.New("missing event properties")
	}
	if trimmed[0] != '{' {
		return errors.New("event properties must be a JSON object")
	}
	return decodeSingleJSON(trimmed, dst)
}

func (a *Adapter) translatePermissionAsked(propsRaw json.RawMessage, wrappedDir string, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		ID           string         `json:"id"`
		RequestID    string         `json:"requestID"`
		PermissionID string         `json:"permissionID"`
		SessionID    string         `json:"sessionID"`
		Permission   string         `json:"permission"`
		Type         string         `json:"type"`
		ToolName     string         `json:"toolName"`
		Title        string         `json:"title"`
		Patterns     []string       `json:"patterns"`
		Metadata     map[string]any `json:"metadata"`
		Time         *struct {
			Created int64 `json:"created"`
		} `json:"time"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("permission.asked: %w", err)
	}

	requestID := firstNonEmpty(props.ID, props.RequestID, props.PermissionID)
	if err := validatePathSegmentID(requestID); err != nil {
		return nil, fmt.Errorf("permission.asked request id: %w", err)
	}

	ocSessionID := strings.TrimSpace(props.SessionID)
	if ocSessionID != "" {
		if err := validatePathSegmentID(ocSessionID); err != nil {
			return nil, fmt.Errorf("permission.asked session id: %w", err)
		}
	}
	canonicalSessionID, err := a.resolveCanonicalSessionID(ocSessionID)
	if err != nil {
		return nil, fmt.Errorf("permission.asked: %w", err)
	}

	toolName := strings.ToLower(strings.TrimSpace(firstNonEmpty(props.Permission, props.Type, props.ToolName)))
	if toolName == "" {
		return nil, errors.New("permission.asked: missing permission/tool name")
	}
	toolName = proto.RedactPreview(toolName, 64)
	if toolName == "" {
		return nil, errors.New("permission.asked: empty normalized tool name")
	}

	occurredMs := chooseTimestampMs(nowMs, envTsMs)
	if props.Time != nil && props.Time.Created > 0 {
		occurredMs = normalizeUnixMs(props.Time.Created)
	}

	rawPreview := extractCommandPreview(props.Metadata, props.Patterns, props.Title)
	previewRedacted := proto.RedactPreview(rawPreview, proto.DefaultMaxPreviewRunes)

	rawTarget := extractTargetPath(toolName, props.Metadata, props.Patterns)
	targetPath := proto.RedactPreview(rawTarget, maxTargetPathRunes)

	rule := a.matchRiskRule(toolName)
	meta := a.lookupSessionMeta(canonicalSessionID)

	// Authoritative PrepareSession WorkDir always takes precedence over the
	// untrusted wrapped /global/event directory field.
	workspaceRoot := meta.workDir
	if workspaceRoot == "" {
		workspaceRoot = strings.TrimSpace(wrappedDir)
	}
	riskLevel, policyTier, policyRuleID := a.evaluatePermissionRisk(
		meta.workspaceID,
		toolName,
		props.Metadata,
		props.Patterns,
		rawTarget,
		workspaceRoot,
		rule,
	)

	ttl := meta.approvalTTL
	if ttl <= 0 {
		ttl = a.approvalTTL
	}
	expiresMs := occurredMs + ttl.Milliseconds()
	if expiresMs < occurredMs {
		expiresMs = occurredMs
	}

	approvalID := deriveApprovalID(ocSessionID, requestID)
	rec := &approvalRecord{
		reply: ReplyInfo{
			ApprovalID: approvalID,
			RequestID:  requestID,
			SessionID:  ocSessionID,
		},
		canonicalSessionID:     canonicalSessionID,
		workspaceID:            meta.workspaceID,
		nodeID:                 meta.nodeID,
		toolName:               toolName,
		actionKind:             rule.ActionKind,
		commandPreviewRedacted: previewRedacted,
		targetPath:             targetPath,
		riskLevel:              riskLevel,
		policyTier:             policyTier,
		policyRuleID:           policyRuleID,
		createdAtUnixMs:        occurredMs,
		expiresAtUnixMs:        expiresMs,
	}
	a.storeApproval(rec)

	env := proto.ApprovalEnvelope{
		ApprovalID:             approvalID,
		SessionID:              canonicalSessionID,
		WorkspaceID:            meta.workspaceID,
		NodeID:                 meta.nodeID,
		AgentKind:              proto.AgentKindOpenCode,
		ToolName:               toolName,
		ActionKind:             rule.ActionKind,
		CommandPreviewRedacted: previewRedacted,
		TargetPath:             targetPath,
		RiskLevel:              rec.riskLevel,
		PolicyTier:             rec.policyTier,
		PolicyRuleID:           rec.policyRuleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        rec.createdAtUnixMs,
		ExpiresAtUnixMs:        rec.expiresAtUnixMs,
	}

	summary := fmt.Sprintf("Approval requested for %s", toolName)
	if previewRedacted != "" {
		summary = fmt.Sprintf("Approval requested for %s: %s", toolName, previewRedacted)
	}
	return a.buildEvent(
		canonicalSessionID,
		meta,
		proto.EventApprovalRequested,
		proto.TurnStateWaitingApproval,
		summary,
		occurredMs,
		&env,
	)
}

func (a *Adapter) translatePermissionReplied(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		SessionID    string `json:"sessionID"`
		RequestID    string `json:"requestID"`
		PermissionID string `json:"permissionID"`
		ID           string `json:"id"`
		Reply        string `json:"reply"`
		Response     string `json:"response"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("permission.replied: %w", err)
	}

	requestID := firstNonEmpty(props.RequestID, props.PermissionID, props.ID)
	if err := validatePathSegmentID(requestID); err != nil {
		return nil, fmt.Errorf("permission.replied request id: %w", err)
	}
	ocSessionID := strings.TrimSpace(props.SessionID)
	if ocSessionID != "" {
		if err := validatePathSegmentID(ocSessionID); err != nil {
			return nil, fmt.Errorf("permission.replied session id: %w", err)
		}
	}

	replyVal := strings.ToLower(strings.TrimSpace(firstNonEmpty(props.Reply, props.Response)))
	var status proto.ApprovalStatus
	switch replyVal {
	case "once", "always":
		status = proto.ApprovalApproved
	case "reject":
		status = proto.ApprovalDenied
	default:
		return nil, fmt.Errorf("permission.replied: invalid reply value %q", replyVal)
	}

	occurredMs := chooseTimestampMs(nowMs, envTsMs)

	rec, found := a.consumeApprovalByVendor(ocSessionID, requestID)
	var env proto.ApprovalEnvelope
	var canonicalSessionID string
	var meta sessionMeta

	if found {
		canonicalSessionID = rec.canonicalSessionID
		meta = a.lookupSessionMeta(canonicalSessionID)
		if meta.workspaceID == "" {
			meta.workspaceID = rec.workspaceID
		}
		if meta.nodeID == "" {
			meta.nodeID = rec.nodeID
		}
		env = proto.ApprovalEnvelope{
			ApprovalID:             rec.reply.ApprovalID,
			SessionID:              canonicalSessionID,
			WorkspaceID:            meta.workspaceID,
			NodeID:                 meta.nodeID,
			AgentKind:              proto.AgentKindOpenCode,
			ToolName:               rec.toolName,
			ActionKind:             rec.actionKind,
			CommandPreviewRedacted: rec.commandPreviewRedacted,
			TargetPath:             rec.targetPath,
			RiskLevel:              rec.riskLevel,
			PolicyTier:             rec.policyTier,
			PolicyRuleID:           rec.policyRuleID,
			Status:                 status,
			DecisionSource:         proto.DecisionUserMac,
			CreatedAtUnixMs:        rec.createdAtUnixMs,
			ExpiresAtUnixMs:        rec.expiresAtUnixMs,
		}
	} else {
		var err error
		canonicalSessionID, err = a.resolveCanonicalSessionID(ocSessionID)
		if err != nil {
			return nil, fmt.Errorf("permission.replied: %w", err)
		}
		meta = a.lookupSessionMeta(canonicalSessionID)
		env = proto.ApprovalEnvelope{
			ApprovalID:      deriveApprovalID(ocSessionID, requestID),
			SessionID:       canonicalSessionID,
			WorkspaceID:     meta.workspaceID,
			NodeID:          meta.nodeID,
			AgentKind:       proto.AgentKindOpenCode,
			ToolName:        "unknown",
			ActionKind:      "other",
			RiskLevel:       proto.RiskMedium,
			PolicyTier:      proto.PolicyTierBAsk,
			Status:          status,
			DecisionSource:  proto.DecisionUserMac,
			CreatedAtUnixMs: occurredMs,
			ExpiresAtUnixMs: occurredMs,
		}
	}

	summary := fmt.Sprintf("Approval %s for %s", status, env.ToolName)
	return a.buildEvent(
		canonicalSessionID,
		meta,
		proto.EventApprovalResolved,
		proto.TurnStateThinking,
		summary,
		occurredMs,
		&env,
	)
}

func (a *Adapter) translateSessionCreated(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		SessionID string `json:"sessionID"`
		ID        string `json:"id"`
		Title     string `json:"title"`
		Info      *struct {
			ID    string `json:"id"`
			Title string `json:"title"`
			Time  *struct {
				Created int64 `json:"created"`
			} `json:"time"`
		} `json:"info"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("session.created: %w", err)
	}

	ocSessionID := firstNonEmpty(props.SessionID, props.ID)
	title := props.Title
	occurredMs := chooseTimestampMs(nowMs, envTsMs)
	if props.Info != nil {
		ocSessionID = firstNonEmpty(props.Info.ID, ocSessionID)
		title = firstNonEmpty(props.Info.Title, title)
		if props.Info.Time != nil && props.Info.Time.Created > 0 {
			occurredMs = normalizeUnixMs(props.Info.Time.Created)
		}
	}

	canonicalSessionID, err := a.resolveCanonicalSessionID(ocSessionID)
	if err != nil {
		return nil, fmt.Errorf("session.created: %w", err)
	}
	meta := a.lookupSessionMeta(canonicalSessionID)

	summary := "Session started"
	if cleanTitle := proto.RedactPreview(title, proto.DefaultMaxSummaryRunes); cleanTitle != "" {
		summary = "Session started: " + cleanTitle
	}
	return a.buildEvent(canonicalSessionID, meta, proto.EventSessionStarted, proto.TurnStateIdle, summary, occurredMs, nil)
}

func (a *Adapter) translateSessionStatus(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		SessionID string          `json:"sessionID"`
		Status    json.RawMessage `json:"status"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("session.status: %w", err)
	}
	canonicalSessionID, err := a.resolveCanonicalSessionID(props.SessionID)
	if err != nil {
		return nil, fmt.Errorf("session.status: %w", err)
	}

	statusRaw := bytes.TrimSpace(props.Status)
	if len(statusRaw) == 0 || bytes.Equal(statusRaw, []byte("null")) {
		return nil, errors.New("session.status: missing status")
	}

	var statusType, retryMsg string
	switch statusRaw[0] {
	case '{':
		var obj struct {
			Type    string `json:"type"`
			Message string `json:"message"`
		}
		if err := decodeSingleJSON(statusRaw, &obj); err != nil {
			return nil, fmt.Errorf("session.status: %w", err)
		}
		statusType = strings.ToLower(strings.TrimSpace(obj.Type))
		retryMsg = obj.Message
	case '"':
		var s string
		if err := decodeSingleJSON(statusRaw, &s); err != nil {
			return nil, fmt.Errorf("session.status: %w", err)
		}
		statusType = strings.ToLower(strings.TrimSpace(s))
	default:
		return nil, errors.New("session.status: status must be an object or string")
	}
	if statusType == "" {
		return nil, errors.New("session.status: empty status type")
	}

	meta := a.lookupSessionMeta(canonicalSessionID)
	occurredMs := chooseTimestampMs(nowMs, envTsMs)

	switch statusType {
	case "busy":
		return a.buildEvent(canonicalSessionID, meta, proto.EventTurnWorking, proto.TurnStateThinking, "Turn working", occurredMs, nil)
	case "retry":
		summary := "Turn retrying"
		if clean := proto.RedactPreview(retryMsg, proto.DefaultMaxSummaryRunes); clean != "" {
			summary = "Turn retrying: " + clean
		}
		return a.buildEvent(canonicalSessionID, meta, proto.EventTurnWorking, proto.TurnStateThinking, summary, occurredMs, nil)
	case "idle":
		return a.buildEvent(canonicalSessionID, meta, proto.EventTurnCompleted, proto.TurnStateTurnDone, "Turn completed", occurredMs, nil)
	default:
		return nil, nil
	}
}

func (a *Adapter) translateSessionIdle(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		SessionID string `json:"sessionID"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("session.idle: %w", err)
	}
	canonicalSessionID, err := a.resolveCanonicalSessionID(props.SessionID)
	if err != nil {
		return nil, fmt.Errorf("session.idle: %w", err)
	}
	meta := a.lookupSessionMeta(canonicalSessionID)
	occurredMs := chooseTimestampMs(nowMs, envTsMs)
	return a.buildEvent(canonicalSessionID, meta, proto.EventTurnCompleted, proto.TurnStateTurnDone, "Turn completed", occurredMs, nil)
}

func (a *Adapter) translateSessionError(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		SessionID string          `json:"sessionID"`
		Error     json.RawMessage `json:"error"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("session.error: %w", err)
	}
	canonicalSessionID, err := a.resolveCanonicalSessionID(props.SessionID)
	if err != nil {
		return nil, fmt.Errorf("session.error: %w", err)
	}

	errDetail := extractErrorSummary(props.Error)
	summary := "Turn failed"
	if errDetail != "" {
		summary = "Turn failed: " + errDetail
	}
	meta := a.lookupSessionMeta(canonicalSessionID)
	occurredMs := chooseTimestampMs(nowMs, envTsMs)
	return a.buildEvent(canonicalSessionID, meta, proto.EventTurnFailed, proto.TurnStateError, summary, occurredMs, nil)
}

func (a *Adapter) translateMessageUpdated(propsRaw json.RawMessage, envTsMs, nowMs int64) (*proto.AgentEvent, error) {
	var props struct {
		Info *struct {
			SessionID string          `json:"sessionID"`
			Role      string          `json:"role"`
			Finish    string          `json:"finish"`
			Error     json.RawMessage `json:"error"`
			Time      *struct {
				Created   int64 `json:"created"`
				Completed int64 `json:"completed"`
			} `json:"time"`
		} `json:"info"`
	}
	if err := decodePropertiesObject(propsRaw, &props); err != nil {
		return nil, fmt.Errorf("message.updated: %w", err)
	}
	if props.Info == nil {
		return nil, errors.New("message.updated: missing info")
	}

	role := strings.ToLower(strings.TrimSpace(props.Info.Role))
	if role != "assistant" {
		return nil, nil
	}

	canonicalSessionID, err := a.resolveCanonicalSessionID(props.Info.SessionID)
	if err != nil {
		return nil, fmt.Errorf("message.updated: %w", err)
	}
	meta := a.lookupSessionMeta(canonicalSessionID)
	occurredMs := chooseTimestampMs(nowMs, envTsMs)
	if props.Info.Time != nil {
		switch {
		case props.Info.Time.Completed > 0:
			occurredMs = normalizeUnixMs(props.Info.Time.Completed)
		case props.Info.Time.Created > 0:
			occurredMs = normalizeUnixMs(props.Info.Time.Created)
		}
	}

	if hasJSONValue(props.Info.Error) {
		summary := "Turn failed"
		if detail := extractErrorSummary(props.Info.Error); detail != "" {
			summary = "Turn failed: " + detail
		}
		return a.buildEvent(canonicalSessionID, meta, proto.EventTurnFailed, proto.TurnStateError, summary, occurredMs, nil)
	}

	finish := strings.ToLower(strings.TrimSpace(props.Info.Finish))
	if props.Info.Time != nil && props.Info.Time.Completed > 0 {
		if finish == "tool-calls" || finish == "tool_calls" {
			return a.buildEvent(canonicalSessionID, meta, proto.EventTurnWorking, proto.TurnStateToolRunning, "Tool execution in progress", occurredMs, nil)
		}
		return a.buildEvent(canonicalSessionID, meta, proto.EventTurnCompleted, proto.TurnStateTurnDone, "Turn completed", occurredMs, nil)
	}
	return a.buildEvent(canonicalSessionID, meta, proto.EventTurnWorking, proto.TurnStateThinking, "Turn working", occurredMs, nil)
}

func (a *Adapter) buildEvent(
	canonicalSessionID string,
	meta sessionMeta,
	kind proto.AgentEventKind,
	turnState proto.TurnState,
	summary string,
	occurredMs int64,
	approval *proto.ApprovalEnvelope,
) (*proto.AgentEvent, error) {
	source := meta.source
	if !source.Valid() {
		source = a.defaultSource
	}
	seq, err := a.nextSeq(canonicalSessionID)
	if err != nil {
		return nil, err
	}
	ev := &proto.AgentEvent{
		EventID:          a.newEventID(),
		SessionID:        canonicalSessionID,
		WorkspaceID:      meta.workspaceID,
		NodeID:           meta.nodeID,
		Seq:              seq,
		Kind:             kind,
		AgentKind:        proto.AgentKindOpenCode,
		Source:           source,
		TurnState:        turnState,
		SummaryRedacted:  proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes),
		OccurredAtUnixMs: occurredMs,
		Approval:         approval,
	}
	if err := ev.Validate(); err != nil {
		return nil, fmt.Errorf("canonical event validation failed: %w", err)
	}
	return ev, nil
}

// --- Internal bounded thread-safe maps ---

func (a *Adapter) storeApproval(rec *approvalRecord) {
	a.mu.Lock()
	defer a.mu.Unlock()

	if existing, ok := a.approvals[rec.reply.ApprovalID]; ok {
		// Prevent duplicate permission.asked events with the same vendor ID
		// from downgrading a stricter PolicyTier/RiskLevel (especially Tier C)
		// or extending an earlier expiration deadline.
		if policyTierRank(existing.policyTier) > policyTierRank(rec.policyTier) {
			rec.policyTier = existing.policyTier
			rec.policyRuleID = existing.policyRuleID
			if existing.riskLevel.Rank() > rec.riskLevel.Rank() {
				rec.riskLevel = existing.riskLevel
			}
		} else if existing.riskLevel.Rank() > rec.riskLevel.Rank() {
			rec.riskLevel = existing.riskLevel
			rec.policyRuleID = existing.policyRuleID
		}
		if existing.createdAtUnixMs > 0 && existing.createdAtUnixMs < rec.createdAtUnixMs {
			rec.createdAtUnixMs = existing.createdAtUnixMs
		}
		if existing.expiresAtUnixMs > 0 && existing.expiresAtUnixMs < rec.expiresAtUnixMs {
			rec.expiresAtUnixMs = existing.expiresAtUnixMs
		}
		if rec.expiresAtUnixMs < rec.createdAtUnixMs {
			rec.expiresAtUnixMs = rec.createdAtUnixMs
		}
		a.unlinkApprovalLocked(existing)
	}
	for len(a.approvals) >= a.maxEntries && a.approvalOrder.Len() > 0 {
		oldest := a.approvalOrder.Front()
		if oldest == nil {
			break
		}
		a.unlinkApprovalLocked(oldest.Value.(*approvalRecord))
	}
	rec.elem = a.approvalOrder.PushBack(rec)
	a.approvals[rec.reply.ApprovalID] = rec
	if rec.reply.SessionID != "" {
		a.sessReqIndex[sessionRequestKey{sessionID: rec.reply.SessionID, requestID: rec.reply.RequestID}] = rec.reply.ApprovalID
	}
	a.reqOnlyIndex[rec.reply.RequestID] = rec.reply.ApprovalID
}

func (a *Adapter) consumeApprovalByVendor(ocSessionID, requestID string) (*approvalRecord, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()

	var approvalID string
	if ocSessionID != "" {
		approvalID = a.sessReqIndex[sessionRequestKey{sessionID: ocSessionID, requestID: requestID}]
	}
	if approvalID == "" {
		if candidate, ok := a.reqOnlyIndex[requestID]; ok {
			if rec, exists := a.approvals[candidate]; exists && (ocSessionID == "" || rec.reply.SessionID == "" || rec.reply.SessionID == ocSessionID) {
				approvalID = candidate
			}
		}
	}
	if approvalID == "" {
		return nil, false
	}
	rec, ok := a.approvals[approvalID]
	if !ok {
		return nil, false
	}
	a.unlinkApprovalLocked(rec)
	return rec, true
}

func (a *Adapter) removeApprovalLocked(approvalID string) {
	if rec, ok := a.approvals[approvalID]; ok {
		a.unlinkApprovalLocked(rec)
	}
}

func (a *Adapter) unlinkApprovalLocked(rec *approvalRecord) {
	if rec.elem != nil {
		a.approvalOrder.Remove(rec.elem)
		rec.elem = nil
	}
	delete(a.approvals, rec.reply.ApprovalID)
	if rec.reply.SessionID != "" {
		key := sessionRequestKey{sessionID: rec.reply.SessionID, requestID: rec.reply.RequestID}
		if a.sessReqIndex[key] == rec.reply.ApprovalID {
			delete(a.sessReqIndex, key)
		}
	}
	if a.reqOnlyIndex[rec.reply.RequestID] == rec.reply.ApprovalID {
		delete(a.reqOnlyIndex, rec.reply.RequestID)
	}
}

func (a *Adapter) bindSessionLocked(canonicalID, openCodeID string) {
	if prevOC, ok := a.canonicalToOC[canonicalID]; ok && prevOC != openCodeID {
		if oldB, exists := a.ocToCanonical[prevOC]; exists {
			a.bindingOrder.Remove(oldB.elem)
			delete(a.ocToCanonical, prevOC)
		}
	}
	if existing, ok := a.ocToCanonical[openCodeID]; ok {
		delete(a.canonicalToOC, existing.canonicalID)
		existing.canonicalID = canonicalID
		a.bindingOrder.MoveToBack(existing.elem)
		a.canonicalToOC[canonicalID] = openCodeID
		return
	}
	for len(a.ocToCanonical) >= a.maxEntries && a.bindingOrder.Len() > 0 {
		oldest := a.bindingOrder.Front()
		if oldest == nil {
			break
		}
		b := oldest.Value.(*sessionBinding)
		a.bindingOrder.Remove(oldest)
		delete(a.ocToCanonical, b.openCodeID)
		if a.canonicalToOC[b.canonicalID] == b.openCodeID {
			delete(a.canonicalToOC, b.canonicalID)
		}
	}
	b := &sessionBinding{canonicalID: canonicalID, openCodeID: openCodeID}
	b.elem = a.bindingOrder.PushBack(b)
	a.ocToCanonical[openCodeID] = b
	a.canonicalToOC[canonicalID] = openCodeID
}

func (a *Adapter) resolveCanonicalSessionID(openCodeSessionID string) (string, error) {
	oid := strings.TrimSpace(openCodeSessionID)
	if oid == "" {
		if a.defaultSessionID != "" {
			return a.defaultSessionID, nil
		}
		return "", errors.New("missing sessionID")
	}
	if err := validatePathSegmentID(oid); err != nil {
		return "", fmt.Errorf("invalid sessionID: %w", err)
	}

	a.mu.Lock()
	defer a.mu.Unlock()
	if b, ok := a.ocToCanonical[oid]; ok {
		a.bindingOrder.MoveToBack(b.elem)
		return b.canonicalID, nil
	}
	if a.defaultSessionID != "" {
		return a.defaultSessionID, nil
	}
	// Derive an opaque deterministic canonical session identifier so raw
	// OpenCode sessionIDs never leak outside the adapter boundary (N7).
	derived := deriveSessionID(oid)
	a.bindSessionLocked(derived, oid)
	return derived, nil
}

func (a *Adapter) recordSessionMeta(sessionID string, meta sessionMeta) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if existing, ok := a.metaBySession[sessionID]; ok {
		a.metaOrder.Remove(existing.elem)
		delete(a.metaBySession, sessionID)
	}
	for len(a.metaBySession) >= a.maxEntries && a.metaOrder.Len() > 0 {
		oldest := a.metaOrder.Front()
		if oldest == nil {
			break
		}
		id := oldest.Value.(string)
		a.metaOrder.Remove(oldest)
		delete(a.metaBySession, id)
	}
	cp := meta
	cp.elem = a.metaOrder.PushBack(sessionID)
	a.metaBySession[sessionID] = &cp
}

func (a *Adapter) lookupSessionMeta(sessionID string) sessionMeta {
	a.mu.RLock()
	defer a.mu.RUnlock()
	if m, ok := a.metaBySession[sessionID]; ok {
		out := *m
		out.elem = nil
		if out.workspaceID == "" {
			out.workspaceID = a.defaultWorkspaceID
		}
		if out.nodeID == "" {
			out.nodeID = a.defaultNodeID
		}
		return out
	}
	return sessionMeta{
		workspaceID: a.defaultWorkspaceID,
		nodeID:      a.defaultNodeID,
		source:      a.defaultSource,
		approvalTTL: a.approvalTTL,
	}
}

func (a *Adapter) clearSessionState(sessionID string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if m, ok := a.metaBySession[sessionID]; ok {
		a.metaOrder.Remove(m.elem)
		delete(a.metaBySession, sessionID)
	}
	if oid, ok := a.canonicalToOC[sessionID]; ok {
		delete(a.canonicalToOC, sessionID)
		if b, exists := a.ocToCanonical[oid]; exists {
			a.bindingOrder.Remove(b.elem)
			delete(a.ocToCanonical, oid)
		}
	}
	if s, ok := a.seqBySession[sessionID]; ok {
		a.seqOrder.Remove(s.elem)
		delete(a.seqBySession, sessionID)
	}
	for id, rec := range a.approvals {
		if rec.canonicalSessionID == sessionID {
			a.removeApprovalLocked(id)
		}
	}
}

func (a *Adapter) nextSeq(sessionID string) (int64, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if entry, ok := a.seqBySession[sessionID]; ok {
		if entry.seq == math.MaxInt64 {
			return 0, agent.ErrSequenceOverflow
		}
		entry.seq++
		a.seqOrder.MoveToBack(entry.elem)
		return entry.seq, nil
	}
	for len(a.seqBySession) >= a.maxEntries && a.seqOrder.Len() > 0 {
		oldest := a.seqOrder.Front()
		if oldest == nil {
			break
		}
		ev := oldest.Value.(*seqEntry)
		a.seqOrder.Remove(oldest)
		delete(a.seqBySession, ev.canonicalID)
	}
	entry := &seqEntry{canonicalID: sessionID, seq: 1}
	entry.elem = a.seqOrder.PushBack(entry)
	a.seqBySession[sessionID] = entry
	return 1, nil
}

func (a *Adapter) matchRiskRule(toolName string) agent.ManifestRiskRule {
	low := strings.ToLower(strings.TrimSpace(toolName))
	var wildcard *agent.ManifestRiskRule
	for i := range a.manifest.DefaultRiskRules {
		r := a.manifest.DefaultRiskRules[i]
		pat := strings.ToLower(strings.TrimSpace(r.ToolPattern))
		if pat == low {
			return r
		}
		if pat == "*" && wildcard == nil {
			cp := r
			wildcard = &cp
		}
	}
	if wildcard != nil {
		return *wildcard
	}
	return agent.ManifestRiskRule{
		RuleID:      "opencode.default",
		ToolPattern: "*",
		ActionKind:  "other",
		RiskLevel:   proto.RiskMedium,
		PolicyTier:  proto.PolicyTierBAsk,
	}
}

func (a *Adapter) generatePassword() (string, error) {
	buf := make([]byte, ServerPasswordBytes)
	if _, err := io.ReadFull(a.randReader, buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

func (a *Adapter) newEventID() string {
	n := a.eventCounter.Add(1)
	var buf [8]byte
	if _, err := io.ReadFull(a.randReader, buf[:]); err == nil {
		return fmt.Sprintf("evt-%s-%d", hex.EncodeToString(buf[:]), n)
	}
	return fmt.Sprintf("evt-%d-%d", a.now().UnixNano(), n)
}

// --- Pure helpers ---

func deriveApprovalID(ocSessionID, requestID string) string {
	h := sha256.New()
	h.Write([]byte("airtty:opencode:approval:v1\x00"))
	h.Write([]byte(ocSessionID))
	h.Write([]byte{0})
	h.Write([]byte(requestID))
	sum := h.Sum(nil)
	return "apr-" + hex.EncodeToString(sum[:12])
}

func deriveSessionID(ocSessionID string) string {
	h := sha256.New()
	h.Write([]byte("airtty:opencode:session:v1\x00"))
	h.Write([]byte(ocSessionID))
	sum := h.Sum(nil)
	return "sess-" + hex.EncodeToString(sum[:12])
}

func extractCommandPreview(meta map[string]any, patterns []string, title string) string {
	for _, key := range []string{"command", "cmd", "url", "pattern", "description"} {
		if s := stringField(meta, key); s != "" {
			return s
		}
	}
	var nonEmpty []string
	for _, p := range patterns {
		if s := strings.TrimSpace(p); s != "" {
			nonEmpty = append(nonEmpty, s)
		}
	}
	if len(nonEmpty) > 0 {
		return strings.Join(nonEmpty, " | ")
	}
	return strings.TrimSpace(title)
}

func extractTargetPath(toolName string, meta map[string]any, patterns []string) string {
	for _, key := range []string{"filepath", "filePath", "file_path", "path", "file", "dir", "directory", "target"} {
		if s := stringField(meta, key); s != "" {
			return s
		}
	}
	switch toolName {
	case "read", "edit", "write", "patch", "list", "glob", "external_directory":
		for _, p := range patterns {
			if s := strings.TrimSpace(p); s != "" {
				return s
			}
		}
	}
	return ""
}

func extractErrorSummary(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	switch trimmed[0] {
	case '"':
		var s string
		if err := json.Unmarshal(trimmed, &s); err == nil {
			return proto.RedactPreview(s, proto.DefaultMaxSummaryRunes)
		}
	case '{':
		var obj struct {
			Name    string `json:"name"`
			Message string `json:"message"`
			Data    *struct {
				Message string `json:"message"`
			} `json:"data"`
		}
		if err := json.Unmarshal(trimmed, &obj); err == nil {
			var msg string
			if obj.Data != nil {
				msg = strings.TrimSpace(obj.Data.Message)
			}
			msg = firstNonEmpty(msg, obj.Message)
			name := strings.TrimSpace(obj.Name)
			switch {
			case name != "" && msg != "":
				return proto.RedactPreview(name+": "+msg, proto.DefaultMaxSummaryRunes)
			case msg != "":
				return proto.RedactPreview(msg, proto.DefaultMaxSummaryRunes)
			case name != "":
				return proto.RedactPreview(name, proto.DefaultMaxSummaryRunes)
			}
		}
	}
	return ""
}

func hasJSONValue(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("null"))
}

func stringField(m map[string]any, key string) string {
	if len(m) == 0 {
		return ""
	}
	v, ok := m[key]
	if !ok {
		return ""
	}
	s, ok := v.(string)
	if !ok {
		return ""
	}
	return strings.TrimSpace(s)
}

func parseFlexibleTimestampMs(raw json.RawMessage) int64 {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return 0
	}
	var num int64
	if err := json.Unmarshal(trimmed, &num); err == nil && num > 0 {
		return normalizeUnixMs(num)
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err == nil && strings.TrimSpace(s) != "" {
		if t, parseErr := time.Parse(time.RFC3339Nano, strings.TrimSpace(s)); parseErr == nil {
			if ms := t.UnixMilli(); ms > 0 {
				return ms
			}
		}
	}
	return 0
}

func normalizeUnixMs(v int64) int64 {
	if v <= 0 {
		return 0
	}
	// Treat 10-digit unix timestamps (< 1e11) as seconds.
	if v < 100_000_000_000 {
		return v * 1000
	}
	return v
}

func chooseTimestampMs(nowMs, candidateMs int64) int64 {
	if candidateMs > 0 {
		return candidateMs
	}
	return nowMs
}

func validateListenPort(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("listen port must not be empty")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return "", fmt.Errorf("invalid listen port %q: digits only required", raw)
		}
	}
	n, err := strconv.Atoi(s)
	if err != nil || n < 0 || n > 65535 {
		return "", fmt.Errorf("invalid listen port %q: must be in 0..65535", raw)
	}
	return strconv.Itoa(n), nil
}

func validateBasicAuthUsername(u string) error {
	if strings.ContainsRune(u, ':') {
		return errors.New("basic auth username must not contain ':'")
	}
	if containsControlChar(u) {
		return errors.New("basic auth username must not contain control characters")
	}
	return nil
}

func validateBasicAuthPassword(p string) error {
	if containsControlChar(p) {
		return errors.New("basic auth password must not contain control characters")
	}
	return nil
}

func (a *Adapter) evaluatePermissionRisk(
	workspaceID string,
	toolName string,
	meta map[string]any,
	patterns []string,
	rawTarget string,
	workspaceRoot string,
	rule agent.ManifestRiskRule,
) (proto.RiskLevel, proto.PolicyTier, string) {
	pe := a.policy
	if pe == nil {
		pe = agent.NewPolicyEngine()
	}

	rawCmd := firstNonEmpty(stringField(meta, "command"), stringField(meta, "cmd"))
	isShell := isShellToolName(toolName)
	if rawCmd == "" && isShell {
		for _, p := range patterns {
			if s := strings.TrimSpace(p); s != "" {
				rawCmd = s
				break
			}
		}
	}

	// Evaluate raw unredacted inputs so hardcoded PolicyEngine Tier C rules and
	// secret-path read protections always take precedence over manifest defaults.
	best := pe.EvaluateForWorkspace(workspaceID, toolName, rawCmd, rawTarget, workspaceRoot, nil)

	// When multiple patterns are present, evaluate every pattern and keep the
	// strictest verdict so a dangerous command/path cannot hide behind a safe first entry.
	for _, p := range patterns {
		s := strings.TrimSpace(p)
		if s == "" {
			continue
		}
		var cand agent.PolicyVerdict
		if isShell {
			if s == rawCmd {
				continue
			}
			cand = pe.EvaluateForWorkspace(workspaceID, toolName, s, rawTarget, workspaceRoot, nil)
		} else {
			if s == rawTarget {
				continue
			}
			cand = pe.EvaluateForWorkspace(workspaceID, toolName, rawCmd, s, workspaceRoot, nil)
		}
		if isStricterVerdict(cand, best) {
			best = cand
		}
	}

	risk := best.RiskLevel
	tier := best.Tier
	ruleID := best.RuleID

	// Merge manifest default rule only to elevate risk/tier (preserving
	// opencode.external_directory / opencode.doom_loop Tier C without ever
	// downgrading PolicyEngine Tier C or secret-path read Tier B).
	switch {
	case policyTierRank(rule.PolicyTier) > policyTierRank(tier):
		tier = rule.PolicyTier
		ruleID = rule.RuleID
		if rule.RiskLevel.Rank() > risk.Rank() {
			risk = rule.RiskLevel
		}
	case policyTierRank(rule.PolicyTier) == policyTierRank(tier):
		if rule.RiskLevel.Rank() > risk.Rank() {
			risk = rule.RiskLevel
			if tier != proto.PolicyTierCEscalate {
				ruleID = rule.RuleID
			}
		}
		if ruleID == "" {
			ruleID = rule.RuleID
		}
	default:
		if rule.RiskLevel.Rank() > risk.Rank() {
			risk = rule.RiskLevel
		}
	}

	if !risk.Valid() {
		risk = proto.RiskMedium
	}
	if !tier.Valid() {
		tier = proto.PolicyTierBAsk
	}
	if ruleID == "" {
		ruleID = rule.RuleID
	}
	return risk, tier, ruleID
}

func isStricterVerdict(cand, cur agent.PolicyVerdict) bool {
	cr, br := policyTierRank(cand.Tier), policyTierRank(cur.Tier)
	if cr != br {
		return cr > br
	}
	return cand.RiskLevel.Rank() > cur.RiskLevel.Rank()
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
		return 0
	}
}

func stricterPolicyTier(a, b proto.PolicyTier) proto.PolicyTier {
	if policyTierRank(b) > policyTierRank(a) {
		return b
	}
	return a
}

func stricterExpiryMs(a, b int64) int64 {
	switch {
	case a > 0 && b > 0:
		if b < a {
			return b
		}
		return a
	case a > 0:
		return a
	case b > 0:
		return b
	default:
		return 0
	}
}

func isShellToolName(toolName string) bool {
	switch strings.ToLower(strings.TrimSpace(toolName)) {
	case "bash", "sh", "zsh", "shell", "run_command", "execute_command", "exec", "terminal", "command", "run_shell_command":
		return true
	default:
		return false
	}
}

func validatePathSegmentID(id string) error {
	trimmed := strings.TrimSpace(id)
	if trimmed == "" || trimmed != id {
		if trimmed == "" {
			return errors.New("identifier is required")
		}
		return errors.New("identifier must not have leading or trailing whitespace")
	}
	if id == "." || id == ".." {
		return fmt.Errorf("identifier %q is not permitted", id)
	}
	for _, seg := range strings.FieldsFunc(id, func(r rune) bool { return r == '/' || r == '\\' }) {
		if seg == "." || seg == ".." {
			return fmt.Errorf("identifier contains traversal segment %q", seg)
		}
	}
	if containsControlChar(id) {
		return errors.New("identifier must not contain control characters")
	}
	if len(id) > 512 {
		return errors.New("identifier exceeds maximum length")
	}
	return nil
}

func containsControlChar(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func isProxyEnvVar(name string) bool {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY":
		return true
	default:
		return false
	}
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
