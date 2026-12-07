// Package transport implements isolated, pure-stdlib structured stdio transport
// translators for official vendor CLIs (ACP, Codex app-server, Claude stream-json)
// and a bounded, secret-redacted per-session transcript ring.
//
// N7 HARD INVARIANT: All vendor JSON-RPC / NDJSON keys and schemas stay strictly
// confined inside private parser structs in this package. Every value emitted
// upward uses only canonical AirTTY Agent Protocol v1 types (proto.AgentEvent,
// proto.ApprovalEnvelope) and StructuredEntry.
package transport

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	// MaxLineBytes enforces the hard 1 MiB cap per JSON-RPC / NDJSON stdio line.
	MaxLineBytes = 1 << 20

	// MaxTranscriptEntriesPerSession is the hard ring capacity per session.
	MaxTranscriptEntriesPerSession = 500
	// DefaultTranscriptLimit is used when Snapshot is called with limit <= 0.
	DefaultTranscriptLimit = 100
	// MaxTranscriptFieldBytes caps every redacted body text field in UTF-8 bytes.
	MaxTranscriptFieldBytes = 4096
	// MaxTranscriptTitleBytes caps entry titles in UTF-8 bytes.
	MaxTranscriptTitleBytes = 256
	// MaxTranscriptIDBytes caps session/node/adapter/tool identifiers in UTF-8 bytes.
	MaxTranscriptIDBytes = 128
	// maxTrackedTranscriptSessions bounds distinct sessions retained in memory.
	maxTrackedTranscriptSessions = 256

	// TransportKind identifiers shared across netd IPC and clients.
	TransportPTYHook          = "pty_hook"
	TransportACP              = "acp"
	TransportCodexAppServer   = "codex_app_server"
	TransportClaudeStreamJSON = "claude_stream_json"
)

var (
	ErrLineTooLarge      = errors.New("transport line exceeds 1 MiB limit")
	ErrEmptyLine         = errors.New("empty transport line")
	ErrInvalidUTF8       = errors.New("transport line contains invalid UTF-8")
	ErrMalformedJSON     = errors.New("malformed JSON payload")
	ErrInvalidJSONRPC    = errors.New("invalid JSON-RPC 2.0 envelope")
	ErrMissingRPCID      = errors.New("missing or invalid JSON-RPC request id")
	ErrInvalidParams     = errors.New("missing or invalid transport params")
	ErrUnknownMethod     = errors.New("unknown transport method or event type")
	ErrUnknownUpdateKind = errors.New("unknown transport update kind")
)

// EntryKind enumerates the vendor-neutral structured transcript item kinds.
type EntryKind string

const (
	EntryTurnStart      EntryKind = "turn_start"
	EntryThoughtSummary EntryKind = "thought_summary"
	EntryAssistantText  EntryKind = "assistant_text"
	EntryToolCall       EntryKind = "tool_call"
	EntryToolResult     EntryKind = "tool_result"
	EntryApproval       EntryKind = "approval"
	EntryTurnStop       EntryKind = "turn_stop"
	EntryError          EntryKind = "error"
)

// Valid reports whether k is a canonical EntryKind.
func (k EntryKind) Valid() bool {
	switch k {
	case EntryTurnStart,
		EntryThoughtSummary,
		EntryAssistantText,
		EntryToolCall,
		EntryToolResult,
		EntryApproval,
		EntryTurnStop,
		EntryError:
		return true
	default:
		return false
	}
}

// EntryStatus enumerates the canonical status of a StructuredEntry.
type EntryStatus string

const (
	StatusRunning EntryStatus = "running"
	StatusOK      EntryStatus = "ok"
	StatusDenied  EntryStatus = "denied"
	StatusError   EntryStatus = "error"
	StatusPending EntryStatus = "pending"
)

// Valid reports whether s is a canonical EntryStatus.
func (s EntryStatus) Valid() bool {
	switch s {
	case StatusRunning, StatusOK, StatusDenied, StatusError, StatusPending:
		return true
	default:
		return false
	}
}

