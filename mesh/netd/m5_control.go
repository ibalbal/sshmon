package netd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/agent/transport"
	"sshmon/mesh/proto"
	"sshmon/mesh/sandbox"
)

const (
	maxM5SandboxPlanBodyBytes = 64 * 1024
	m5ProbeTimeout            = 5 * time.Second
	m5SessionsRoutePrefix     = "/v1/agent/sessions/"
	m5TranscriptRouteSuffix   = "/transcript"
)

var (
	m5SessionIDRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)
	m5DaemonRuntimes sync.Map // map[*Daemon]*m5ControlRuntime
)

type bridgedSessionCursor struct {
	seq      int64
	lastTick uint64
}

type m5ControlRuntime struct {
	transcripts *transport.TranscriptRing

	mu          sync.RWMutex
	cmdRunner   agent.CommandRunner
	bridgeMu    sync.Mutex
	bridgeTick  uint64
	lastBridged map[string]bridgedSessionCursor
}

func newM5ControlRuntime() *m5ControlRuntime {
	return &m5ControlRuntime{
		transcripts: transport.NewTranscriptRing(transport.MaxTranscriptEntriesPerSession),
		cmdRunner:   agent.ExecRunner{},
		lastBridged: make(map[string]bridgedSessionCursor),
	}
}

func (rt *m5ControlRuntime) runner() agent.CommandRunner {
	rt.mu.RLock()
	r := rt.cmdRunner
	rt.mu.RUnlock()
	if r == nil {
		return agent.ExecRunner{}
	}
	return r
}

func (d *Daemon) ensureM5Control() (*m5ControlRuntime, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	if v, ok := m5DaemonRuntimes.Load(d); ok {
		return v.(*m5ControlRuntime), nil
	}
	created := newM5ControlRuntime()
	actual, _ := m5DaemonRuntimes.LoadOrStore(d, created)
	return actual.(*m5ControlRuntime), nil
}

func (d *Daemon) setM5CommandRunnerForTest(r agent.CommandRunner) {
	rt, err := d.ensureM5Control()
	if err != nil {
		return
	}
	rt.mu.Lock()
	rt.cmdRunner = r
	rt.mu.Unlock()
}

func (d *Daemon) resetM5ControlForTest() {
	if d != nil {
		m5DaemonRuntimes.Delete(d)
	}
}

// RecordTranscriptEntry appends a vendor-neutral, redacted StructuredEntry into
// the daemon's bounded per-session transcript ring (max 500 entries/session).
func (d *Daemon) RecordTranscriptEntry(entry transport.StructuredEntry) transport.StructuredEntry {
	rt, err := d.ensureM5Control()
	if err != nil {
		return transport.StructuredEntry{}
	}
	return rt.transcripts.Append(entry)
}

// SetSessionTransport sets the active transport kind label for sessionID.
func (d *Daemon) SetSessionTransport(sessionID, transportKind string) {
	rt, err := d.ensureM5Control()
	if err != nil {
		return
	}
	rt.transcripts.SetSessionTransport(sessionID, transportKind)
}

func (d *Daemon) registerM5ControlRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/agent/transports", d.handleControlAgentTransports)
	mux.HandleFunc(m5SessionsRoutePrefix, d.handleControlAgentSessionSubroute)
	mux.HandleFunc("/v1/sandbox/backends", d.handleControlSandboxBackends)
	mux.HandleFunc("/v1/sandbox/plan", d.handleControlSandboxPlan)
	mux.HandleFunc("/v1/sandbox/instances", d.handleControlSandboxInstances)
	d.registerQuotaRoutes(mux)
}

type m5AgentTransportsResponse struct {
	ProtocolVersion string                          `json:"protocolVersion"`
	DefaultMode     string                          `json:"defaultMode"`
	Transports      []transport.TransportCapability `json:"transports"`
}

type m5SandboxBackendsResponse struct {
	Backends []sandbox.BackendStatus `json:"backends"`
}

