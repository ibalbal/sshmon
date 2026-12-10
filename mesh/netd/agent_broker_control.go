package netd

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
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

const (
	agentEventRingCapacity   = 512
	agentAuditRingCapacity   = 256
	agentEventSubBuffer      = 512
	defaultAgentListLimit    = 100
	maxAgentControlBodyBytes = 256 * 1024

	envAirTTYHookEndpoint    = "AIRTTY_HOOK_ENDPOINT"
	envAirTTYHookToken       = "AIRTTY_HOOK_TOKEN"
	envAirTTYSessionID       = "AIRTTY_SESSION_ID"
	envAirTTYWorkspaceID     = "AIRTTY_WORKSPACE_ID"
	envAirTTYWorkspaceRoot   = "AIRTTY_WORKSPACE_ROOT"
	envAirTTYProtocolVersion = "AIRTTY_PROTOCOL_VERSION"
)

type agentEventEntry struct {
	streamSeq int64
	event     proto.AgentEvent
}

// agentBrokerRuntime encapsulates the daemon-owned agent.Broker, its split
// Bearer tokens, the loopback-only hook ingest HTTP server, and bounded
// in-memory event & approval audit rings.
type agentBrokerRuntime struct {
	broker       *agent.Broker
	hookToken    string
	resolveToken string
	hookMux      *http.ServeMux

	hookMu        sync.Mutex
	hookLn        net.Listener
	hookSrv       *http.Server
	hookCancel    context.CancelFunc
	hookServeDone chan struct{}
	hookEndpoint  string
	hookClosed    bool

	sub       *agent.Subscription
	stopCh    chan struct{}
	doneCh    chan struct{}
	flushCh   chan chan struct{}
	closeOnce sync.Once

	ringMu        sync.RWMutex
	events        []agentEventEntry
	eventHead     int
	eventCount    int
	nextStreamSeq int64

	audit      []proto.ApprovalEnvelope
	auditHead  int
	auditCount int
	auditTotal uint64
}

func generateStrictBrokerToken() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate broker token: %w", err)
	}
	return hex.EncodeToString(raw[:]), nil
}

func newAgentBrokerRuntime(defaultNodeID string) (*agentBrokerRuntime, error) {
	hookTok, err := generateStrictBrokerToken()
	if err != nil {
		return nil, err
	}
	var resolveTok string
	for attempt := 0; attempt < 4; attempt++ {
		cand, rerr := generateStrictBrokerToken()
		if rerr != nil {
			return nil, rerr
		}
		if subtle.ConstantTimeCompare([]byte(hookTok), []byte(cand)) != 1 {
			resolveTok = cand
			break
		}
	}
	if resolveTok == "" {
		return nil, errors.New("failed to generate distinct broker resolve token")
	}

	broker := agent.NewBroker(agent.BrokerConfig{
		AuthToken:        hookTok,
		ResolveToken:     resolveTok,
		DefaultNodeID:    strings.TrimSpace(defaultNodeID),
		SubscriberBuffer: agentEventSubBuffer,
	})

	rt := &agentBrokerRuntime{
		broker:       broker,
		hookToken:    hookTok,
		resolveToken: resolveTok,
		sub:          broker.Subscribe(agentEventSubBuffer),
		stopCh:       make(chan struct{}),
		doneCh:       make(chan struct{}),
		flushCh:      make(chan chan struct{}),
		events:       make([]agentEventEntry, agentEventRingCapacity),
		audit:        make([]proto.ApprovalEnvelope, agentAuditRingCapacity),
	}

	// Defense-in-depth: loopback hook listener exposes ONLY hook ingest/wait routes,
	// never resolve or pending listing routes (those live solely on authenticated c.sock).
	// POST /v1/events is additionally guarded so unprivileged hook callers holding
	// AIRTTY_HOOK_TOKEN cannot forge approval.requested / approval.resolved audit entries.
	hookMux := http.NewServeMux()
	hookMux.HandleFunc("POST /v1/events", rt.handleHookPostEvent)
	hookMux.Handle("POST /v1/approvals/wait", broker.Handler())
	rt.hookMux = hookMux

	go rt.runSubscriberPump()
	return rt, nil
}