// StructuredEntry is the canonical, vendor-neutral transcript timeline item.
// All text fields are secret-redacted and clamped on valid UTF-8 rune boundaries.
type StructuredEntry struct {
	Seq              int64       `json:"seq"`
	SessionID        string      `json:"sessionId"`
	NodeID           string      `json:"nodeId"`
	AdapterID        string      `json:"adapterId"`
	Kind             EntryKind   `json:"kind"`
	Title            string      `json:"title"`
	BodyRedacted     string      `json:"bodyRedacted"`
	ToolName         string      `json:"toolName,omitempty"`
	Status           EntryStatus `json:"status"`
	OccurredAtUnixMs int64       `json:"occurredAtUnixMs"`
}

// Validate checks required fields, enum invariants, UTF-8 validity, and byte bounds.
func (e StructuredEntry) Validate() error {
	if strings.TrimSpace(e.SessionID) == "" {
		return errors.New("sessionId is required")
	}
	if e.Seq < 0 {
		return fmt.Errorf("seq must be non-negative, got %d", e.Seq)
	}
	if !e.Kind.Valid() {
		return fmt.Errorf("invalid entry kind %q", e.Kind)
	}
	if !e.Status.Valid() {
		return fmt.Errorf("invalid entry status %q", e.Status)
	}
	for name, val := range map[string]string{
		"sessionId":    e.SessionID,
		"nodeId":       e.NodeID,
		"adapterId":    e.AdapterID,
		"title":        e.Title,
		"bodyRedacted": e.BodyRedacted,
		"toolName":     e.ToolName,
	} {
		if !utf8.ValidString(val) {
			return fmt.Errorf("%s must be valid UTF-8", name)
		}
		if len(val) > MaxTranscriptFieldBytes {
			return fmt.Errorf("%s exceeds %d byte limit", name, MaxTranscriptFieldBytes)
		}
	}
	if e.OccurredAtUnixMs <= 0 {
		return fmt.Errorf("occurredAtUnixMs must be positive, got %d", e.OccurredAtUnixMs)
	}
	return nil
}

// TranscriptSlice is the bounded wire response returned by TranscriptRing.Snapshot
// and GET /v1/agent/sessions/{sessionId}/transcript.
type TranscriptSlice struct {
	SessionID string            `json:"sessionId"`
	Transport string            `json:"transport"`
	NextSeq   int64             `json:"nextSeq"`
	Truncated bool              `json:"truncated"`
	Entries   []StructuredEntry `json:"entries"`
}

// SessionContext carries local AirTTY session metadata into vendor line parsers.
type SessionContext struct {
	SessionID     string
	WorkspaceID   string
	WorkspaceRoot string
	NodeID        string
	AdapterID     string
	AgentKind     proto.AgentKind
	NowUnixMs     int64
}

func (c SessionContext) effectiveNowMs() int64 {
	if c.NowUnixMs > 0 {
		return c.NowUnixMs
	}
	return time.Now().UTC().UnixMilli()
}

func (c SessionContext) effectiveAgentKind(fallback proto.AgentKind) proto.AgentKind {
	if c.AgentKind.Valid() && c.AgentKind != proto.AgentKindNone {
		return c.AgentKind
	}
	if cand := proto.AgentKind(strings.ToLower(strings.TrimSpace(c.AdapterID))); cand.Valid() && cand != proto.AgentKindNone {
		return cand
	}
	if fallback.Valid() && fallback != proto.AgentKindNone {
		return fallback
	}
	return proto.AgentKindOther
}

func (c SessionContext) effectiveAdapterID(fallback string) string {
	if s := RedactAndClamp(c.AdapterID, MaxTranscriptIDBytes); s != "" {
		return s
	}
	if c.AgentKind.Valid() && c.AgentKind != proto.AgentKindNone {
		return string(c.AgentKind)
	}
	return RedactAndClamp(fallback, MaxTranscriptIDBytes)
}

func (c SessionContext) effectiveSessionID() (string, error) {
	sid := RedactAndClamp(c.SessionID, MaxTranscriptIDBytes)
	if sid == "" {
		return "", errors.New("session context requires sessionId")
	}
	return sid, nil
}

