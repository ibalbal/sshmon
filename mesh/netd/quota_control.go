package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	quotaStateFileName       = "agent_quotas.json"
	quotaStateSchemaVersion  = 1
	maxQuotaRequestBodyBytes = 64 * 1024
	maxQuotaStateFileBytes   = 256 * 1024
	maxQuotaStoreEntries     = 128
	codexRefreshThrottle     = 15 * time.Second
	defaultQuotaNodeID       = "local"
)

var (
	quotaStoresMu sync.Mutex
	quotaStores   = make(map[*Daemon]*daemonQuotaStore)
)

type quotaStoreKey struct {
	nodeID    string
	agentKind proto.AgentKind
}

type persistedQuotaState struct {
	Version int                   `json:"version"`
	Quotas  []agent.QuotaSnapshot `json:"quotas"`
}

type daemonQuotaStore struct {
	stateDir         string
	stopWatch        func() bool
	refreshMu        sync.Mutex
	persistMu        sync.Mutex
	persistedVersion uint64
	mu               sync.Mutex
	version          uint64
	entries          map[quotaStoreKey]*agent.QuotaSnapshot
	lastCodex        time.Time
	codexHome        string
	nowFunc          func() time.Time
	loadedOnce       bool
}

func newDaemonQuotaStore(stateDir string) *daemonQuotaStore {
	s := &daemonQuotaStore{
		stateDir: strings.TrimSpace(stateDir),
		entries:  make(map[quotaStoreKey]*agent.QuotaSnapshot),
		nowFunc:  time.Now,
	}
	s.loadLocked()
	return s
}

func (s *daemonQuotaStore) now() time.Time {
	s.mu.Lock()
	fn := s.nowFunc
	s.mu.Unlock()
	if fn != nil {
		return fn()
	}
	return time.Now()
}

func (d *Daemon) ensureQuotaStore() (*daemonQuotaStore, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	quotaStoresMu.Lock()
	defer quotaStoresMu.Unlock()
	if d.ctx != nil && d.ctx.Err() != nil {
		if existing, ok := quotaStores[d]; ok {
			delete(quotaStores, d)
			if existing.stopWatch != nil {
				existing.stopWatch()
			}
		}
		return nil, d.ctx.Err()
	}
	if existing, ok := quotaStores[d]; ok {
		return existing, nil
	}
	created := newDaemonQuotaStore(d.cfg.StateDir)
	quotaStores[d] = created
	if d.ctx != nil {
		created.stopWatch = context.AfterFunc(d.ctx, func() {
			cleanupQuotaStore(d, created)
		})
	}
	return created, nil
}

func cleanupQuotaStore(d *Daemon, target *daemonQuotaStore) {
	quotaStoresMu.Lock()
	if cur, ok := quotaStores[d]; ok && cur == target {
		delete(quotaStores, d)
	}
	quotaStoresMu.Unlock()
}

func (d *Daemon) resetQuotaStoreForTest() {
	if d == nil {
		return
	}
	quotaStoresMu.Lock()
	cur, ok := quotaStores[d]
	if ok {
		delete(quotaStores, d)
	}
	quotaStoresMu.Unlock()
	if ok && cur.stopWatch != nil {
		cur.stopWatch()
	}
}

func (d *Daemon) setQuotaCodexHomeForTest(dir string) {
	s, err := d.ensureQuotaStore()
	if err != nil {
		return
	}
	s.mu.Lock()
	s.codexHome = dir
	s.lastCodex = time.Time{}
	s.mu.Unlock()
}

func (d *Daemon) setQuotaNowFuncForTest(fn func() time.Time) {
	s, err := d.ensureQuotaStore()
	if err != nil {
		return
	}
	s.mu.Lock()
	if fn == nil {
		s.nowFunc = time.Now
	} else {
		s.nowFunc = fn
	}
	s.mu.Unlock()
}

func (d *Daemon) registerQuotaRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/agent/quotas", d.handleControlAgentQuotas)
	mux.HandleFunc("/v1/agent/quotas/report", d.handleControlAgentQuotasReport)
}

type agentQuotasResponse struct {
	Quotas          []agent.QuotaSnapshot `json:"quotas"`
	UpdatedAtUnixMs int64                 `json:"updatedAtUnixMs"`
}

type agentQuotaReportResponse struct {
	OK       bool                 `json:"ok"`
	Updated  bool                 `json:"updated"`
	Snapshot *agent.QuotaSnapshot `json:"snapshot,omitempty"`
}