func isLoopbackHookRemoteAddr(remoteAddr string) bool {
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

func authorizeHookBearer(header, expected string) bool {
	if expected == "" {
		return false
	}
	h := strings.TrimSpace(header)
	const prefix = "bearer "
	if len(h) <= len(prefix) || !strings.EqualFold(h[:len(prefix)], prefix) {
		return false
	}
	provided := strings.TrimSpace(h[len(prefix):])
	if len(provided) != len(expected) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(provided), []byte(expected)) == 1
}

func (rt *agentBrokerRuntime) handleHookPostEvent(w http.ResponseWriter, r *http.Request) {
	if !isLoopbackHookRemoteAddr(r.RemoteAddr) {
		writeControlError(w, http.StatusForbidden, errors.New("forbidden: loopback client required"))
		return
	}
	if !authorizeHookBearer(r.Header.Get("Authorization"), rt.hookToken) {
		w.Header().Set("WWW-Authenticate", `Bearer realm="airtty-broker"`)
		writeControlError(w, http.StatusUnauthorized, errors.New("unauthorized"))
		return
	}
	var ev proto.AgentEvent
	if err := decodeAgentControlJSON(w, r, &ev, false); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if ev.Kind == proto.EventApprovalRequested || ev.Kind == proto.EventApprovalResolved {
		writeControlError(w, http.StatusForbidden, errors.New("approval events may only be emitted by the broker"))
		return
	}
	dup, err := rt.broker.IngestEvent(ev)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, agent.EventIngestResponse{
		Accepted:  !dup,
		Duplicate: dup,
		EventID:   ev.EventID,
	})
}

func (rt *agentBrokerRuntime) runSubscriberPump() {
	defer close(rt.doneCh)
	ch := rt.sub.Events()
	for {
		select {
		case ev, ok := <-ch:
			if !ok {
				return
			}
			rt.recordEvent(ev)
		case ack := <-rt.flushCh:
			for {
				select {
				case ev, ok := <-ch:
					if !ok {
						close(ack)
						return
					}
					rt.recordEvent(ev)
				case <-rt.stopCh:
					close(ack)
					return
				default:
					goto drained
				}
			}
		drained:
			close(ack)
		case <-rt.stopCh:
			return
		}
	}
}

func (rt *agentBrokerRuntime) flush(ctx context.Context) {
	ack := make(chan struct{})
	select {
	case rt.flushCh <- ack:
	case <-rt.stopCh:
		return
	case <-rt.doneCh:
		return
	case <-ctx.Done():
		return
	}
	select {
	case <-ack:
	case <-rt.stopCh:
	case <-rt.doneCh:
	case <-ctx.Done():
	}
}

func (rt *agentBrokerRuntime) recordEvent(ev proto.AgentEvent) {
	if ev.Approval != nil {
		cp := *ev.Approval
		ev.Approval = &cp
	}
	rt.ringMu.Lock()
	defer rt.ringMu.Unlock()

	rt.nextStreamSeq++
	entry := agentEventEntry{
		streamSeq: rt.nextStreamSeq,
		event:     ev,
	}
	if rt.eventCount == len(rt.events) {
		rt.events[rt.eventHead] = entry
		rt.eventHead = (rt.eventHead + 1) % len(rt.events)
	} else {
		idx := (rt.eventHead + rt.eventCount) % len(rt.events)
		rt.events[idx] = entry
		rt.eventCount++
	}

	if ev.Kind == proto.EventApprovalResolved && ev.Approval != nil {
		envCopy := *ev.Approval
		if rt.auditCount == len(rt.audit) {
			rt.audit[rt.auditHead] = envCopy
			rt.auditHead = (rt.auditHead + 1) % len(rt.audit)
		} else {
			idx := (rt.auditHead + rt.auditCount) % len(rt.audit)
			rt.audit[idx] = envCopy
			rt.auditCount++
		}
		rt.auditTotal++
	}
}