// TranslationResult holds the strictly canonical outputs of translating a single
// vendor stdio JSON-RPC / NDJSON line. Zero vendor keys are exported.
type TranslationResult struct {
	Event           *proto.AgentEvent
	Approval        *proto.ApprovalEnvelope
	Entries         []StructuredEntry
	RPCRequestID    json.RawMessage
	HandshakeMethod string
	ProtocolVersion string
}

// RedactAndClamp scrubs secrets/ANSI/control chars via proto.RedactPreview and
// clamps the resulting string strictly to <= maxBytes on a valid UTF-8 rune boundary.
func RedactAndClamp(raw string, maxBytes int) string {
	if raw == "" || maxBytes <= 0 {
		return ""
	}
	if maxBytes > MaxTranscriptFieldBytes {
		maxBytes = MaxTranscriptFieldBytes
	}
	// Pass maxBytes as maxRunes so RedactPreview never truncates ASCII shorter than
	// maxBytes before UTF-8 byte clamping while redacting across the full input window.
	redacted := proto.RedactPreview(raw, maxBytes)
	return clampUTF8Bytes(redacted, maxBytes)
}

func clampUTF8Bytes(s string, maxBytes int) string {
	if maxBytes <= 0 || s == "" {
		return ""
	}
	if len(s) <= maxBytes && utf8.ValidString(s) {
		return s
	}
	cut := len(s)
	if cut > maxBytes {
		cut = maxBytes
		for cut > 0 && !utf8.RuneStart(s[cut]) {
			cut--
		}
	}
	candidate := s[:cut]
	// Guard against incomplete multi-byte trailing sequence when len(s) == maxBytes.
	for len(candidate) > 0 {
		r, size := utf8.DecodeLastRuneInString(candidate)
		if r == utf8.RuneError && size == 1 {
			candidate = candidate[:len(candidate)-1]
			continue
		}
		break
	}
	return candidate
}

// SanitizeEntry redacts and clamps every text field of e on valid UTF-8 boundaries.
func SanitizeEntry(e StructuredEntry) StructuredEntry {
	out := StructuredEntry{
		Seq:              e.Seq,
		SessionID:        RedactAndClamp(e.SessionID, MaxTranscriptIDBytes),
		NodeID:           RedactAndClamp(e.NodeID, MaxTranscriptIDBytes),
		AdapterID:        RedactAndClamp(e.AdapterID, MaxTranscriptIDBytes),
		Kind:             e.Kind,
		Title:            RedactAndClamp(e.Title, MaxTranscriptTitleBytes),
		BodyRedacted:     RedactAndClamp(e.BodyRedacted, MaxTranscriptFieldBytes),
		ToolName:         RedactAndClamp(e.ToolName, MaxTranscriptIDBytes),
		Status:           e.Status,
		OccurredAtUnixMs: e.OccurredAtUnixMs,
	}
	if out.Seq < 0 {
		out.Seq = 0
	}
	if !out.Kind.Valid() {
		out.Kind = EntryError
	}
	if !out.Status.Valid() {
		out.Status = StatusOK
	}
	if out.OccurredAtUnixMs <= 0 {
		out.OccurredAtUnixMs = time.Now().UTC().UnixMilli()
	}
	return out
}