type claudeHookReportEnvelope struct {
	Format  string            `json:"format"`
	NodeID  string            `json:"nodeId,omitempty"`
	Source  agent.QuotaSource `json:"source,omitempty"`
	Payload json.RawMessage   `json:"payload"`
}

type terminalTextReportEnvelope struct {
	Format    string          `json:"format"`
	AgentKind proto.AgentKind `json:"agentKind"`
	NodeID    string          `json:"nodeId,omitempty"`
	Text      string          `json:"text"`
}

func (d *Daemon) handleControlAgentQuotas(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	nodeFilter := strings.TrimSpace(q.Get("nodeId"))
	if nodeFilter != "" && !isValidQuotaNodeID(nodeFilter) {
		writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("invalid nodeId"))
		return
	}
	forceRefresh, err := parseQuotaBoolParam(q.Get("refresh"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}

	store, err := d.ensureQuotaStore()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}

	if d.agentHookAllowed() && (nodeFilter == "" || nodeFilter == defaultQuotaNodeID) {
		store.maybeRefreshLocalCodex(forceRefresh)
	}

	list := store.list(nodeFilter)
	writeControlJSON(w, http.StatusOK, agentQuotasResponse{
		Quotas:          list,
		UpdatedAtUnixMs: store.now().UnixMilli(),
	})
}

func (d *Daemon) handleControlAgentQuotasReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	body, status, err := readBoundedQuotaBody(w, r, maxQuotaRequestBodyBytes)
	if err != nil {
		writeWorkspaceControlError(w, status, err)
		return
	}
	store, err := d.ensureQuotaStore()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}

	now := store.now()
	incoming, status, err := parseQuotaReportBody(body, now)
	if err != nil {
		writeWorkspaceControlError(w, status, err)
		return
	}
	if incoming == nil {
		writeControlJSON(w, http.StatusOK, agentQuotaReportResponse{
			OK:      true,
			Updated: false,
		})
		return
	}

	merged, err := store.upsert(incoming)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, fmt.Errorf("persist quota snapshot: %w", err))
		return
	}
	writeControlJSON(w, http.StatusOK, agentQuotaReportResponse{
		OK:       true,
		Updated:  true,
		Snapshot: merged,
	})
}

func readBoundedQuotaBody(w http.ResponseWriter, r *http.Request, maxBytes int64) ([]byte, int, error) {
	if r.Body == nil {
		return nil, http.StatusBadRequest, errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, maxBytes)
	defer limited.Close()
	raw, err := io.ReadAll(limited)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return nil, http.StatusRequestEntityTooLarge, fmt.Errorf("request body exceeds %d byte limit", maxBytes)
		}
		return nil, http.StatusBadRequest, fmt.Errorf("read request body: %w", err)
	}
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 {
		return nil, http.StatusBadRequest, errors.New("request body is required")
	}
	return raw, http.StatusOK, nil
}

func decodeSingleStrictJSON(raw []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("invalid json payload: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return errors.New("unexpected trailing data in json body")
	}
	return nil
}