func (rt *agentBrokerRuntime) snapshotEvents(sinceSeq int64, limit int, sessionID string) ([]proto.AgentEvent, int64, bool) {
	sid := strings.TrimSpace(sessionID)
	rt.ringMu.RLock()
	defer rt.ringMu.RUnlock()

	out := make([]proto.AgentEvent, 0, min(limit, rt.eventCount))
	effectiveSince := sinceSeq
	nextSeq := sinceSeq
	truncated := false
	if sid == "" && sinceSeq > 0 {
		if sinceSeq > rt.nextStreamSeq {
			// Daemon restarted and sequence cursor rolled back: reset client to current ring.
			truncated = true
			effectiveSince = 0
			nextSeq = 0
		} else if rt.eventCount > 0 {
			oldest := rt.events[rt.eventHead].streamSeq
			if oldest > sinceSeq+1 {
				truncated = true
			}
		}
	}

	for i := 0; i < rt.eventCount; i++ {
		idx := (rt.eventHead + i) % len(rt.events)
		rec := rt.events[idx]
		if sid != "" {
			if rec.event.SessionID != sid || rec.event.Seq <= effectiveSince {
				continue
			}
			if rec.event.Seq > nextSeq {
				nextSeq = rec.event.Seq
			}
		} else {
			if rec.streamSeq <= effectiveSince {
				continue
			}
			nextSeq = rec.streamSeq
		}
		evCopy := rec.event
		if evCopy.Approval != nil {
			cp := *evCopy.Approval
			evCopy.Approval = &cp
		}
		out = append(out, evCopy)
		if len(out) >= limit {
			break
		}
	}
	return out, nextSeq, truncated
}

func (rt *agentBrokerRuntime) snapshotAudit(limit int, statusFilter proto.ApprovalStatus) ([]proto.ApprovalEnvelope, uint64) {
	rt.ringMu.RLock()
	defer rt.ringMu.RUnlock()

	out := make([]proto.ApprovalEnvelope, 0, min(limit, rt.auditCount))
	// Newest-first order for the macOS auto-approval audit sheet.
	for i := rt.auditCount - 1; i >= 0; i-- {
		idx := (rt.auditHead + i) % len(rt.audit)
		env := rt.audit[idx]
		if statusFilter != "" && env.Status != statusFilter {
			continue
		}
		out = append(out, env)
		if len(out) >= limit {
			break
		}
	}
	return out, rt.auditTotal
}

func (rt *agentBrokerRuntime) endpoint() string {
	rt.hookMu.Lock()
	defer rt.hookMu.Unlock()
	return rt.hookEndpoint
}