// EntryFromAgentEvent converts a canonical proto.AgentEvent into a sanitized StructuredEntry.
func EntryFromAgentEvent(ev proto.AgentEvent) StructuredEntry {
	entry := StructuredEntry{
		Seq:              ev.Seq,
		SessionID:        ev.SessionID,
		NodeID:           ev.NodeID,
		AdapterID:        string(ev.AgentKind),
		BodyRedacted:     ev.SummaryRedacted,
		OccurredAtUnixMs: ev.OccurredAtUnixMs,
	}

	switch ev.Kind {
	case proto.EventSessionStarted:
		entry.Kind = EntryTurnStart
		entry.Status = StatusRunning
		entry.Title = "Session started"
	case proto.EventTurnWorking:
		entry.Status = StatusRunning
		switch ev.TurnState {
		case proto.TurnStateToolRunning:
			entry.Kind = EntryToolCall
			entry.Title = "Tool running"
		case proto.TurnStateThinking:
			entry.Kind = EntryThoughtSummary
			entry.Title = "Thinking"
		default:
			entry.Kind = EntryAssistantText
			entry.Title = "Working"
		}
	case proto.EventApprovalRequested:
		entry.Kind = EntryApproval
		entry.Status = StatusPending
		entry.Title = "Approval requested"
		if ev.Approval != nil {
			entry.ToolName = ev.Approval.ToolName
			if strings.TrimSpace(ev.Approval.CommandPreviewRedacted) != "" {
				entry.BodyRedacted = ev.Approval.CommandPreviewRedacted
			}
			if entry.ToolName != "" {
				entry.Title = "Approval requested: " + entry.ToolName
			}
		}
	case proto.EventApprovalResolved:
		entry.Kind = EntryApproval
		entry.Status = StatusDenied
		entry.Title = "Approval resolved"
		if ev.Approval != nil {
			entry.ToolName = ev.Approval.ToolName
			entry.Title = "Approval " + string(ev.Approval.Status)
			if ev.Approval.Status == proto.ApprovalApproved || ev.Approval.Status == proto.ApprovalAutoApproved {
				entry.Status = StatusOK
			}
			if strings.TrimSpace(entry.BodyRedacted) == "" {
				entry.BodyRedacted = ev.Approval.CommandPreviewRedacted
			}
		}
	case proto.EventTurnCompleted:
		entry.Kind = EntryTurnStop
		entry.Status = StatusOK
		entry.Title = "Turn completed"
	case proto.EventTurnFailed:
		entry.Kind = EntryError
		entry.Status = StatusError
		entry.Title = "Turn failed"
	default:
		entry.Kind = EntryError
		entry.Status = StatusError
		entry.Title = "Agent event"
	}

	return SanitizeEntry(entry)
}

type sessionTranscriptRing struct {
	entries   []StructuredEntry
	head      int
	count     int
	nextSeq   int64
	transport string
	updatedAt int64
}

// TranscriptRing stores bounded, redacted per-session StructuredEntry rings safely
// across concurrent goroutines (max 500 entries per session).
type TranscriptRing struct {
	mu            sync.RWMutex
	maxPerSession int
	maxSessions   int
	sessions      map[string]*sessionTranscriptRing
}

// NewTranscriptRing constructs a TranscriptRing with capacity clamped to 1..500
// (defaulting to 500 when maxPerSession <= 0).
func NewTranscriptRing(maxPerSession int) *TranscriptRing {
	if maxPerSession <= 0 || maxPerSession > MaxTranscriptEntriesPerSession {
		maxPerSession = MaxTranscriptEntriesPerSession
	}
	return &TranscriptRing{
		maxPerSession: maxPerSession,
		maxSessions:   maxTrackedTranscriptSessions,
		sessions:      make(map[string]*sessionTranscriptRing),
	}
}

func normalizeTransportName(t string) string {
	switch strings.ToLower(strings.TrimSpace(t)) {
	case TransportACP:
		return TransportACP
	case TransportCodexAppServer:
		return TransportCodexAppServer
	case TransportClaudeStreamJSON:
		return TransportClaudeStreamJSON
	default:
		return TransportPTYHook
	}
}

// SetSessionTransport records the active transport label for sessionID.
func (r *TranscriptRing) SetSessionTransport(sessionID, transportKind string) {
	if r == nil {
		return
	}
	sid := RedactAndClamp(sessionID, MaxTranscriptIDBytes)
	if sid == "" {
		return
	}
	norm := normalizeTransportName(transportKind)
	r.mu.Lock()
	defer r.mu.Unlock()
	sr := r.getOrCreateLocked(sid, time.Now().UTC().UnixMilli())
	sr.transport = norm
}

