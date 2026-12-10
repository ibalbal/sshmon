package netd

import (
	"container/list"
	"context"
	"crypto/sha256"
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
	m5ProbeTimeout            = 6 * time.Second
	m5SessionsRoutePrefix     = "/v1/agent/sessions/"
	m5TranscriptRouteSuffix   = "/transcript"
	maxM5TranscriptSessions   = 256
)

var (
	m5SessionIDRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)
	m5DaemonRuntimes sync.Map // map[*Daemon]*m5ControlRuntime
)

type m5TranscriptSession struct {
	ring        *transport.TranscriptRing
	lastBridged int64
	access      *list.Element
}

// The broker identifies sessions before display redaction. Keep that identity
// distinct even if multiple session IDs display as the same redacted string.
type m5TranscriptKey [sha256.Size]byte

func m5TranscriptKeyFor(sessionID string) m5TranscriptKey {
	return sha256.Sum256([]byte(strings.TrimSpace(sessionID)))
}

type m5ControlRuntime struct {
	mu        sync.RWMutex
	cmdRunner agent.CommandRunner

	transcriptMu  sync.Mutex
	transcripts   map[m5TranscriptKey]*m5TranscriptSession
	transcriptLRU list.List
}

func newM5ControlRuntime() *m5ControlRuntime {
	return &m5ControlRuntime{
		transcripts: make(map[m5TranscriptKey]*m5TranscriptSession),
		cmdRunner:   agent.ExecRunner{},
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
	if transport.RedactAndClamp(entry.SessionID, transport.MaxTranscriptIDBytes) == "" {
		return transport.StructuredEntry{}
	}
	rt.transcriptMu.Lock()
	defer rt.transcriptMu.Unlock()
	return rt.transcriptSessionLocked(m5TranscriptKeyFor(entry.SessionID)).ring.Append(entry)
}

// SetSessionTransport sets the active transport kind label for sessionID.
func (d *Daemon) SetSessionTransport(sessionID, transportKind string) {
	rt, err := d.ensureM5Control()
	if err != nil {
		return
	}
	if transport.RedactAndClamp(sessionID, transport.MaxTranscriptIDBytes) == "" {
		return
	}
	rt.transcriptMu.Lock()
	defer rt.transcriptMu.Unlock()
	rt.transcriptSessionLocked(m5TranscriptKeyFor(sessionID)).ring.SetSessionTransport(sessionID, transportKind)
}

// Keep the broker cursor and its per-session ring under the same eviction policy.
func (rt *m5ControlRuntime) transcriptSessionLocked(key m5TranscriptKey) *m5TranscriptSession {
	if session := rt.transcripts[key]; session != nil {
		rt.transcriptLRU.MoveToBack(session.access)
		return session
	}
	if len(rt.transcripts) == maxM5TranscriptSessions {
		oldest := rt.transcriptLRU.Front()
		delete(rt.transcripts, oldest.Value.(m5TranscriptKey))
		rt.transcriptLRU.Remove(oldest)
	}
	session := &m5TranscriptSession{
		ring:   transport.NewTranscriptRing(transport.MaxTranscriptEntriesPerSession),
		access: rt.transcriptLRU.PushBack(key),
	}
	rt.transcripts[key] = session
	return session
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

func (d *Daemon) snapshotM5Transcript(ctx context.Context, rt *m5ControlRuntime, sessionID string, sinceSeq int64, limit int) transport.TranscriptSlice {
	d.agentMu.Lock()
	agentRT := d.agentRT
	d.agentMu.Unlock()
	if agentRT != nil {
		agentRT.flush(ctx)
	}

	key := m5TranscriptKeyFor(sessionID)
	rt.transcriptMu.Lock()
	defer rt.transcriptMu.Unlock()
	session := rt.transcripts[key]
	if session != nil {
		rt.transcriptLRU.MoveToBack(session.access)
	}
	if agentRT != nil {
		var lastSeq int64
		if session != nil {
			lastSeq = session.lastBridged
		}
		events, nextSeq, _ := agentRT.snapshotEvents(lastSeq, transport.MaxTranscriptEntriesPerSession, sessionID)
		if len(events) > 0 {
			if session == nil {
				session = rt.transcriptSessionLocked(key)
			}
			for _, ev := range events {
				session.ring.Append(transport.EntryFromAgentEvent(ev))
			}
			session.lastBridged = nextSeq
		}
	}
	if session != nil {
		return session.ring.Snapshot(sessionID, sinceSeq, limit)
	}
	// Snapshot the empty ring without adding a cache entry for an unknown session.
	var empty transport.TranscriptRing
	return empty.Snapshot(sessionID, sinceSeq, limit)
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
	slice := d.snapshotM5Transcript(r.Context(), rt, sessionID, sinceSeq, limit)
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