func (rt *agentBrokerRuntime) ensureHookListener() (string, error) {
	rt.hookMu.Lock()
	defer rt.hookMu.Unlock()
	if rt.hookClosed {
		return "", errors.New("agent broker hook listener closed")
	}
	if rt.hookEndpoint != "" {
		return rt.hookEndpoint, nil
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", fmt.Errorf("listen loopback agent hook server: %w", err)
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok || !tcpAddr.IP.IsLoopback() {
		_ = ln.Close()
		return "", errors.New("refused non-loopback agent hook listener address")
	}
	hookCtx, hookCancel := context.WithCancel(context.Background())
	serveDone := make(chan struct{})
	srv := &http.Server{
		Handler:           rt.hookMux,
		BaseContext:       func(net.Listener) context.Context { return hookCtx },
		ReadHeaderTimeout: 10 * time.Second,
		MaxHeaderBytes:    16 << 10,
		// WriteTimeout remains 0 because POST /v1/approvals/wait intentionally long-polls.
	}
	rt.hookLn = ln
	rt.hookSrv = srv
	rt.hookCancel = hookCancel
	rt.hookServeDone = serveDone
	rt.hookEndpoint = "http://" + ln.Addr().String()
	go func() {
		defer close(serveDone)
		_ = srv.Serve(ln)
	}()
	return rt.hookEndpoint, nil
}

func (rt *agentBrokerRuntime) close() {
	if rt == nil {
		return
	}
	rt.closeOnce.Do(func() {
		rt.hookMu.Lock()
		rt.hookClosed = true
		srv := rt.hookSrv
		ln := rt.hookLn
		cancel := rt.hookCancel
		serveDone := rt.hookServeDone
		rt.hookSrv = nil
		rt.hookLn = nil
		rt.hookCancel = nil
		rt.hookServeDone = nil
		rt.hookEndpoint = ""
		rt.hookMu.Unlock()

		// Cancel in-flight long-poll WaitApproval request contexts first so they
		// fail closed immediately instead of stalling Shutdown for 2s.
		if cancel != nil {
			cancel()
		}
		if srv != nil {
			ctx, shutdownCancel := context.WithTimeout(context.Background(), 2*time.Second)
			if err := srv.Shutdown(ctx); err != nil {
				_ = srv.Close()
			}
			shutdownCancel()
		}
		if ln != nil {
			_ = ln.Close()
		}
		if serveDone != nil {
			<-serveDone
		}
		close(rt.stopCh)
		if rt.sub != nil {
			rt.sub.Close()
		}
		<-rt.doneCh
	})
}

// --- Daemon lifecycle hooks ---

func (d *Daemon) agentHookAllowed() bool {
	return d != nil && !d.cfg.SandboxInProcess && runtime.GOOS != "ios"
}

func (d *Daemon) initAgentBroker() error {
	if _, err := d.ensureAgentBroker(); err != nil {
		return err
	}
	if strings.TrimSpace(d.cfg.StateDir) != "" {
		if _, err := d.ensureResumeScheduler(); err != nil {
			d.closeAgentBroker()
			return err
		}
	}
	return nil
}

func (d *Daemon) ensureAgentBroker() (*agentBrokerRuntime, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if d.agentRT != nil {
		return d.agentRT, nil
	}
	if d.agentClosed {
		return nil, errors.New("agent broker closed")
	}
	nodeID := ""
	d.stateMu.RLock()
	if d.identity != nil {
		nodeID = d.identity.NodeID
	}
	d.stateMu.RUnlock()
	rt, err := newAgentBrokerRuntime(nodeID)
	if err != nil {
		return nil, err
	}
	d.agentRT = rt
	return rt, nil
}

func (d *Daemon) closeAgentBroker() {
	if d == nil {
		return
	}
	d.agentMu.Lock()
	d.agentClosed = true
	rt := d.agentRT
	d.agentRT = nil
	d.agentMu.Unlock()
	if rt != nil {
		rt.close()
	}
	d.closeResumeScheduler()
}

// AgentBroker returns the daemon-managed canonical Approval & Event Broker.
func (d *Daemon) AgentBroker() *agent.Broker {
	rt, err := d.ensureAgentBroker()
	if err != nil {
		return nil
	}
	return rt.broker
}

// AgentHookHandler returns the loopback hook-ingest-only http.Handler exposing
// strictly POST /v1/events and POST /v1/approvals/wait (for in-process testing
// without binding TCP sockets).
func (d *Daemon) AgentHookHandler() http.Handler {
	rt, err := d.ensureAgentBroker()
	if err != nil {
		return http.NotFoundHandler()
	}
	return rt.hookMux
}

// AgentBrokerEndpoint returns the bound loopback hook ingest base URL
// (e.g. http://127.0.0.1:41900), or "" if disabled or not yet started.
func (d *Daemon) AgentBrokerEndpoint() string {
	if !d.agentHookAllowed() {
		return ""
	}
	d.agentMu.Lock()
	rt := d.agentRT
	d.agentMu.Unlock()
	if rt == nil {
		return ""
	}
	return rt.endpoint()
}

// EnsureAgentHookListener lazily starts the loopback-only (127.0.0.1:0) hook
// ingest listener when permitted by daemon sandbox policy.
func (d *Daemon) EnsureAgentHookListener() (string, error) {
	if !d.agentHookAllowed() {
		return "", errors.New("agent hook listener disabled in sandbox mode")
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		return "", err
	}
	return rt.ensureHookListener()
}

// --- Control IPC routes (registered on authenticated c.sock mux) ---

func (d *Daemon) registerAgentBrokerRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/agent/status", d.handleControlAgentStatus)
	mux.HandleFunc("/v1/agent/session-env", d.handleControlAgentSessionEnv)
	mux.HandleFunc("/v1/agent/approvals/pending", d.handleControlAgentApprovalsPending)
	mux.HandleFunc("/v1/agent/approvals/resolve", d.handleControlAgentApprovalsResolve)
	mux.HandleFunc("/v1/agent/events", d.handleControlAgentEvents)
	mux.HandleFunc("/v1/agent/audit", d.handleControlAgentAudit)
	mux.HandleFunc("/v1/agent/local-pty", d.handleControlAgentLocalPTY)
	mux.HandleFunc("/v1/agent/local-pty/", d.handleControlAgentLocalPTYByID)
	d.registerResumeControlRoutes(mux)
}