// Append sanitizes e, assigns the next monotonic per-session sequence number, and
// pushes it into the bounded ring for e.SessionID (evicting the oldest entry past capacity).
func (r *TranscriptRing) Append(e StructuredEntry) StructuredEntry {
	if r == nil {
		return StructuredEntry{}
	}
	clean := SanitizeEntry(e)
	if clean.SessionID == "" {
		return StructuredEntry{}
	}
	r.mu.Lock()
	defer r.mu.Unlock()

	sr := r.getOrCreateLocked(clean.SessionID, clean.OccurredAtUnixMs)
	sr.nextSeq++
	clean.Seq = sr.nextSeq
	sr.updatedAt = clean.OccurredAtUnixMs

	if sr.count == len(sr.entries) {
		sr.entries[sr.head] = clean
		sr.head = (sr.head + 1) % len(sr.entries)
	} else {
		idx := (sr.head + sr.count) % len(sr.entries)
		sr.entries[idx] = clean
		sr.count++
	}
	return clean
}

// Snapshot returns up to limit entries (clamped to 1..500, default 100) for sessionID
// with seq > sinceSeq, along with nextSeq and truncated indicating ring eviction/reset.
func (r *TranscriptRing) Snapshot(sessionID string, sinceSeq int64, limit int) TranscriptSlice {
	sid := RedactAndClamp(sessionID, MaxTranscriptIDBytes)
	if sinceSeq < 0 {
		sinceSeq = 0
	}
	if limit <= 0 {
		limit = DefaultTranscriptLimit
	}
	if limit > MaxTranscriptEntriesPerSession {
		limit = MaxTranscriptEntriesPerSession
	}
	res := TranscriptSlice{
		SessionID: sid,
		Transport: TransportPTYHook,
		NextSeq:   sinceSeq,
		Truncated: false,
		Entries:   []StructuredEntry{},
	}
	if r == nil || sid == "" {
		return res
	}

	r.mu.RLock()
	defer r.mu.RUnlock()

	sr, ok := r.sessions[sid]
	if !ok {
		if sinceSeq > 0 {
			res.Truncated = true
		}
		res.NextSeq = 0
		return res
	}
	if sr.transport != "" {
		res.Transport = sr.transport
	}
	if sr.count == 0 {
		if sinceSeq > sr.nextSeq {
			res.Truncated = true
			res.NextSeq = 0
		}
		return res
	}

	effectiveSince := sinceSeq
	oldestSeq := sr.entries[sr.head].Seq
	if sinceSeq > sr.nextSeq {
		// Cursor is ahead of current ring (e.g. daemon restart); reset client cleanly.
		res.Truncated = true
		effectiveSince = 0
		res.NextSeq = 0
	} else if oldestSeq-1 > sinceSeq {
		res.Truncated = true
	}

	capHint := limit
	if sr.count < capHint {
		capHint = sr.count
	}
	out := make([]StructuredEntry, 0, capHint)
	for i := 0; i < sr.count; i++ {
		idx := (sr.head + i) % len(sr.entries)
		item := sr.entries[idx]
		if item.Seq <= effectiveSince {
			continue
		}
		out = append(out, item)
		res.NextSeq = item.Seq
		if len(out) >= limit {
			break
		}
	}
	res.Entries = out
	return res
}

func (r *TranscriptRing) getOrCreateLocked(sid string, nowMs int64) *sessionTranscriptRing {
	if sr, ok := r.sessions[sid]; ok {
		return sr
	}
	for len(r.sessions) >= r.maxSessions {
		var oldestID string
		var oldestTime int64
		first := true
		for id, sr := range r.sessions {
			if first || sr.updatedAt < oldestTime {
				oldestID = id
				oldestTime = sr.updatedAt
				first = false
			}
		}
		if first {
			break
		}
		delete(r.sessions, oldestID)
	}
	sr := &sessionTranscriptRing{
		entries:   make([]StructuredEntry, r.maxPerSession),
		transport: TransportPTYHook,
		updatedAt: nowMs,
	}
	r.sessions[sid] = sr
	return sr
}

// --- Shared strict NDJSON / JSON-RPC framing helpers ---