func parseQuotaReportBody(raw []byte, now time.Time) (*agent.QuotaSnapshot, int, error) {
	var probe map[string]json.RawMessage
	if err := json.Unmarshal(raw, &probe); err != nil || probe == nil {
		return nil, http.StatusBadRequest, errors.New("request body must be a json object")
	}
	var format string
	if rawFmt, ok := probe["format"]; ok {
		if err := json.Unmarshal(rawFmt, &format); err != nil {
			return nil, http.StatusBadRequest, errors.New("invalid format field")
		}
		format = strings.TrimSpace(format)
	}

	switch format {
	case "claude_hook":
		var env claudeHookReportEnvelope
		if err := decodeSingleStrictJSON(raw, &env); err != nil {
			return nil, http.StatusBadRequest, err
		}
		nodeID, err := normalizeQuotaNodeID(env.NodeID)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		if len(bytes.TrimSpace(env.Payload)) == 0 {
			return nil, http.StatusBadRequest, errors.New("payload is required for claude_hook format")
		}
		if env.Source != "" && env.Source != agent.QuotaSourceOfficialHook && env.Source != agent.QuotaSourceCLIStatusLine {
			return nil, http.StatusBadRequest, fmt.Errorf("unsupported claude_hook source %q", proto.RedactPreview(string(env.Source), 32))
		}
		snap, err := agent.ParseClaudeHookQuota(env.Payload)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		if snap == nil {
			return nil, http.StatusOK, nil
		}
		snap.NodeID = nodeID
		if env.Source != "" {
			snap.Source = env.Source
			if env.Source == agent.QuotaSourceCLIStatusLine {
				snap.SourceLabel = "claude-statusline"
			}
		}
		if snap.UpdatedAtUnixMs <= 0 {
			snap.UpdatedAtUnixMs = now.UnixMilli()
		}
		return snap, http.StatusOK, nil

	case "terminal_text":
		var env terminalTextReportEnvelope
		if err := decodeSingleStrictJSON(raw, &env); err != nil {
			return nil, http.StatusBadRequest, err
		}
		if !env.AgentKind.Valid() || env.AgentKind == proto.AgentKindNone {
			return nil, http.StatusBadRequest, fmt.Errorf("invalid agentKind %q", proto.RedactPreview(string(env.AgentKind), 32))
		}
		nodeID, err := normalizeQuotaNodeID(env.NodeID)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		snap := agent.ParseTerminalQuotaText(string(env.AgentKind), env.Text, now)
		if snap == nil {
			return nil, http.StatusOK, nil
		}
		snap.NodeID = nodeID
		return snap, http.StatusOK, nil

	case "":
		var snap agent.QuotaSnapshot
		if err := decodeSingleStrictJSON(raw, &snap); err != nil {
			return nil, http.StatusBadRequest, err
		}
		if !snap.AgentKind.Valid() || snap.AgentKind == proto.AgentKindNone {
			return nil, http.StatusBadRequest, fmt.Errorf("invalid agentKind %q", proto.RedactPreview(string(snap.AgentKind), 32))
		}
		nodeID, err := normalizeQuotaNodeID(snap.NodeID)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		if snap.FiveHour != nil {
			if snap.FiveHour.WindowMinutes <= 0 || math.IsNaN(snap.FiveHour.RemainingFraction) || math.IsInf(snap.FiveHour.RemainingFraction, 0) {
				return nil, http.StatusBadRequest, errors.New("invalid fiveHour quota window")
			}
		}
		if snap.Weekly != nil {
			if snap.Weekly.WindowMinutes <= 0 || math.IsNaN(snap.Weekly.RemainingFraction) || math.IsInf(snap.Weekly.RemainingFraction, 0) {
				return nil, http.StatusBadRequest, errors.New("invalid weekly quota window")
			}
		}
		if snap.Source != "" && !snap.Source.Valid() {
			return nil, http.StatusBadRequest, fmt.Errorf("invalid source %q", proto.RedactPreview(string(snap.Source), 32))
		}
		snap.NodeID = nodeID
		if snap.UpdatedAtUnixMs <= 0 {
			snap.UpdatedAtUnixMs = now.UnixMilli()
		}
		snap.Normalize()
		return &snap, http.StatusOK, nil

	default:
		return nil, http.StatusBadRequest, fmt.Errorf("unsupported quota report format %q", proto.RedactPreview(format, 32))
	}
}

func (s *daemonQuotaStore) maybeRefreshLocalCodex(force bool) {
	s.refreshMu.Lock()
	defer s.refreshMu.Unlock()

	now := s.now()
	s.mu.Lock()
	if !force && !s.lastCodex.IsZero() && now.Sub(s.lastCodex) < codexRefreshThrottle {
		s.mu.Unlock()
		return
	}
	codexHome := s.codexHome
	s.lastCodex = now
	s.mu.Unlock()

	snap, err := agent.ReadLatestCodexQuota(codexHome)
	if err != nil || snap == nil {
		return
	}
	snap.NodeID = defaultQuotaNodeID
	key := quotaStoreKey{nodeID: defaultQuotaNodeID, agentKind: proto.AgentKindCodex}

	s.mu.Lock()
	prev := s.entries[key]
	if prev != nil && snap.UpdatedAtUnixMs < prev.UpdatedAtUnixMs {
		s.mu.Unlock()
		return
	}
	merged := agent.MergeQuotaSnapshot(prev, snap)
	s.putLocked(key, merged)
	s.version++
	ver := s.version
	s.mu.Unlock()

	_ = s.persistIfNeeded(ver)
}

func (s *daemonQuotaStore) upsert(incoming *agent.QuotaSnapshot) (*agent.QuotaSnapshot, error) {
	key := quotaStoreKey{nodeID: incoming.NodeID, agentKind: incoming.AgentKind}
	s.mu.Lock()
	prev := s.entries[key]
	merged := agent.MergeQuotaSnapshot(prev, incoming)
	s.putLocked(key, merged)
	s.version++
	ver := s.version
	result := merged.Clone()
	s.mu.Unlock()

	if err := s.persistIfNeeded(ver); err != nil {
		return result, err
	}
	return result, nil
}