type agentBrokerStatusResponse struct {
	Enabled            bool   `json:"enabled"`
	HookEndpoint       string `json:"hookEndpoint"`
	ProtocolVersion    string `json:"protocolVersion"`
	MinProtocolVersion string `json:"minProtocolVersion"`
	PendingCount       int    `json:"pendingCount"`
	AutoApprovedCount  uint64 `json:"autoApprovedCount"`
	ApprovedCount      uint64 `json:"approvedCount"`
	DeniedCount        uint64 `json:"deniedCount"`
	ExpiredCount       uint64 `json:"expiredCount"`
	DroppedEventsTotal uint64 `json:"droppedEventsTotal"`
}

type agentSessionEnvRequest struct {
	SessionID     string `json:"sessionId,omitempty"`
	WorkspaceID   string `json:"workspaceId,omitempty"`
	WorkspaceRoot string `json:"workspaceRoot,omitempty"`
	StartListener *bool  `json:"startListener,omitempty"`
}

type agentSessionEnvResponse struct {
	Enabled         bool              `json:"enabled"`
	HookEndpoint    string            `json:"hookEndpoint"`
	ProtocolVersion string            `json:"protocolVersion"`
	Env             map[string]string `json:"env"`
}

type agentEventsResponse struct {
	Events             []proto.AgentEvent `json:"events"`
	NextSeq            int64              `json:"nextSeq"`
	Truncated          bool               `json:"truncated,omitempty"`
	DroppedEventsTotal uint64             `json:"droppedEventsTotal"`
}

type agentAuditResponse struct {
	Entries           []proto.ApprovalEnvelope `json:"entries"`
	AutoApprovedCount uint64                   `json:"autoApprovedCount"`
	TotalRecorded     uint64                   `json:"totalRecorded"`
}

type agentCreateLocalPTYRequest struct {
	SessionID         string            `json:"sessionId,omitempty"`
	Cwd               string            `json:"cwd,omitempty"`
	Command           string            `json:"command,omitempty"`
	Args              []string          `json:"args,omitempty"`
	Env               map[string]string `json:"env,omitempty"`
	Term              string            `json:"term,omitempty"`
	Cols              uint16            `json:"cols,omitempty"`
	Rows              uint16            `json:"rows,omitempty"`
	WriteMode         string            `json:"writeMode,omitempty"`
	Labels            map[string]string `json:"labels,omitempty"`
	RingCapacityBytes int               `json:"ringCapacityBytes,omitempty"`
	InjectHookEnv     *bool             `json:"injectHookEnv,omitempty"`
}

type agentLocalPTYListResponse struct {
	Sessions []proto.ManagedPTYSessionInfo `json:"sessions"`
}

type agentLocalPTYCreateResponse struct {
	Session *proto.ManagedPTYSessionInfo `json:"session"`
}

func decodeAgentControlJSON(w http.ResponseWriter, r *http.Request, dst any, allowEmpty bool) error {
	if r.Body == nil {
		if allowEmpty {
			return nil
		}
		return errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, maxAgentControlBodyBytes)
	defer limited.Close()
	dec := json.NewDecoder(limited)
	if err := dec.Decode(dst); err != nil {
		if allowEmpty && errors.Is(err, io.EOF) {
			return nil
		}
		return fmt.Errorf("invalid json payload: %w", err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errors.New("unexpected trailing data in json body")
	}
	return nil
}

func parseAgentLimitParam(raw string, defaultVal, maxVal int) (int, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return defaultVal, nil
	}
	n, err := strconv.Atoi(trimmed)
	if err != nil || n <= 0 {
		return 0, fmt.Errorf("invalid limit %q: expected positive integer", raw)
	}
	if n > maxVal {
		return maxVal, nil
	}
	return n, nil
}