func validateLineBytes(line []byte) ([]byte, error) {
	if len(line) > MaxLineBytes {
		return nil, fmt.Errorf("%w (%d > %d bytes)", ErrLineTooLarge, len(line), MaxLineBytes)
	}
	trimmed := bytes.TrimSpace(line)
	if len(trimmed) == 0 {
		return nil, ErrEmptyLine
	}
	if !utf8.Valid(trimmed) {
		return nil, ErrInvalidUTF8
	}
	if trimmed[0] != '{' {
		return nil, fmt.Errorf("%w: expected JSON object", ErrMalformedJSON)
	}
	return trimmed, nil
}

func decodeSingleJSONObject(raw []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("%w: %v", ErrMalformedJSON, err)
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return fmt.Errorf("%w: unexpected trailing tokens", ErrMalformedJSON)
	}
	return nil
}

// readBoundedLine reads one '\n'-delimited line from br, failing immediately if the
// line exceeds MaxLineBytes without buffering arbitrary memory.
func readBoundedLine(br *bufio.Reader) ([]byte, error) {
	var buf []byte
	for {
		chunk, err := br.ReadSlice('\n')
		if len(buf)+len(chunk) > MaxLineBytes {
			// Fail closed immediately without draining an unbounded unterminated stream.
			return nil, ErrLineTooLarge
		}
		buf = append(buf, chunk...)
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if err != nil {
			if errors.Is(err, io.EOF) && len(buf) > 0 {
				return buf, nil
			}
			return nil, err
		}
		return buf, nil
	}
}

// validateRPCID verifies a JSON-RPC 2.0 request id is strictly a non-empty string
// (<= 128 bytes, no control characters) or a finite JSON number literal.
func validateRPCID(raw json.RawMessage) (json.RawMessage, string, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil, "", ErrMissingRPCID
	}
	switch trimmed[0] {
	case '"':
		var s string
		if err := json.Unmarshal(trimmed, &s); err != nil {
			return nil, "", fmt.Errorf("%w: invalid string id", ErrMissingRPCID)
		}
		if strings.TrimSpace(s) == "" || len(s) > MaxTranscriptIDBytes || !utf8.ValidString(s) {
			return nil, "", fmt.Errorf("%w: empty or oversize string id", ErrMissingRPCID)
		}
		for _, r := range s {
			if r < 0x20 || r == 0x7f {
				return nil, "", fmt.Errorf("%w: control character in id", ErrMissingRPCID)
			}
		}
		canonical, err := json.Marshal(s)
		if err != nil {
			return nil, "", ErrMissingRPCID
		}
		return json.RawMessage(canonical), s, nil
	case '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9':
		if len(trimmed) > 32 {
			return nil, "", fmt.Errorf("%w: numeric id too long", ErrMissingRPCID)
		}
		if n, err := strconv.ParseInt(string(trimmed), 10, 64); err == nil {
			lit := strconv.FormatInt(n, 10)
			return json.RawMessage(lit), lit, nil
		}
		return nil, "", fmt.Errorf("%w: numeric id must be an integer", ErrMissingRPCID)
	default:
		return nil, "", fmt.Errorf("%w: id must be string or integer", ErrMissingRPCID)
	}
}

func marshalRPCIDValue(id any) (json.RawMessage, error) {
	raw, err := json.Marshal(id)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrMissingRPCID, err)
	}
	canon, _, err := validateRPCID(raw)
	return canon, err
}

func mustObjectParams(raw json.RawMessage) ([]byte, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || trimmed[0] != '{' {
		return nil, fmt.Errorf("%w: expected JSON object params", ErrInvalidParams)
	}
	return trimmed, nil
}

func newCanonicalEventID(prefix string) string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("%s-%d", prefix, time.Now().UTC().UnixNano())
	}
	return prefix + "-" + hex.EncodeToString(b[:])
}

func policyTierRank(tier proto.PolicyTier) int {
	switch tier {
	case proto.PolicyTierCEscalate:
		return 3
	case proto.PolicyTierBAsk:
		return 2
	case proto.PolicyTierAAuto:
		return 1
	default:
		return 3 // fail closed on unknown tier
	}
}

func isStricterVerdict(cand, cur agent.PolicyVerdict) bool {
	cr, br := policyTierRank(cand.Tier), policyTierRank(cur.Tier)
	if cr != br {
		return cr > br
	}
	if cand.RiskLevel.Rank() != cur.RiskLevel.Rank() {
		return cand.RiskLevel.Rank() > cur.RiskLevel.Rank()
	}
	return !cand.AllowAuto && cur.AllowAuto
}

