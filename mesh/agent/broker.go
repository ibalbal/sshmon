package agent

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/proto"
)

const (
	defaultBrokerApprovalTimeout = 5 * time.Minute
	defaultBrokerMaxTimeout      = 10 * time.Minute
	defaultBrokerMaxEventDedup   = 4096
	defaultBrokerMaxResolved     = 2048
	defaultBrokerMaxBodyBytes    = 256 * 1024
	defaultBrokerSubBuffer       = 64
)

// Sentinel errors returned by Broker approval lifecycle methods.
var (
	ErrApprovalNotFound        = errors.New("approval not found")
	ErrApprovalAlreadyResolved = errors.New("approval already resolved")
	ErrApprovalExpired         = errors.New("approval expired")
	ErrApprovalDuplicateID     = errors.New("approval id already exists")
	ErrInvalidRequest          = errors.New("invalid request")
)

// BrokerConfig configures a loopback Approval & Event Broker.
type BrokerConfig struct {
	AuthToken              string
	Policy                 *PolicyEngine
	DefaultNodeID          string
	DefaultApprovalTimeout time.Duration
	MaxApprovalTimeout     time.Duration
	MaxEventDedup          int
	MaxResolvedHistory     int
	MaxRequestBodyBytes    int64
	SubscriberBuffer       int
	Now                    func() time.Time
}

// EventIngestResponse is returned by POST /v1/events.
type EventIngestResponse struct {
	Accepted  bool   `json:"accepted"`
	Duplicate bool   `json:"duplicate"`
	EventID   string `json:"eventId"`
}

// ApprovalWaitRequest is accepted by POST /v1/approvals/wait.
type ApprovalWaitRequest struct {
	ApprovalID     string                `json:"approvalId,omitempty"`
	SessionID      string                `json:"sessionId"`
	WorkspaceID    string                `json:"workspaceId,omitempty"`
	WorkspaceRoot  string                `json:"workspaceRoot,omitempty"`
	NodeID         string                `json:"nodeId,omitempty"`
	AgentKind      proto.AgentKind       `json:"agentKind"`
	Source         proto.IntegrationTier `json:"source,omitempty"`
	ToolName       string                `json:"toolName"`
	ActionKind     string                `json:"actionKind,omitempty"`
	Command        string                `json:"command,omitempty"`
	TargetPath     string                `json:"targetPath,omitempty"`
	TimeoutSec     int                   `json:"timeoutSec,omitempty"`
	TimeoutMs      int64                 `json:"timeoutMs,omitempty"`
	WorkspaceRules *WorkspacePolicyRules `json:"workspaceRules,omitempty"`
}

// ApprovalWaitResponse is returned by POST /v1/approvals/wait once resolved,
// auto-approved, or expired (fail-closed).
type ApprovalWaitResponse struct {
	Envelope proto.ApprovalEnvelope `json:"envelope"`
	Decision proto.ApprovalDecision `json:"decision"`
	Verdict  PolicyVerdict          `json:"verdict"`
}

// PendingApprovalsResponse is returned by GET /v1/approvals/pending.
type PendingApprovalsResponse struct {
	Approvals []proto.ApprovalEnvelope `json:"approvals"`
}

// BrokerStats summarizes approval counts and non-blocking fanout drops.
type BrokerStats struct {
	Pending            int    `json:"pending"`
	AutoApproved       uint64 `json:"autoApproved"`
	Approved           uint64 `json:"approved"`
	Denied             uint64 `json:"denied"`
	Expired            uint64 `json:"expired"`
	DroppedEventsTotal uint64 `json:"droppedEventsTotal"`
}

type sessionSeqKey struct {
	sessionID string
	seq       int64
}

type pendingApproval struct {
	envelope   proto.ApprovalEnvelope
	verdict    PolicyVerdict
	source     proto.IntegrationTier
	rawCommand string
	done       chan struct{}
	decision   proto.ApprovalDecision
	resolved   bool
}