func containsEnvControlChars(s string) bool {
	return strings.ContainsAny(s, "\x00\r\n")
}

func (d *Daemon) handleControlAgentStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	// Refresh expired pending approvals lazily before sampling stats.
	_ = rt.broker.PendingApprovals("", "")
	stats := rt.broker.Stats()
	enabled := d.agentHookAllowed()
	endpoint := ""
	if enabled {
		endpoint = rt.endpoint()
	}
	// Strictly never return agentResolveToken or agentHookToken from /v1/agent/status.
	writeControlJSON(w, http.StatusOK, agentBrokerStatusResponse{
		Enabled:            enabled,
		HookEndpoint:       endpoint,
		ProtocolVersion:    proto.AgentProtocolVersion,
		MinProtocolVersion: proto.ClientMinProtocolVersion,
		PendingCount:       stats.Pending,
		AutoApprovedCount:  stats.AutoApproved,
		ApprovedCount:      stats.Approved,
		DeniedCount:        stats.Denied,
		ExpiredCount:       stats.Expired,
		DroppedEventsTotal: stats.DroppedEventsTotal,
	})
}

func (d *Daemon) handleControlAgentSessionEnv(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeControlError(w, http.StatusForbidden, errors.New("agent session hooks are disabled in sandbox mode"))
		return
	}
	var req agentSessionEnvRequest
	if err := decodeAgentControlJSON(w, r, &req, true); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	for name, val := range map[string]string{
		"sessionId":     req.SessionID,
		"workspaceId":   req.WorkspaceID,
		"workspaceRoot": req.WorkspaceRoot,
	} {
		if containsEnvControlChars(val) {
			writeControlError(w, http.StatusBadRequest, fmt.Errorf("invalid control character in %s", name))
			return
		}
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	endpoint := rt.endpoint()
	shouldStart := req.StartListener == nil || *req.StartListener
	if endpoint == "" && shouldStart {
		started, lerr := rt.ensureHookListener()
		if lerr != nil {
			writeControlError(w, http.StatusServiceUnavailable, lerr)
			return
		}
		endpoint = started
	}

	// Only expose hook ingest token (never agentResolveToken); never inject proxy overrides (N10).
	env := map[string]string{
		envAirTTYHookToken:       rt.hookToken,
		envAirTTYProtocolVersion: proto.AgentProtocolVersion,
	}
	if endpoint != "" {
		env[envAirTTYHookEndpoint] = endpoint
	}
	if sid := strings.TrimSpace(req.SessionID); sid != "" {
		env[envAirTTYSessionID] = sid
	}
	if wid := strings.TrimSpace(req.WorkspaceID); wid != "" {
		env[envAirTTYWorkspaceID] = wid
	}
	if root := strings.TrimSpace(req.WorkspaceRoot); root != "" {
		env[envAirTTYWorkspaceRoot] = ExpandPath(root)
	}
	writeControlJSON(w, http.StatusOK, agentSessionEnvResponse{
		Enabled:         true,
		HookEndpoint:    endpoint,
		ProtocolVersion: proto.AgentProtocolVersion,
		Env:             env,
	})
}

func (d *Daemon) handleControlAgentApprovalsPending(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	q := r.URL.Query()
	pending := rt.broker.PendingApprovals(q.Get("sessionId"), q.Get("workspaceId"))
	if pending == nil {
		pending = []proto.ApprovalEnvelope{}
	}
	writeControlJSON(w, http.StatusOK, agent.PendingApprovalsResponse{Approvals: pending})
}