type m5SandboxInstancesResponse struct {
	Instances []sandbox.InstanceInfo `json:"instances"`
}

func (d *Daemon) handleControlAgentTransports(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeControlJSON(w, http.StatusOK, m5AgentTransportsResponse{
			ProtocolVersion: proto.AgentProtocolVersion,
			DefaultMode:     transport.TransportPTYHook,
			Transports:      transport.UnavailableCatalog("structured transport probing is disabled in sandbox mode"),
		})
		return
	}
	rt, err := d.ensureM5Control()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	probeCtx, cancel := context.WithTimeout(r.Context(), m5ProbeTimeout)
	defer cancel()
	caps := transport.CatalogTransports(probeCtx, rt.runner())
	if caps == nil {
		caps = []transport.TransportCapability{}
	}
	writeControlJSON(w, http.StatusOK, m5AgentTransportsResponse{
		ProtocolVersion: proto.AgentProtocolVersion,
		DefaultMode:     transport.TransportPTYHook,
		Transports:      caps,
	})
}

func isValidM5SessionID(id string) bool {
	if id == "" || len(id) > 128 || hasStrictControlChars(id) {
		return false
	}
	if strings.Contains(id, "..") {
		return false
	}
	return m5SessionIDRegex.MatchString(id)
}

func parseM5TranscriptPath(r *http.Request) (string, int, error) {
	escaped := r.URL.EscapedPath()
	if !strings.HasPrefix(escaped, m5SessionsRoutePrefix) {
		return "", http.StatusNotFound, errors.New("not found")
	}
	rest := strings.TrimPrefix(escaped, m5SessionsRoutePrefix)
	if rest == "transcript" {
		return "", http.StatusBadRequest, errors.New("sessionId is required")
	}
	if !strings.HasSuffix(rest, m5TranscriptRouteSuffix) {
		return "", http.StatusNotFound, errors.New("not found")
	}
	rawSeg := strings.TrimSuffix(rest, m5TranscriptRouteSuffix)
	lowerSeg := strings.ToLower(rawSeg)
	if rawSeg == "" ||
		strings.Contains(rawSeg, "/") ||
		strings.Contains(lowerSeg, "%2f") ||
		strings.Contains(lowerSeg, "%5c") {
		return "", http.StatusBadRequest, errors.New("invalid sessionId path segment")
	}
	sessionID, err := url.PathUnescape(rawSeg)
	if err != nil || !isValidM5SessionID(sessionID) {
		return "", http.StatusBadRequest, errors.New("invalid sessionId")
	}
	return sessionID, http.StatusOK, nil
}

func (d *Daemon) syncBrokerEventsToTranscript(ctx context.Context, rt *m5ControlRuntime, sessionID string) {
	if d == nil || rt == nil {
		return
	}
	d.agentMu.Lock()
	agentRT := d.agentRT
	d.agentMu.Unlock()
	if agentRT == nil {
		return
	}
	agentRT.flush(ctx)

	rt.bridgeMu.Lock()
	defer rt.bridgeMu.Unlock()
	cur, existed := rt.lastBridged[sessionID]
	lastSeq := cur.seq
	events, nextSeq, _ := agentRT.snapshotEvents(lastSeq, transport.MaxTranscriptEntriesPerSession, sessionID)
	for _, ev := range events {
		rt.transcripts.Append(transport.EntryFromAgentEvent(ev))
	}
	if nextSeq > lastSeq || existed {
		rt.bridgeTick++
		if !existed {
			for len(rt.lastBridged) >= 256 {
				var oldestKey string
				var oldestTick uint64
				first := true
				for k, v := range rt.lastBridged {
					if first || v.lastTick < oldestTick {
						oldestKey = k
						oldestTick = v.lastTick
						first = false
					}
				}
				if first {
					break
				}
				delete(rt.lastBridged, oldestKey)
			}
		}
		if nextSeq > lastSeq {
			lastSeq = nextSeq
		}
		rt.lastBridged[sessionID] = bridgedSessionCursor{seq: lastSeq, lastTick: rt.bridgeTick}
	}
}