// Subscription receives canonical AgentEvents from a Broker without ever
// stalling the broker when the consumer lags behind.
type Subscription struct {
	id      uint64
	broker  *Broker
	ch      chan proto.AgentEvent
	dropped atomic.Uint64
	once    sync.Once
}

// Events returns the read-only event channel closed upon Close().
func (s *Subscription) Events() <-chan proto.AgentEvent {
	return s.ch
}

// Dropped returns the number of events dropped due to a full subscriber buffer.
func (s *Subscription) Dropped() uint64 {
	return s.dropped.Load()
}

// Close unsubscribes from the Broker and closes Events() idempotently.
func (s *Subscription) Close() {
	s.once.Do(func() {
		s.broker.removeSubscriber(s.id)
	})
}

// Broker is a thread-safe loopback approval & event broker implementing http.Handler.
// Lock hierarchy: mu -> subMu (never reverse). subMu only performs non-blocking channel ops.
type Broker struct {
	authToken          []byte
	policy             *PolicyEngine
	defaultNodeID      string
	defaultTimeout     time.Duration
	maxTimeout         time.Duration
	maxEventDedup      int
	maxResolvedHistory int
	maxBodyBytes       int64
	subscriberBuffer   int
	now                func() time.Time
	mux                *http.ServeMux

	mu            sync.Mutex
	pending       map[string]*pendingApproval
	resolved      map[string]proto.ApprovalStatus
	resolvedOrder []string
	eventIDSet    map[string]struct{}
	eventIDOrder  []string
	seqSet        map[sessionSeqKey]struct{}
	seqOrder      []sessionSeqKey
	sessionSeq    map[string]int64
	autoApproved  uint64
	approved      uint64
	denied        uint64
	expired       uint64
	idCounter     atomic.Uint64

	subMu        sync.RWMutex
	nextSubID    uint64
	subscribers  map[uint64]*Subscription
	totalDropped atomic.Uint64
}