func (d *Daemon) handleControlAgentApprovalsResolve(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var dec proto.ApprovalDecision
	if err := decodeAgentControlJSON(w, r, &dec, false); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if dec.Source == "" {
		dec.Source = proto.DecisionUserMac
	}
	if dec.Source != proto.DecisionUserMac && dec.Source != proto.DecisionUserMobile {
		writeControlError(w, http.StatusBadRequest, fmt.Errorf("operator resolve source must be user_mac or user_mobile, got %q", dec.Source))
		return
	}
	env, err := rt.broker.Resolve(dec)
	if err != nil {
		switch {
		case errors.Is(err, agent.ErrApprovalNotFound):
			writeControlError(w, http.StatusNotFound, err)
		case errors.Is(err, agent.ErrApprovalAlreadyResolved):
			writeControlError(w, http.StatusConflict, err)
		case errors.Is(err, agent.ErrApprovalExpired):
			writeControlError(w, http.StatusGone, err)
		default:
			writeControlError(w, http.StatusBadRequest, err)
		}
		return
	}
	writeControlJSON(w, http.StatusOK, env)
}

func (d *Daemon) handleControlAgentEvents(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	q := r.URL.Query()
	var sinceSeq int64
	if raw := strings.TrimSpace(q.Get("sinceSeq")); raw != "" {
		parsed, perr := strconv.ParseInt(raw, 10, 64)
		if perr != nil || parsed < 0 {
			writeControlError(w, http.StatusBadRequest, fmt.Errorf("invalid sinceSeq %q", raw))
			return
		}
		sinceSeq = parsed
	}
	limit, err := parseAgentLimitParam(q.Get("limit"), defaultAgentListLimit, agentEventRingCapacity)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	rt.flush(r.Context())
	events, nextSeq, truncated := rt.snapshotEvents(sinceSeq, limit, q.Get("sessionId"))
	stats := rt.broker.Stats()
	writeControlJSON(w, http.StatusOK, agentEventsResponse{
		Events:             events,
		NextSeq:            nextSeq,
		Truncated:          truncated,
		DroppedEventsTotal: stats.DroppedEventsTotal,
	})
}

func (d *Daemon) handleControlAgentAudit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureAgentBroker()
	if err != nil {
		writeControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	q := r.URL.Query()
	limit, err := parseAgentLimitParam(q.Get("limit"), defaultAgentListLimit, agentAuditRingCapacity)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	var statusFilter proto.ApprovalStatus
	if rawStatus := strings.TrimSpace(q.Get("status")); rawStatus != "" {
		cand := proto.ApprovalStatus(rawStatus)
		if !cand.Valid() || !cand.IsTerminal() {
			writeControlError(w, http.StatusBadRequest, fmt.Errorf("invalid audit status filter %q", rawStatus))
			return
		}
		statusFilter = cand
	}
	// Sweep expired approvals so their timeout_deny envelopes reach the audit ring.
	_ = rt.broker.PendingApprovals("", "")
	rt.flush(r.Context())
	entries, totalRecorded := rt.snapshotAudit(limit, statusFilter)
	stats := rt.broker.Stats()
	writeControlJSON(w, http.StatusOK, agentAuditResponse{
		Entries:           entries,
		AutoApprovedCount: stats.AutoApproved,
		TotalRecorded:     totalRecorded,
	})
}

// --- Local host PTY control routes (owned by the authenticated host or account) ---

func (d *Daemon) localPTYCallerIdentity() ptyhost.Caller {
	var uid, nodeID, devName string
	d.stateMu.RLock()
	if d.session != nil {
		if d.session.User != nil {
			uid = strings.TrimSpace(d.session.User.ID)
		}
		devName = strings.TrimSpace(d.session.DeviceName)
	}
	if d.identity != nil {
		nodeID = strings.TrimSpace(d.identity.NodeID)
	}
	d.stateMu.RUnlock()
	if devName == "" {
		devName = "This Mac"
	}
	return ptyhost.Caller{
		Local:      true,
		Pub:        d.SelfPublicKey(),
		UserID:     uid,
		NodeID:     nodeID,
		DeviceName: devName,
	}
}