func (d *Daemon) handleControlAgentSessionSubroute(w http.ResponseWriter, r *http.Request) {
	sessionID, status, err := parseM5TranscriptPath(r)
	if err != nil {
		writeWorkspaceControlError(w, status, err)
		return
	}
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	var sinceSeq int64
	if raw := strings.TrimSpace(q.Get("sinceSeq")); raw != "" {
		if hasStrictControlChars(raw) {
			writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("invalid sinceSeq"))
			return
		}
		parsed, perr := strconv.ParseInt(raw, 10, 64)
		if perr != nil || parsed < 0 {
			writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("invalid sinceSeq %q: expected non-negative integer", raw))
			return
		}
		sinceSeq = parsed
	}
	limit, err := parseAgentLimitParam(q.Get("limit"), transport.DefaultTranscriptLimit, transport.MaxTranscriptEntriesPerSession)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}

	rt, err := d.ensureM5Control()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	d.syncBrokerEventsToTranscript(r.Context(), rt, sessionID)
	slice := rt.transcripts.Snapshot(sessionID, sinceSeq, limit)
	writeControlJSON(w, http.StatusOK, slice)
}

func (d *Daemon) handleControlSandboxBackends(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeControlJSON(w, http.StatusOK, m5SandboxBackendsResponse{
			Backends: sandbox.UnavailableBackends("sandbox backend probing is disabled in sandbox mode"),
		})
		return
	}
	rt, err := d.ensureM5Control()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	probeCtx, cancel := context.WithTimeout(r.Context(), m5ProbeTimeout)
	defer cancel()
	backends := sandbox.ProbeBackends(probeCtx, rt.runner())
	if backends == nil {
		backends = []sandbox.BackendStatus{}
	}
	writeControlJSON(w, http.StatusOK, m5SandboxBackendsResponse{Backends: backends})
}

func decodeStrictM5JSON(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) (int, error) {
	if r.Body == nil {
		return http.StatusBadRequest, errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, maxBytes)
	defer limited.Close()
	dec := json.NewDecoder(limited)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, fmt.Errorf("request body exceeds %d byte limit", maxBytes)
		}
		return http.StatusBadRequest, fmt.Errorf("invalid json payload: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, fmt.Errorf("request body exceeds %d byte limit", maxBytes)
		}
		return http.StatusBadRequest, errors.New("unexpected trailing data in json body")
	}
	return http.StatusOK, nil
}

func (d *Daemon) handleControlSandboxPlan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("sandbox planning is disabled in sandbox mode"))
		return
	}
	var req sandbox.PlanRequest
	if code, err := decodeStrictM5JSON(w, r, &req, maxM5SandboxPlanBodyBytes); err != nil {
		writeWorkspaceControlError(w, code, err)
		return
	}
	if !req.Backend.Valid() {
		writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("unsupported sandbox backend %q", proto.RedactPreview(string(req.Backend), 32)))
		return
	}
	if strings.TrimSpace(req.WorkspacePath) != "" && !hasStrictControlChars(req.WorkspacePath) {
		req.WorkspacePath = ExpandPath(strings.TrimSpace(req.WorkspacePath))
	}
	report, err := sandbox.Plan(req)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, report)
}

func (d *Daemon) handleControlSandboxInstances(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeControlJSON(w, http.StatusOK, m5SandboxInstancesResponse{
			Instances: []sandbox.InstanceInfo{},
		})
		return
	}
	rt, err := d.ensureM5Control()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	probeCtx, cancel := context.WithTimeout(r.Context(), m5ProbeTimeout)
	defer cancel()
	instances, err := sandbox.ListInstances(probeCtx, rt.runner())
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	if instances == nil {
		instances = []sandbox.InstanceInfo{}
	}
	writeControlJSON(w, http.StatusOK, m5SandboxInstancesResponse{Instances: instances})
}