// persistIfNeeded serializes disk persistence with persistMu (ordered outside s.mu)
// and tracks a monotonic version so concurrent reports never overwrite newer snapshots.
func (s *daemonQuotaStore) persistIfNeeded(targetVersion uint64) error {
	s.persistMu.Lock()
	defer s.persistMu.Unlock()
	if targetVersion <= s.persistedVersion {
		return nil
	}
	s.mu.Lock()
	stateDir := s.stateDir
	ver := s.version
	if stateDir == "" || ver <= s.persistedVersion {
		s.mu.Unlock()
		return nil
	}
	data, err := s.marshalLocked()
	s.mu.Unlock()
	if err != nil {
		return err
	}
	if err := WriteSecureFile(filepath.Join(stateDir, quotaStateFileName), data); err != nil {
		return err
	}
	s.persistedVersion = ver
	return nil
}

func (s *daemonQuotaStore) putLocked(key quotaStoreKey, snap *agent.QuotaSnapshot) {
	if _, exists := s.entries[key]; !exists {
		for len(s.entries) >= maxQuotaStoreEntries {
			var oldestKey quotaStoreKey
			var oldestTs int64
			first := true
			for k, v := range s.entries {
				if first || v.UpdatedAtUnixMs < oldestTs {
					oldestKey = k
					oldestTs = v.UpdatedAtUnixMs
					first = false
				}
			}
			if first {
				break
			}
			delete(s.entries, oldestKey)
		}
	}
	s.entries[key] = snap.Clone()
}

func (s *daemonQuotaStore) list(nodeFilter string) []agent.QuotaSnapshot {
	s.mu.Lock()
	out := make([]agent.QuotaSnapshot, 0, len(s.entries))
	for _, snap := range s.entries {
		if nodeFilter != "" && snap.NodeID != nodeFilter {
			continue
		}
		out = append(out, *snap.Clone())
	}
	s.mu.Unlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].NodeID != out[j].NodeID {
			return out[i].NodeID < out[j].NodeID
		}
		return out[i].AgentKind < out[j].AgentKind
	})
	return out
}

func (s *daemonQuotaStore) marshalLocked() ([]byte, error) {
	items := make([]agent.QuotaSnapshot, 0, len(s.entries))
	for _, snap := range s.entries {
		items = append(items, *snap.Clone())
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].NodeID != items[j].NodeID {
			return items[i].NodeID < items[j].NodeID
		}
		return items[i].AgentKind < items[j].AgentKind
	})
	return json.Marshal(persistedQuotaState{
		Version: quotaStateSchemaVersion,
		Quotas:  items,
	})
}

func (s *daemonQuotaStore) loadLocked() {
	if s.loadedOnce || s.stateDir == "" {
		s.loadedOnce = true
		return
	}
	s.loadedOnce = true

	root, err := os.OpenRoot(s.stateDir)
	if err != nil {
		return
	}
	defer root.Close()
	info, err := root.Lstat(quotaStateFileName)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxQuotaStateFileBytes {
		return
	}
	f, err := root.Open(quotaStateFileName)
	if err != nil {
		return
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxQuotaStateFileBytes))
	if err != nil {
		return
	}
	var st persistedQuotaState
	if err := json.Unmarshal(raw, &st); err != nil || st.Version != quotaStateSchemaVersion {
		return
	}
	for i := range st.Quotas {
		snap := st.Quotas[i].Clone()
		if !snap.AgentKind.Valid() || snap.AgentKind == proto.AgentKindNone {
			continue
		}
		nodeID, nerr := normalizeQuotaNodeID(snap.NodeID)
		if nerr != nil {
			continue
		}
		snap.NodeID = nodeID
		key := quotaStoreKey{nodeID: nodeID, agentKind: snap.AgentKind}
		s.putLocked(key, snap)
	}
}

func isValidQuotaNodeID(id string) bool {
	return isValidM5SessionID(id)
}

func normalizeQuotaNodeID(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return defaultQuotaNodeID, nil
	}
	if !isValidQuotaNodeID(trimmed) {
		return "", errors.New("invalid nodeId")
	}
	return trimmed, nil
}

func parseQuotaBoolParam(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "0", "false":
		return false, nil
	case "1", "true":
		return true, nil
	default:
		return false, fmt.Errorf("invalid refresh parameter %q", proto.RedactPreview(raw, 16))
	}
}