func (d *Daemon) handleControlAgentLocalPTY(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		if !d.agentHookAllowed() {
			writeControlError(w, http.StatusForbidden, errors.New("local host PTY is disabled in sandbox mode"))
			return
		}
		if d.ptyManager == nil {
			writeControlJSON(w, http.StatusOK, agentLocalPTYListResponse{
				Sessions: []proto.ManagedPTYSessionInfo{},
			})
			return
		}
		sessions := d.ptyManager.List(d.localPTYCallerIdentity())
		if sessions == nil {
			sessions = []proto.ManagedPTYSessionInfo{}
		}
		writeControlJSON(w, http.StatusOK, agentLocalPTYListResponse{Sessions: sessions})

	case http.MethodPost:
		if !d.agentHookAllowed() {
			writeControlError(w, http.StatusForbidden, errors.New("local host PTY is disabled in sandbox mode"))
			return
		}
		if d.ptyManager == nil {
			writeControlError(w, http.StatusServiceUnavailable, errors.New("pty manager unavailable"))
			return
		}
		var req agentCreateLocalPTYRequest
		if err := decodeAgentControlJSON(w, r, &req, true); err != nil {
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		cwd := strings.TrimSpace(req.Cwd)
		if cwd != "" {
			cwd = ExpandPath(cwd)
		}
		sid := strings.TrimSpace(req.SessionID)
		if sid == "" {
			sid = ptyhost.GenerateSessionID()
		} else {
			sid = ptyhost.SanitizeSessionID(sid)
			if sid == "" {
				writeControlError(w, http.StatusBadRequest, errors.New("invalid sessionId"))
				return
			}
		}

		var envCopy map[string]string
		if len(req.Env) > 0 {
			envCopy = make(map[string]string, len(req.Env)+4)
			for k, v := range req.Env {
				envCopy[k] = v
			}
		}
		wantHookEnv := req.InjectHookEnv != nil && *req.InjectHookEnv
		if wantHookEnv {
			rt, err := d.ensureAgentBroker()
			if err != nil {
				writeControlError(w, http.StatusServiceUnavailable, err)
				return
			}
			if envCopy == nil {
				envCopy = make(map[string]string, 4)
			}
			envCopy[envAirTTYHookToken] = rt.hookToken
			envCopy[envAirTTYSessionID] = sid
			envCopy[envAirTTYProtocolVersion] = proto.AgentProtocolVersion
			if ep := rt.endpoint(); ep != "" {
				envCopy[envAirTTYHookEndpoint] = ep
			} else {
				delete(envCopy, envAirTTYHookEndpoint)
			}
		}

		resp := d.ptyManager.HandleCtrlRequest(d.localPTYCallerIdentity(), proto.PTYCtrlRequest{
			Action:            proto.PTYCtrlCreateSession,
			SessionID:         sid,
			Cwd:               cwd,
			Command:           req.Command,
			Args:              req.Args,
			Env:               envCopy,
			Term:              req.Term,
			Cols:              req.Cols,
			Rows:              req.Rows,
			WriteMode:         req.WriteMode,
			Labels:            req.Labels,
			RingCapacityBytes: req.RingCapacityBytes,
		})
		if !resp.OK {
			code := http.StatusBadRequest
			if strings.Contains(resp.Error, "already exists") {
				code = http.StatusConflict
			}
			writeControlError(w, code, errors.New(resp.Error))
			return
		}
		writeControlJSON(w, http.StatusCreated, agentLocalPTYCreateResponse{Session: resp.Session})

	default:
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func (d *Daemon) handleControlAgentLocalPTYByID(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeControlError(w, http.StatusForbidden, errors.New("local host PTY is disabled in sandbox mode"))
		return
	}
	if d.ptyManager == nil {
		writeControlError(w, http.StatusServiceUnavailable, errors.New("pty manager unavailable"))
		return
	}
	rawID := strings.TrimPrefix(r.URL.Path, "/v1/agent/local-pty/")
	if rawID == "" || strings.Contains(rawID, "/") {
		writeControlError(w, http.StatusBadRequest, errors.New("invalid local pty session id"))
		return
	}
	sid := ptyhost.SanitizeSessionID(rawID)
	if sid == "" || sid != rawID {
		writeControlError(w, http.StatusBadRequest, errors.New("invalid local pty session id"))
		return
	}
	caller := d.localPTYCallerIdentity()
	sess := d.ptyManager.Lookup(sid)
	if sess == nil || sess.AuthorizeCaller(caller) != nil {
		writeControlError(w, http.StatusNotFound, errors.New("pty session not found"))
		return
	}
	d.ptyManager.CloseSessionClean(sid, sess)
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"sessionId": sid,
	})
}