// NewBroker constructs a Broker with safe defaults for omitted config values.
func NewBroker(cfg BrokerConfig) *Broker {
	pol := cfg.Policy
	if pol == nil {
		pol = NewPolicyEngine()
	}
	defTO := cfg.DefaultApprovalTimeout
	if defTO <= 0 {
		defTO = defaultBrokerApprovalTimeout
	}
	maxTO := cfg.MaxApprovalTimeout
	if maxTO <= 0 {
		maxTO = defaultBrokerMaxTimeout
	}
	if defTO > maxTO {
		maxTO = defTO
	}
	maxDedup := cfg.MaxEventDedup
	if maxDedup <= 0 {
		maxDedup = defaultBrokerMaxEventDedup
	}
	maxRes := cfg.MaxResolvedHistory
	if maxRes <= 0 {
		maxRes = defaultBrokerMaxResolved
	}
	maxBody := cfg.MaxRequestBodyBytes
	if maxBody <= 0 {
		maxBody = defaultBrokerMaxBodyBytes
	}
	subBuf := cfg.SubscriberBuffer
	if subBuf <= 0 {
		subBuf = defaultBrokerSubBuffer
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	b := &Broker{
		authToken:          []byte(cfg.AuthToken),
		policy:             pol,
		defaultNodeID:      strings.TrimSpace(cfg.DefaultNodeID),
		defaultTimeout:     defTO,
		maxTimeout:         maxTO,
		maxEventDedup:      maxDedup,
		maxResolvedHistory: maxRes,
		maxBodyBytes:       maxBody,
		subscriberBuffer:   subBuf,
		now:                nowFn,
		pending:            make(map[string]*pendingApproval),
		resolved:           make(map[string]proto.ApprovalStatus),
		eventIDSet:         make(map[string]struct{}),
		seqSet:             make(map[sessionSeqKey]struct{}),
		sessionSeq:         make(map[string]int64),
		subscribers:        make(map[uint64]*Subscription),
	}

	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/events", b.handlePostEvent)
	mux.HandleFunc("POST /v1/approvals/wait", b.handleWaitApproval)
	mux.HandleFunc("POST /v1/approvals/{id}/resolve", b.handleResolveApproval)
	mux.HandleFunc("GET /v1/approvals/pending", b.handleListPending)
	b.mux = mux
	return b
}

// Handler returns the http.Handler wrapped with loopback and Bearer token guards.
func (b *Broker) Handler() http.Handler {
	return b
}

// ServeHTTP enforces loopback RemoteAddr and constant-time Bearer token auth
// before routing to broker endpoints.
func (b *Broker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !isLoopbackRemoteAddr(r.RemoteAddr) {
		writeJSONError(w, http.StatusForbidden, "forbidden: loopback client required")
		return
	}
	if !b.authorizeBearer(r.Header.Get("Authorization")) {
		w.Header().Set("WWW-Authenticate", `Bearer realm="airtty-broker"`)
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	b.mux.ServeHTTP(w, r)
}

// Policy returns the underlying PolicyEngine used by the Broker.
func (b *Broker) Policy() *PolicyEngine {
	return b.policy
}

// Subscribe registers a non-blocking event subscriber. If bufferSize <= 0, the
// broker's configured SubscriberBuffer is used.
func (b *Broker) Subscribe(bufferSize int) *Subscription {
	if bufferSize <= 0 {
		bufferSize = b.subscriberBuffer
	}
	b.subMu.Lock()
	defer b.subMu.Unlock()
	b.nextSubID++
	sub := &Subscription{
		id:     b.nextSubID,
		broker: b,
		ch:     make(chan proto.AgentEvent, bufferSize),
	}
	b.subscribers[sub.id] = sub
	return sub
}

func (b *Broker) removeSubscriber(id uint64) {
	b.subMu.Lock()
	sub, ok := b.subscribers[id]
	if ok {
		delete(b.subscribers, id)
		close(sub.ch)
	}
	b.subMu.Unlock()
}

func (b *Broker) publish(ev proto.AgentEvent) {
	b.subMu.RLock()
	for _, sub := range b.subscribers {
		select {
		case sub.ch <- cloneAgentEvent(ev):
		default:
			sub.dropped.Add(1)
			b.totalDropped.Add(1)
		}
	}
	b.subMu.RUnlock()
}

// Stats returns a point-in-time snapshot of broker counters.
func (b *Broker) Stats() BrokerStats {
	b.mu.Lock()
	defer b.mu.Unlock()
	return BrokerStats{
		Pending:            len(b.pending),
		AutoApproved:       b.autoApproved,
		Approved:           b.approved,
		Denied:             b.denied,
		Expired:            b.expired,
		DroppedEventsTotal: b.totalDropped.Load(),
	}
}

// IngestEvent validates, redacts summary text, deduplicates on both eventId and
// (sessionId, seq) when seq > 0, and fans out novel events to subscribers.
func (b *Broker) IngestEvent(ev proto.AgentEvent) (bool, error) {
	if ev.NodeID == "" && b.defaultNodeID != "" {
		ev.NodeID = b.defaultNodeID
	}
	if err := ev.Validate(); err != nil {
		return false, fmt.Errorf("%w: %v", ErrInvalidRequest, err)
	}
	ev.SummaryRedacted = proto.RedactPreview(ev.SummaryRedacted, proto.DefaultMaxSummaryRunes)
	if ev.Approval != nil {
		cp := *ev.Approval
		cp.CommandPreviewRedacted = proto.RedactPreview(cp.CommandPreviewRedacted, proto.DefaultMaxPreviewRunes)
		ev.Approval = &cp
	}

	b.mu.Lock()
	defer b.mu.Unlock()

	if _, dup := b.eventIDSet[ev.EventID]; dup {
		return true, nil
	}
	if ev.Seq > 0 {
		sk := sessionSeqKey{sessionID: ev.SessionID, seq: ev.Seq}
		if _, dup := b.seqSet[sk]; dup {
			return true, nil
		}
		b.recordSeqDedupLocked(sk)
		if ev.Seq > b.sessionSeq[ev.SessionID] {
			b.sessionSeq[ev.SessionID] = ev.Seq
		}
	}
	b.recordEventIDDedupLocked(ev.EventID)
	b.publish(ev)
	return false, nil
}

// WaitApproval evaluates PolicyEngine against req. Tier A auto-approved requests
// immediately emit approval.requested and approval.resolved audit events and
// return without blocking. Tier B/C requests block until Resolve, ctx cancel,
// or timeout (always failing closed with timeout_deny).
func (b *Broker) WaitApproval(ctx context.Context, req ApprovalWaitRequest) (ApprovalWaitResponse, error) {
	sessionID := strings.TrimSpace(req.SessionID)
	toolName := strings.TrimSpace(req.ToolName)
	if sessionID == "" {
		return ApprovalWaitResponse{}, fmt.Errorf("%w: sessionId is required", ErrInvalidRequest)
	}
	if toolName == "" {
		return ApprovalWaitResponse{}, fmt.Errorf("%w: toolName is required", ErrInvalidRequest)
	}
	if !req.AgentKind.Valid() || req.AgentKind == proto.AgentKindNone {
		return ApprovalWaitResponse{}, fmt.Errorf("%w: valid agentKind is required", ErrInvalidRequest)
	}
	src := req.Source
	if src == "" {
		src = proto.IntegrationAdapterL1
	}
	if !src.Valid() {
		return ApprovalWaitResponse{}, fmt.Errorf("%w: invalid source %q", ErrInvalidRequest, src)
	}
	nodeID := strings.TrimSpace(req.NodeID)
	if nodeID == "" {
		nodeID = b.defaultNodeID
	}
	approvalID := strings.TrimSpace(req.ApprovalID)
	if approvalID == "" {
		approvalID = b.newID("apr")
	}
	timeout := b.resolveTimeout(req.TimeoutSec, req.TimeoutMs)

	verdict := b.policy.EvaluateForWorkspace(
		req.WorkspaceID,
		toolName,
		req.Command,
		req.TargetPath,
		req.WorkspaceRoot,
		req.WorkspaceRules,
	)

	nowMs := b.now().UnixMilli()
	env := proto.ApprovalEnvelope{
		ApprovalID:             approvalID,
		SessionID:              sessionID,
		WorkspaceID:            strings.TrimSpace(req.WorkspaceID),
		NodeID:                 nodeID,
		AgentKind:              req.AgentKind,
		ToolName:               toolName,
		ActionKind:             strings.TrimSpace(req.ActionKind),
		CommandPreviewRedacted: proto.RedactPreview(req.Command, proto.DefaultMaxPreviewRunes),
		TargetPath:             proto.RedactPreview(req.TargetPath, proto.DefaultMaxPreviewRunes),
		RiskLevel:              verdict.RiskLevel,
		PolicyTier:             verdict.Tier,
		PolicyRuleID:           verdict.RuleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        nowMs,
		ExpiresAtUnixMs:        nowMs + timeout.Milliseconds(),
	}
	if err := env.Validate(); err != nil {
		return ApprovalWaitResponse{}, fmt.Errorf("%w: %v", ErrInvalidRequest, err)
	}

	b.mu.Lock()
	if _, exists := b.pending[approvalID]; exists {
		b.mu.Unlock()
		return ApprovalWaitResponse{}, ErrApprovalDuplicateID
	}
	if _, exists := b.resolved[approvalID]; exists {
		b.mu.Unlock()
		return ApprovalWaitResponse{}, ErrApprovalDuplicateID
	}

	// Emit canonical approval.requested audit event.
	reqEv := b.buildApprovalEventLocked(proto.EventApprovalRequested, src, proto.TurnStateWaitingApproval, env, nowMs,
		fmt.Sprintf("%s %s", env.ToolName, env.CommandPreviewRedacted))
	b.publish(reqEv)

	// Fast path: Tier A / workspace-rule auto-approval (no blocking).
	if verdict.AllowAuto {
		resolvedEnv := env
		resolvedEnv.Status = proto.ApprovalAutoApproved
		resolvedEnv.DecisionSource = proto.DecisionAutoPolicy
		decision := proto.ApprovalDecision{
			ApprovalID:      approvalID,
			Allow:           true,
			Scope:           proto.ApprovalScopeOnce,
			Reason:          verdict.Reason,
			Source:          proto.DecisionAutoPolicy,
			DecidedAtUnixMs: nowMs,
		}
		b.recordResolvedLocked(approvalID, proto.ApprovalAutoApproved)
		b.autoApproved++
		resEv := b.buildApprovalEventLocked(proto.EventApprovalResolved, src, proto.TurnStateToolRunning, resolvedEnv, nowMs,
			fmt.Sprintf("auto-approved (%s)", verdict.RuleID))
		b.publish(resEv)
		b.mu.Unlock()
		return ApprovalWaitResponse{
			Envelope: resolvedEnv,
			Decision: decision,
			Verdict:  verdict,
		}, nil
	}

	// Blocking path: Tier B or Tier C requires explicit resolution.
	entry := &pendingApproval{
		envelope:   env,
		verdict:    verdict,
		source:     src,
		rawCommand: strings.TrimSpace(req.Command),
		done:       make(chan struct{}),
	}
	b.pending[approvalID] = entry
	b.mu.Unlock()

	timer := time.NewTimer(timeout)
	defer timer.Stop()

	select {
	case <-entry.done:
		b.mu.Lock()
		finalEnv := entry.envelope
		finalDec := entry.decision
		b.mu.Unlock()
		return ApprovalWaitResponse{
			Envelope: finalEnv,
			Decision: finalDec,
			Verdict:  verdict,
		}, nil
	case <-timer.C:
		finalEnv, finalDec := b.expirePending(entry, "approval timed out (fail-closed)")
		return ApprovalWaitResponse{
			Envelope: finalEnv,
			Decision: finalDec,
			Verdict:  verdict,
		}, nil
	case <-ctx.Done():
		finalEnv, finalDec := b.expirePending(entry, "approval waiter cancelled (fail-closed)")
		return ApprovalWaitResponse{
			Envelope: finalEnv,
			Decision: finalDec,
			Verdict:  verdict,
		}, nil
	}
}

// Resolve atomically settles a pending approval with single-winner semantics.
// Duplicate resolutions return ErrApprovalAlreadyResolved (HTTP 409) and expired
// approvals return ErrApprovalExpired (HTTP 410).
func (b *Broker) Resolve(decision proto.ApprovalDecision) (proto.ApprovalEnvelope, error) {
	if decision.DecidedAtUnixMs == 0 {
		decision.DecidedAtUnixMs = b.now().UnixMilli()
	}
	if decision.Scope == "" {
		decision.Scope = proto.ApprovalScopeOnce
	}
	if err := decision.Validate(); err != nil {
		return proto.ApprovalEnvelope{}, fmt.Errorf("%w: %v", ErrInvalidRequest, err)
	}

	b.mu.Lock()
	defer b.mu.Unlock()

	entry, ok := b.pending[decision.ApprovalID]
	if !ok {
		if prevStatus, existed := b.resolved[decision.ApprovalID]; existed {
			if prevStatus == proto.ApprovalExpired {
				return proto.ApprovalEnvelope{}, ErrApprovalExpired
			}
			return proto.ApprovalEnvelope{}, ErrApprovalAlreadyResolved
		}
		return proto.ApprovalEnvelope{}, ErrApprovalNotFound
	}

	nowMs := b.now().UnixMilli()
	if nowMs >= entry.envelope.ExpiresAtUnixMs {
		b.finishExpiredLocked(entry, nowMs, "approval expired before decision (fail-closed)")
		return proto.ApprovalEnvelope{}, ErrApprovalExpired
	}

	status := proto.ApprovalDenied
	nextTurn := proto.TurnStateThinking
	summary := "denied"
	if decision.Allow {
		status = proto.ApprovalApproved
		nextTurn = proto.TurnStateToolRunning
		summary = "approved"
		b.approved++
	} else {
		b.denied++
	}

	entry.envelope.Status = status
	entry.envelope.DecisionSource = decision.Source
	entry.envelope.DecisionSignature = decision.Signature
	entry.decision = decision
	entry.resolved = true
	delete(b.pending, decision.ApprovalID)
	b.recordResolvedLocked(decision.ApprovalID, status)

	// Record scoped in-memory workspace grant only for Tier B approvals (never Tier C).
	if decision.Allow &&
		decision.EffectiveScope() == proto.ApprovalScopeWorkspace &&
		entry.envelope.WorkspaceID != "" &&
		entry.envelope.PolicyTier == proto.PolicyTierBAsk {
		cat := classifyToolCategory(entry.envelope.ToolName, entry.rawCommand)
		cmdPat := ""
		if cat == catShell {
			cmdPat = entry.rawCommand
		}
		b.policy.GrantWorkspaceAllow(entry.envelope.WorkspaceID, entry.envelope.ToolName, cmdPat)
	}

	resEv := b.buildApprovalEventLocked(proto.EventApprovalResolved, entry.source, nextTurn, entry.envelope, nowMs,
		fmt.Sprintf("%s by %s", summary, decision.Source))
	b.publish(resEv)
	close(entry.done)

	return entry.envelope, nil
}

func (b *Broker) expirePending(entry *pendingApproval, reason string) (proto.ApprovalEnvelope, proto.ApprovalDecision) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if entry.resolved {
		// Another goroutine won the single-winner race just before timer/cancel fired.
		return entry.envelope, entry.decision
	}
	nowMs := b.now().UnixMilli()
	b.finishExpiredLocked(entry, nowMs, reason)
	return entry.envelope, entry.decision
}

func (b *Broker) finishExpiredLocked(entry *pendingApproval, nowMs int64, reason string) {
	if entry.resolved {
		return
	}
	dec := proto.ApprovalDecision{
		ApprovalID:      entry.envelope.ApprovalID,
		Allow:           false,
		Scope:           proto.ApprovalScopeOnce,
		Reason:          reason,
		Source:          proto.DecisionTimeoutDeny,
		DecidedAtUnixMs: nowMs,
	}
	entry.envelope.Status = proto.ApprovalExpired
	entry.envelope.DecisionSource = proto.DecisionTimeoutDeny
	entry.decision = dec
	entry.resolved = true
	delete(b.pending, entry.envelope.ApprovalID)
	b.recordResolvedLocked(entry.envelope.ApprovalID, proto.ApprovalExpired)
	b.expired++

	resEv := b.buildApprovalEventLocked(proto.EventApprovalResolved, entry.source, proto.TurnStateThinking, entry.envelope, nowMs, reason)
	b.publish(resEv)
	close(entry.done)
}

// PendingApprovals lists active pending approvals filtered optionally by
// sessionID and workspaceID, sorted by (CreatedAtUnixMs, ApprovalID).
func (b *Broker) PendingApprovals(sessionID, workspaceID string) []proto.ApprovalEnvelope {
	sid := strings.TrimSpace(sessionID)
	wid := strings.TrimSpace(workspaceID)

	b.mu.Lock()
	nowMs := b.now().UnixMilli()
	out := make([]proto.ApprovalEnvelope, 0, len(b.pending))
	for _, entry := range b.pending {
		if nowMs >= entry.envelope.ExpiresAtUnixMs {
			b.finishExpiredLocked(entry, nowMs, "approval expired (fail-closed)")
			continue
		}
		if sid != "" && entry.envelope.SessionID != sid {
			continue
		}
		if wid != "" && entry.envelope.WorkspaceID != wid {
			continue
		}
		out = append(out, entry.envelope)
	}
	b.mu.Unlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAtUnixMs != out[j].CreatedAtUnixMs {
			return out[i].CreatedAtUnixMs < out[j].CreatedAtUnixMs
		}
		return out[i].ApprovalID < out[j].ApprovalID
	})
	return out
}