func buildCanonicalApproval(
	sctx SessionContext,
	agentKind proto.AgentKind,
	approvalID string,
	toolNames []string,
	actionKind string,
	policyCommand string,
	previewCommand string,
	rawTargetPaths []string,
	nowMs int64,
) (*proto.ApprovalEnvelope, error) {
	sid, err := sctx.effectiveSessionID()
	if err != nil {
		return nil, err
	}
	cleanTools := make([]string, 0, len(toolNames))
	seenTool := make(map[string]struct{}, len(toolNames))
	for _, tn := range toolNames {
		ct := RedactAndClamp(tn, MaxTranscriptIDBytes)
		if ct == "" {
			continue
		}
		key := strings.ToLower(ct)
		if _, dup := seenTool[key]; dup {
			continue
		}
		seenTool[key] = struct{}{}
		cleanTools = append(cleanTools, ct)
	}
	if len(cleanTools) == 0 {
		return nil, fmt.Errorf("%w: missing tool name for approval", ErrInvalidParams)
	}

	// Collect raw untruncated candidate target paths so long paths
	// (e.g. /ws/<500B>/../../.ssh/authorized_keys) never lose their suffix
	// before PolicyEngine checks isSecretPath / isOutsideWorkspace (N8).
	evalPaths := make([]string, 0, len(rawTargetPaths))
	firstDisplayPath := ""
	for _, rp := range rawTargetPaths {
		if strings.TrimSpace(rp) == "" {
			continue
		}
		evalPaths = append(evalPaths, rp)
		if firstDisplayPath == "" {
			firstDisplayPath = rp
		}
	}
	if len(evalPaths) == 0 {
		evalPaths = []string{""}
	}

	// Evaluate every (toolName, rawTargetPath) pair and retain the strictest verdict
	// so neither an understated ToolName nor a secondary target path can downgrade Tier C.
	pe := agent.NewPolicyEngine()
	var (
		strictest     agent.PolicyVerdict
		winningTool   = cleanTools[0]
		winningTarget = firstDisplayPath
		hasVerdict    bool
	)
	for _, tn := range cleanTools {
		for _, rp := range evalPaths {
			v := pe.Evaluate(tn, policyCommand, rp, sctx.WorkspaceRoot, nil)
			if !hasVerdict || isStricterVerdict(v, strictest) {
				strictest = v
				winningTool = tn
				if rp != "" {
					winningTarget = rp
				}
				hasVerdict = true
			}
		}
	}

	cleanAction := RedactAndClamp(actionKind, 64)
	cleanTarget := RedactAndClamp(winningTarget, 512)
	preview := proto.RedactPreview(previewCommand, proto.DefaultMaxPreviewRunes)

	cleanID := RedactAndClamp(approvalID, MaxTranscriptIDBytes)
	if cleanID == "" {
		cleanID = newCanonicalEventID("apr")
	}
	env := &proto.ApprovalEnvelope{
		ApprovalID:             cleanID,
		SessionID:              sid,
		WorkspaceID:            RedactAndClamp(sctx.WorkspaceID, MaxTranscriptIDBytes),
		NodeID:                 RedactAndClamp(sctx.NodeID, MaxTranscriptIDBytes),
		AgentKind:              agentKind,
		ToolName:               winningTool,
		ActionKind:             cleanAction,
		CommandPreviewRedacted: preview,
		TargetPath:             cleanTarget,
		RiskLevel:              strictest.RiskLevel,
		PolicyTier:             strictest.Tier,
		PolicyRuleID:           strictest.RuleID,
		Status:                 proto.ApprovalPending,
		CreatedAtUnixMs:        nowMs,
		ExpiresAtUnixMs:        nowMs + proto.DefaultApprovalTTLMs,
	}
	if err := env.Validate(); err != nil {
		return nil, fmt.Errorf("invalid canonical approval envelope: %w", err)
	}
	return env, nil
}