// --- HTTP handlers ---

func (b *Broker) handlePostEvent(w http.ResponseWriter, r *http.Request) {
	var ev proto.AgentEvent
	if err := b.decodeJSONBody(w, r, &ev); err != nil {
		writeJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	dup, err := b.IngestEvent(ev)
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, EventIngestResponse{
		Accepted:  !dup,
		Duplicate: dup,
		EventID:   ev.EventID,
	})
}

func (b *Broker) handleWaitApproval(w http.ResponseWriter, r *http.Request) {
	var req ApprovalWaitRequest
	if err := b.decodeJSONBody(w, r, &req); err != nil {
		writeJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	resp, err := b.WaitApproval(r.Context(), req)
	if err != nil {
		switch {
		case errors.Is(err, ErrApprovalDuplicateID):
			writeJSONError(w, http.StatusConflict, err.Error())
		default:
			writeJSONError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (b *Broker) handleResolveApproval(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeJSONError(w, http.StatusBadRequest, "approval id is required")
		return
	}
	var dec proto.ApprovalDecision
	if err := b.decodeJSONBody(w, r, &dec); err != nil {
		writeJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	if dec.ApprovalID == "" {
		dec.ApprovalID = id
	} else if dec.ApprovalID != id {
		writeJSONError(w, http.StatusBadRequest, "decision approvalId does not match path id")
		return
	}
	env, err := b.Resolve(dec)
	if err != nil {
		switch {
		case errors.Is(err, ErrApprovalAlreadyResolved):
			writeJSONError(w, http.StatusConflict, err.Error())
		case errors.Is(err, ErrApprovalExpired):
			writeJSONError(w, http.StatusGone, err.Error())
		case errors.Is(err, ErrApprovalNotFound):
			writeJSONError(w, http.StatusNotFound, err.Error())
		default:
			writeJSONError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, env)
}

func (b *Broker) handleListPending(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	list := b.PendingApprovals(q.Get("sessionId"), q.Get("workspaceId"))
	if list == nil {
		list = []proto.ApprovalEnvelope{}
	}
	writeJSON(w, http.StatusOK, PendingApprovalsResponse{Approvals: list})
}

func (b *Broker) decodeJSONBody(w http.ResponseWriter, r *http.Request, dst any) error {
	if r.Body == nil {
		return errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, b.maxBodyBytes)
	defer limited.Close()
	dec := json.NewDecoder(limited)
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("invalid json payload: %w", err)
	}
	// Reject trailing garbage after the first JSON value.
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errors.New("unexpected trailing data in json body")
	}
	return nil
}

// --- Internal helpers ---

func (b *Broker) authorizeBearer(header string) bool {
	if len(b.authToken) == 0 {
		return false
	}
	h := strings.TrimSpace(header)
	const prefix = "bearer "
	if len(h) <= len(prefix) || !strings.EqualFold(h[:len(prefix)], prefix) {
		return false
	}
	provided := []byte(strings.TrimSpace(h[len(prefix):]))
	if len(provided) != len(b.authToken) {
		return false
	}
	return subtle.ConstantTimeCompare(provided, b.authToken) == 1
}

func isLoopbackRemoteAddr(remoteAddr string) bool {
	raw := strings.TrimSpace(remoteAddr)
	if raw == "" {
		return false
	}
	host := raw
	if h, _, err := net.SplitHostPort(raw); err == nil {
		host = h
	}
	host = strings.TrimPrefix(host, "[")
	host = strings.TrimSuffix(host, "]")
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return false
	}
	return addr.Unmap().IsLoopback()
}

func (b *Broker) resolveTimeout(timeoutSec int, timeoutMs int64) time.Duration {
	var d time.Duration
	switch {
	case timeoutMs > 0:
		d = time.Duration(timeoutMs) * time.Millisecond
	case timeoutSec > 0:
		d = time.Duration(timeoutSec) * time.Second
	default:
		d = b.defaultTimeout
	}
	if d > b.maxTimeout {
		return b.maxTimeout
	}
	if d < time.Millisecond {
		return time.Millisecond
	}
	return d
}

func (b *Broker) buildApprovalEventLocked(
	kind proto.AgentEventKind,
	source proto.IntegrationTier,
	turnState proto.TurnState,
	env proto.ApprovalEnvelope,
	nowMs int64,
	summary string,
) proto.AgentEvent {
	b.sessionSeq[env.SessionID]++
	seq := b.sessionSeq[env.SessionID]
	evID := b.newID("evt")
	b.recordEventIDDedupLocked(evID)
	b.recordSeqDedupLocked(sessionSeqKey{sessionID: env.SessionID, seq: seq})
	envCopy := env
	return proto.AgentEvent{
		EventID:          evID,
		SessionID:        env.SessionID,
		WorkspaceID:      env.WorkspaceID,
		NodeID:           env.NodeID,
		Seq:              seq,
		Kind:             kind,
		AgentKind:        env.AgentKind,
		Source:           source,
		TurnState:        turnState,
		SummaryRedacted:  proto.RedactPreview(summary, proto.DefaultMaxSummaryRunes),
		OccurredAtUnixMs: nowMs,
		Approval:         &envCopy,
	}
}

func (b *Broker) recordEventIDDedupLocked(id string) {
	if _, exists := b.eventIDSet[id]; exists {
		return
	}
	if len(b.eventIDOrder) >= b.maxEventDedup {
		evict := b.eventIDOrder[0]
		b.eventIDOrder = b.eventIDOrder[1:]
		delete(b.eventIDSet, evict)
	}
	b.eventIDSet[id] = struct{}{}
	b.eventIDOrder = append(b.eventIDOrder, id)
}

func (b *Broker) recordSeqDedupLocked(k sessionSeqKey) {
	if _, exists := b.seqSet[k]; exists {
		return
	}
	if len(b.seqOrder) >= b.maxEventDedup {
		evict := b.seqOrder[0]
		b.seqOrder = b.seqOrder[1:]
		delete(b.seqSet, evict)
	}
	b.seqSet[k] = struct{}{}
	b.seqOrder = append(b.seqOrder, k)
}

func (b *Broker) recordResolvedLocked(id string, status proto.ApprovalStatus) {
	if _, exists := b.resolved[id]; exists {
		b.resolved[id] = status
		return
	}
	if len(b.resolvedOrder) >= b.maxResolvedHistory {
		evict := b.resolvedOrder[0]
		b.resolvedOrder = b.resolvedOrder[1:]
		delete(b.resolved, evict)
	}
	b.resolved[id] = status
	b.resolvedOrder = append(b.resolvedOrder, id)
}

func (b *Broker) newID(prefix string) string {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err == nil {
		return fmt.Sprintf("%s-%s-%d", prefix, hex.EncodeToString(buf[:]), b.idCounter.Add(1))
	}
	return fmt.Sprintf("%s-%d-%d", prefix, b.now().UnixNano(), b.idCounter.Add(1))
}

func cloneAgentEvent(ev proto.AgentEvent) proto.AgentEvent {
	if ev.Approval != nil {
		cp := *ev.Approval
		ev.Approval = &cp
	}
	return ev
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeJSONError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}
