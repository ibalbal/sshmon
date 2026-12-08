package agent

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

// QuotaSource identifies the compliant data source that produced a QuotaSnapshot.
type QuotaSource string

const (
	QuotaSourceOfficialHook      QuotaSource = "official_hook"
	QuotaSourceCLIStatusLine     QuotaSource = "cli_status_line"
	QuotaSourceLocalSessionLog   QuotaSource = "local_session_log"
	QuotaSourceRemoteSessionLog  QuotaSource = "remote_session_log"
	QuotaSourceTerminalUsage     QuotaSource = "terminal_usage"
	QuotaSourceTerminalRateLimit QuotaSource = "terminal_rate_limit"
	QuotaSourceUnknown           QuotaSource = "unknown"
)

// Valid reports whether s is a recognized QuotaSource value.
func (s QuotaSource) Valid() bool {
	switch s {
	case QuotaSourceOfficialHook,
		QuotaSourceCLIStatusLine,
		QuotaSourceLocalSessionLog,
		QuotaSourceRemoteSessionLog,
		QuotaSourceTerminalUsage,
		QuotaSourceTerminalRateLimit,
		QuotaSourceUnknown:
		return true
	default:
		return false
	}
}

const (
	FiveHourWindowMinutes = 300
	WeeklyWindowMinutes   = 10080

	MaxCodexTailBytes   = 256 * 1024
	MaxQuotaTextBytes   = 64 * 1024
	maxCodexWalkDepth   = 6
	maxCodexWalkEntries = 4096
	maxCodexCandidates  = 8
	maxRelativeSeconds  = int64(366 * 86400)

	DefaultQuotaStaleTTLMs int64 = 30 * 60 * 1000
)

// QuotaWindow represents a rolling quota window (5-hour or 7-day weekly)
// stored as remaining capacity (0.0...1.0). Wire-compatible with Swift AgentQuotaWindow.
type QuotaWindow struct {
	WindowMinutes     int     `json:"windowMinutes"`
	RemainingFraction float64 `json:"remainingFraction"`
	ResetAtUnixMs     *int64  `json:"resetAtUnixMs,omitempty"`
}

// NewQuotaWindow constructs a validated QuotaWindow or returns nil when invalid.
func NewQuotaWindow(windowMinutes int, remainingFraction float64, resetAtUnixMs *int64) *QuotaWindow {
	if windowMinutes <= 0 || math.IsNaN(remainingFraction) || math.IsInf(remainingFraction, 0) {
		return nil
	}
	clamped := clampUnit(remainingFraction)
	var resetCopy *int64
	if resetAtUnixMs != nil && *resetAtUnixMs > 0 {
		v := *resetAtUnixMs
		resetCopy = &v
	}
	return &QuotaWindow{
		WindowMinutes:     windowMinutes,
		RemainingFraction: clamped,
		ResetAtUnixMs:     resetCopy,
	}
}

// QuotaWindowFromUsedPercent safely converts a used percentage (0...100) into remaining capacity.
func QuotaWindowFromUsedPercent(usedPercent float64, windowMinutes int, resetAtUnixMs *int64) *QuotaWindow {
	if math.IsNaN(usedPercent) || math.IsInf(usedPercent, 0) {
		return nil
	}
	return NewQuotaWindow(windowMinutes, 1.0-(usedPercent/100.0), resetAtUnixMs)
}

// QuotaWindowFromRemainingPercent safely converts a remaining percentage (0...100) into a QuotaWindow.
func QuotaWindowFromRemainingPercent(remainingPercent float64, windowMinutes int, resetAtUnixMs *int64) *QuotaWindow {
	if math.IsNaN(remainingPercent) || math.IsInf(remainingPercent, 0) {
		return nil
	}
	return NewQuotaWindow(windowMinutes, remainingPercent/100.0, resetAtUnixMs)
}

func (w QuotaWindow) RemainingPercent() int {
	if math.IsNaN(w.RemainingFraction) || math.IsInf(w.RemainingFraction, 0) {
		return 0
	}
	p := int(math.Round(clampUnit(w.RemainingFraction) * 100.0))
	if p < 0 {
		return 0
	}
	if p > 100 {
		return 100
	}
	return p
}

func (w QuotaWindow) UsedPercent() int  { return 100 - w.RemainingPercent() }
func (w QuotaWindow) IsExhausted() bool { return w.RemainingPercent() <= 0 }

func (w *QuotaWindow) clone() *QuotaWindow {
	if w == nil {
		return nil
	}
	return NewQuotaWindow(w.WindowMinutes, w.RemainingFraction, w.ResetAtUnixMs)
}

// QuotaSnapshot is the canonical dual-window quota payload shared with Swift AgentQuotaSnapshot.
type QuotaSnapshot struct {
	AgentKind              proto.AgentKind `json:"agentKind"`
	ModelName              string          `json:"modelName"`
	ContextUsedTokens      *int            `json:"contextUsedTokens,omitempty"`
	ContextLimitTokens     *int            `json:"contextLimitTokens,omitempty"`
	RemainingFraction      *float64        `json:"remainingFraction,omitempty"`
	RateLimitResetAtUnixMs *int64          `json:"rateLimitResetAtUnixMs,omitempty"`
	SessionCostUSD         *float64        `json:"sessionCostUSD,omitempty"`
	SourceLabel            string          `json:"sourceLabel"`
	UpdatedAtUnixMs        int64           `json:"updatedAtUnixMs"`
	FiveHour               *QuotaWindow    `json:"fiveHour,omitempty"`
	Weekly                 *QuotaWindow    `json:"weekly,omitempty"`
	Source                 QuotaSource     `json:"source"`
	NodeID                 string          `json:"nodeId,omitempty"`
}

// Normalize clamps out-of-range numeric fields, rejects NaN/Inf, and trims labels.
func (s *QuotaSnapshot) Normalize() {
	if s == nil {
		return
	}
	s.ModelName = strings.TrimSpace(s.ModelName)
	s.SourceLabel = strings.TrimSpace(s.SourceLabel)
	s.NodeID = strings.TrimSpace(s.NodeID)
	if !s.Source.Valid() {
		s.Source = QuotaSourceUnknown
	}
	if s.ContextUsedTokens != nil && *s.ContextUsedTokens < 0 {
		zero := 0
		s.ContextUsedTokens = &zero
	}
	if s.ContextLimitTokens != nil && *s.ContextLimitTokens <= 0 {
		s.ContextLimitTokens = nil
	}
	if s.RemainingFraction != nil {
		v := *s.RemainingFraction
		if math.IsNaN(v) || math.IsInf(v, 0) {
			s.RemainingFraction = nil
		} else {
			c := clampUnit(v)
			s.RemainingFraction = &c
		}
	} else if s.ContextUsedTokens != nil && s.ContextLimitTokens != nil && *s.ContextLimitTokens > 0 {
		c := clampUnit(1.0 - float64(*s.ContextUsedTokens)/float64(*s.ContextLimitTokens))
		s.RemainingFraction = &c
	}
	if s.RateLimitResetAtUnixMs != nil && *s.RateLimitResetAtUnixMs <= 0 {
		s.RateLimitResetAtUnixMs = nil
	}
	if s.SessionCostUSD != nil {
		v := *s.SessionCostUSD
		if math.IsNaN(v) || math.IsInf(v, 0) {
			s.SessionCostUSD = nil
		} else if v < 0 {
			zero := 0.0
			s.SessionCostUSD = &zero
		}
	}
	if s.FiveHour != nil {
		s.FiveHour = s.FiveHour.clone()
	}
	if s.Weekly != nil {
		s.Weekly = s.Weekly.clone()
	}
}

// Clone returns a deep copy of the snapshot so callers cannot race on pointer fields.
func (s *QuotaSnapshot) Clone() *QuotaSnapshot {
	if s == nil {
		return nil
	}
	cp := *s
	cp.ContextUsedTokens = cloneIntPtr(s.ContextUsedTokens)
	cp.ContextLimitTokens = cloneIntPtr(s.ContextLimitTokens)
	cp.RemainingFraction = cloneFloatPtr(s.RemainingFraction)
	cp.RateLimitResetAtUnixMs = cloneInt64Ptr(s.RateLimitResetAtUnixMs)
	cp.SessionCostUSD = cloneFloatPtr(s.SessionCostUSD)
	cp.FiveHour = s.FiveHour.clone()
	cp.Weekly = s.Weekly.clone()
	cp.Normalize()
	return &cp
}

// MergeQuotaSnapshot merges non-nil/non-empty fields of next onto prev without wiping untouched windows.
func MergeQuotaSnapshot(prev, next *QuotaSnapshot) *QuotaSnapshot {
	if next == nil {
		return prev.Clone()
	}
	n := next.Clone()
	if prev == nil || prev.AgentKind != n.AgentKind {
		return n
	}
	p := prev.Clone()
	if n.ModelName == "" {
		n.ModelName = p.ModelName
	}
	if n.ContextUsedTokens == nil {
		n.ContextUsedTokens = p.ContextUsedTokens
	}
	if n.ContextLimitTokens == nil {
		n.ContextLimitTokens = p.ContextLimitTokens
	}
	if n.RemainingFraction == nil {
		n.RemainingFraction = p.RemainingFraction
	}
	if n.RateLimitResetAtUnixMs == nil {
		n.RateLimitResetAtUnixMs = p.RateLimitResetAtUnixMs
	}
	if n.SessionCostUSD == nil {
		n.SessionCostUSD = p.SessionCostUSD
	}
	if n.SourceLabel == "" {
		n.SourceLabel = p.SourceLabel
	}
	if p.UpdatedAtUnixMs > n.UpdatedAtUnixMs {
		n.UpdatedAtUnixMs = p.UpdatedAtUnixMs
	}
	if n.FiveHour == nil {
		n.FiveHour = p.FiveHour
	}
	if n.Weekly == nil {
		n.Weekly = p.Weekly
	}
	if n.Source == QuotaSourceUnknown || n.Source == "" {
		n.Source = p.Source
	}
	if n.NodeID == "" {
		n.NodeID = p.NodeID
	}
	n.Normalize()
	return n
}

func (s QuotaSnapshot) HasRateLimitWindows() bool {
	return s.FiveHour != nil || s.Weekly != nil
}

func (s QuotaSnapshot) IsAnyWindowExhausted() bool {
	return (s.FiveHour != nil && s.FiveHour.IsExhausted()) ||
		(s.Weekly != nil && s.Weekly.IsExhausted())
}

func (s QuotaSnapshot) ExhaustedReason() string {
	if s.FiveHour != nil && s.FiveHour.IsExhausted() {
		return "five_hour_limit"
	}
	if s.Weekly != nil && s.Weekly.IsExhausted() {
		return "weekly_limit"
	}
	if s.Source == QuotaSourceTerminalRateLimit {
		return "rate_limit"
	}
	return ""
}

// ReadLatestCodexQuota reads the most recently modified Codex CLI rollout JSONL log
// under <codexHome>/sessions/ using a bounded 256 KiB tail read and strict symlink isolation.
// Returns (nil, nil) cleanly when no sessions directory or rate_limits record exists.
func ReadLatestCodexQuota(codexHome string) (*QuotaSnapshot, error) {
	home := strings.TrimSpace(codexHome)
	if home == "" {
		if env := strings.TrimSpace(os.Getenv("CODEX_HOME")); env != "" {
			home = env
		} else {
			userHome, err := os.UserHomeDir()
			if err != nil || userHome == "" {
				return nil, nil
			}
			home = filepath.Join(userHome, ".codex")
		}
	}

	sessionsDir := filepath.Join(home, "sessions")
	if _, err := os.Lstat(sessionsDir); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}

	realHome, err := filepath.EvalSymlinks(home)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	realSessions, err := filepath.EvalSymlinks(sessionsDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	if !isPathWithin(realSessions, realHome) {
		return nil, fmt.Errorf("codex sessions path escapes codexHome")
	}

	root, err := os.OpenRoot(realSessions)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	defer root.Close()

	candidates := collectCodexJSONLCandidates(root)
	for i := 0; i < len(candidates) && i < maxCodexCandidates; i++ {
		c := candidates[i]
		tail, trimmedStart, mtimeMs, err := readBoundedTailFromRoot(root, c.relPath, MaxCodexTailBytes)
		if err != nil || len(tail) == 0 {
			continue
		}
		if snap := scanCodexJSONLTail(tail, trimmedStart, mtimeMs); snap != nil {
			return snap, nil
		}
	}
	return nil, nil
}

type codexCandidate struct {
	relPath string
	modTime time.Time
}

func collectCodexJSONLCandidates(root *os.Root) []codexCandidate {
	type dirItem struct {
		rel   string
		depth int
	}
	stack := []dirItem{{rel: ".", depth: 0}}
	var out []codexCandidate
	visited := 0
	rootFS := root.FS()

	for len(stack) > 0 && visited < maxCodexWalkEntries {
		cur := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		entries, err := fs.ReadDir(rootFS, cur.rel)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if visited >= maxCodexWalkEntries {
				break
			}
			visited++
			name := entry.Name()
			if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) {
				continue
			}
			typ := entry.Type()
			if typ&fs.ModeSymlink != 0 {
				continue
			}
			rel := name
			if cur.rel != "." {
				rel = path.Join(cur.rel, name)
			}
			if typ.IsDir() {
				if cur.depth < maxCodexWalkDepth {
					stack = append(stack, dirItem{rel: rel, depth: cur.depth + 1})
				}
				continue
			}
			if !strings.HasSuffix(name, ".jsonl") {
				continue
			}
			info, err := root.Lstat(rel)
			if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
				continue
			}
			out = append(out, codexCandidate{relPath: rel, modTime: info.ModTime()})
		}
	}

	sort.Slice(out, func(i, j int) bool {
		if !out[i].modTime.Equal(out[j].modTime) {
			return out[i].modTime.After(out[j].modTime)
		}
		return out[i].relPath > out[j].relPath
	})
	return out
}

func readBoundedTailFromRoot(root *os.Root, relPath string, maxBytes int64) ([]byte, bool, int64, error) {
	f, err := root.Open(relPath)
	if err != nil {
		return nil, false, 0, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Size() <= 0 {
		return nil, false, 0, err
	}
	var offset int64
	trimmedStart := false
	if st.Size() > maxBytes {
		offset = st.Size() - maxBytes
		trimmedStart = true
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return nil, false, 0, err
		}
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes))
	if err != nil {
		return nil, false, 0, err
	}
	return data, trimmedStart, st.ModTime().UnixMilli(), nil
}

func scanCodexJSONLTail(data []byte, dropPartialFirstLine bool, fallbackUpdatedMs int64) *QuotaSnapshot {
	if dropPartialFirstLine {
		if nl := bytes.IndexByte(data, '\n'); nl >= 0 {
			data = data[nl+1:]
		}
	}
	cursor := len(data)
	needle := []byte("rate_limits")
	for cursor > 0 {
		nl := bytes.LastIndexByte(data[:cursor], '\n')
		lineStart := nl + 1
		line := bytes.TrimSpace(data[lineStart:cursor])
		if len(line) > 0 && bytes.Contains(line, needle) {
			if snap := ParseCodexQuotaJSONLLine(line, fallbackUpdatedMs); snap != nil {
				return snap
			}
		}
		if nl < 0 {
			break
		}
		cursor = nl
	}
	return nil
}

// ParseCodexQuotaJSONLLine parses a single Codex CLI JSONL line into a QuotaSnapshot.
func ParseCodexQuotaJSONLLine(line []byte, fallbackUpdatedMs int64) *QuotaSnapshot {
	if len(line) == 0 || len(line) > MaxCodexTailBytes {
		return nil
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(line, &raw); err != nil || raw == nil {
		return nil
	}
	payload := decodeJSONObject(raw["payload"])
	info := decodeJSONObject(payload["info"])
	if info == nil {
		info = decodeJSONObject(raw["info"])
	}
	rateLimits := decodeJSONObject(payload["rate_limits"])
	if rateLimits == nil {
		rateLimits = decodeJSONObject(info["rate_limits"])
	}
	if rateLimits == nil {
		rateLimits = decodeJSONObject(raw["rate_limits"])
	}
	if rateLimits == nil {
		return nil
	}

	updatedMs := fallbackUpdatedMs
	if updatedMs <= 0 {
		updatedMs = time.Now().UnixMilli()
	}
	if ts := parseFlexibleTimestampMs(raw["timestamp"]); ts != nil {
		updatedMs = *ts
	} else if ts := parseFlexibleTimestampMs(payload["timestamp"]); ts != nil {
		updatedMs = *ts
	}

	var fiveHour, weekly *QuotaWindow
	if primary := decodeJSONObject(rateLimits["primary"]); primary != nil {
		if win := parseJSONQuotaWindow(primary, FiveHourWindowMinutes, updatedMs); win != nil {
			if win.WindowMinutes >= 1440 {
				weekly = win
			} else {
				fiveHour = win
			}
		}
	}
	if secondary := decodeJSONObject(rateLimits["secondary"]); secondary != nil {
		if win := parseJSONQuotaWindow(secondary, WeeklyWindowMinutes, updatedMs); win != nil {
			if win.WindowMinutes < 1440 && fiveHour == nil {
				fiveHour = win
			} else {
				weekly = win
			}
		}
	}
	if fiveHour == nil && weekly == nil {
		return nil
	}

	modelName := firstJSONString(payload["model"], info["model"], raw["model"])
	ctxLimit := parsePositiveJSONInt(info["model_context_window"])
	ctxUsed := parseCodexTokenUsage(info["last_token_usage"])
	if ctxUsed == nil {
		ctxUsed = parseCodexTokenUsage(info["total_token_usage"])
	}
	var rateResetMs *int64
	if fiveHour != nil && fiveHour.IsExhausted() && fiveHour.ResetAtUnixMs != nil {
		rateResetMs = cloneInt64Ptr(fiveHour.ResetAtUnixMs)
	} else if weekly != nil && weekly.IsExhausted() && weekly.ResetAtUnixMs != nil {
		rateResetMs = cloneInt64Ptr(weekly.ResetAtUnixMs)
	}

	snap := &QuotaSnapshot{
		AgentKind:              proto.AgentKindCodex,
		ModelName:              modelName,
		ContextUsedTokens:      ctxUsed,
		ContextLimitTokens:     ctxLimit,
		RateLimitResetAtUnixMs: rateResetMs,
		SourceLabel:            "codex-jsonl",
		UpdatedAtUnixMs:        updatedMs,
		FiveHour:               fiveHour,
		Weekly:                 weekly,
		Source:                 QuotaSourceLocalSessionLog,
	}
	snap.Normalize()
	return snap
}

// ParseClaudeHookQuota parses an official Claude Code hook or statusLine JSON payload.
// Returns (nil, nil) when the JSON object is valid but carries no quota/context/cost/model data.
func ParseClaudeHookQuota(rawJSON []byte) (*QuotaSnapshot, error) {
	if len(rawJSON) > MaxQuotaTextBytes {
		return nil, fmt.Errorf("claude hook payload exceeds %d byte limit", MaxQuotaTextBytes)
	}
	trimmed := bytes.TrimSpace(rawJSON)
	if len(trimmed) == 0 {
		return nil, errors.New("empty claude hook payload")
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return nil, fmt.Errorf("invalid claude hook json: %w", err)
	}
	if obj == nil {
		return nil, errors.New("claude hook payload must be a json object")
	}

	var modelName string
	if modelObj := decodeJSONObject(obj["model"]); modelObj != nil {
		modelName = firstJSONString(modelObj["display_name"], modelObj["id"])
	} else {
		modelName = firstJSONString(obj["model"])
	}

	var ctxUsed, ctxLimit *int
	var remFrac *float64
	if cw := decodeJSONObject(obj["context_window"]); cw != nil {
		ctxLimit = parsePositiveJSONInt(cw["context_window_size"])
		inTok := parseNonNegativeJSONInt(cw["total_input_tokens"])
		outTok := parseNonNegativeJSONInt(cw["total_output_tokens"])
		if inTok != nil || outTok != nil {
			sum := safeAddNonNeg(inTok, outTok)
			ctxUsed = &sum
		} else if cur := decodeJSONObject(cw["current_usage"]); cur != nil {
			if u := parseClaudeCurrentUsage(cur); u != nil {
				ctxUsed = u
			}
		}
		if rp := parseFiniteJSONFloat(cw["remaining_percentage"]); rp != nil {
			f := clampUnit(*rp / 100.0)
			remFrac = &f
		} else if up := parseFiniteJSONFloat(cw["used_percentage"]); up != nil {
			f := clampUnit(1.0 - *up/100.0)
			remFrac = &f
		}
	}

	var costUSD *float64
	if cost := decodeJSONObject(obj["cost"]); cost != nil {
		if total := parseFiniteJSONFloat(cost["total_cost_usd"]); total != nil {
			v := math.Max(0, *total)
			costUSD = &v
		}
	}

	updatedMs := time.Now().UnixMilli()
	for _, k := range []string{"updatedAtUnixMs", "updated_at_unix_ms", "timestamp"} {
		if ts := parseFlexibleTimestampMs(obj[k]); ts != nil {
			updatedMs = *ts
			break
		}
	}

	var fiveHour, weekly *QuotaWindow
	if rl := decodeJSONObject(obj["rate_limits"]); rl != nil {
		if fh := decodeJSONObject(rl["five_hour"]); fh != nil {
			fiveHour = parseJSONQuotaWindow(fh, FiveHourWindowMinutes, updatedMs)
		}
		if sd := decodeJSONObject(rl["seven_day"]); sd != nil {
			weekly = parseJSONQuotaWindow(sd, WeeklyWindowMinutes, updatedMs)
		}
	}

	if modelName == "" && ctxUsed == nil && ctxLimit == nil && remFrac == nil &&
		costUSD == nil && fiveHour == nil && weekly == nil {
		return nil, nil
	}

	src := QuotaSourceOfficialHook
	label := "claude-hook"
	if rawSrc := firstJSONString(obj["source"]); QuotaSource(rawSrc) == QuotaSourceCLIStatusLine {
		src = QuotaSourceCLIStatusLine
		label = "claude-statusline"
	}
	var rateResetMs *int64
	if fiveHour != nil && fiveHour.IsExhausted() && fiveHour.ResetAtUnixMs != nil {
		rateResetMs = cloneInt64Ptr(fiveHour.ResetAtUnixMs)
	} else if weekly != nil && weekly.IsExhausted() && weekly.ResetAtUnixMs != nil {
		rateResetMs = cloneInt64Ptr(weekly.ResetAtUnixMs)
	}

	snap := &QuotaSnapshot{
		AgentKind:              proto.AgentKindClaude,
		ModelName:              modelName,
		ContextUsedTokens:      ctxUsed,
		ContextLimitTokens:     ctxLimit,
		RemainingFraction:      remFrac,
		RateLimitResetAtUnixMs: rateResetMs,
		SessionCostUSD:         costUSD,
		SourceLabel:            label,
		UpdatedAtUnixMs:        updatedMs,
		FiveHour:               fiveHour,
		Weekly:                 weekly,
		Source:                 src,
	}
	snap.Normalize()
	return snap, nil
}

// StripANSI removes CSI, OSC, DCS/SOS/PM/APC, and 2-byte ANSI escape sequences in O(n) time.
func StripANSI(input string) string {
	out := make([]byte, 0, len(input))
	i := 0
	for i < len(input) {
		b := input[i]
		if b == 0x1B && i+1 < len(input) {
			next := input[i+1]
			if next == '[' { // CSI
				i += 2
				for i < len(input) && !(input[i] >= 0x40 && input[i] <= 0x7E) {
					i++
				}
				if i < len(input) {
					if input[i] == 'C' {
						out = append(out, ' ')
					}
					i++
				}
				continue
			}
			if next == ']' { // OSC ... (BEL | ST)
				i += 2
				for i < len(input) {
					if input[i] == 0x07 {
						i++
						break
					}
					if input[i] == 0x1B && i+1 < len(input) && input[i+1] == '\\' {
						i += 2
						break
					}
					i++
				}
				continue
			}
			if next == 'P' || next == 'X' || next == '^' || next == '_' {
				i += 2
				for i < len(input) {
					if input[i] == 0x1B && i+1 < len(input) && input[i+1] == '\\' {
						i += 2
						break
					}
					i++
				}
				continue
			}
			if next >= 0x20 && next <= 0x7E {
				i += 2
				continue
			}
		}
		if b == '\r' {
			out = append(out, '\n')
			if i+1 < len(input) && input[i+1] == '\n' {
				i += 2
			} else {
				i++
			}
			continue
		}
		if b == '\t' {
			out = append(out, ' ')
			i++
			continue
		}
		if b < 0x20 && b != '\n' {
			i++
			continue
		}
		out = append(out, b)
		i++
	}
	return string(out)
}

type windowSlot int

const (
	slotNone windowSlot = iota
	slotFiveHour
	slotWeekly
)

var quotaWeekdays = map[string]time.Weekday{
	"sun": time.Sunday, "sunday": time.Sunday,
	"mon": time.Monday, "monday": time.Monday,
	"tue": time.Tuesday, "tues": time.Tuesday, "tuesday": time.Tuesday,
	"wed": time.Wednesday, "wednesday": time.Wednesday,
	"thu": time.Thursday, "thur": time.Thursday, "thurs": time.Thursday, "thursday": time.Thursday,
	"fri": time.Friday, "friday": time.Friday,
	"sat": time.Saturday, "saturday": time.Saturday,
}

var quotaMonths = map[string]time.Month{
	"jan": time.January, "january": time.January,
	"feb": time.February, "february": time.February,
	"mar": time.March, "march": time.March,
	"apr": time.April, "april": time.April,
	"may": time.May,
	"jun": time.June, "june": time.June,
	"jul": time.July, "july": time.July,
	"aug": time.August, "august": time.August,
	"sep": time.September, "sept": time.September, "september": time.September,
	"oct": time.October, "october": time.October,
	"nov": time.November, "november": time.November,
	"dec": time.December, "december": time.December,
}

// ParseTerminalQuotaText parses CLI /usage, /status, status-line, and rate-limit banners
// in bounded O(n) time (no backtracking regexes), mirroring Swift AgentQuotaTextParser.
func ParseTerminalQuotaText(agentKind, text string, now time.Time) *QuotaSnapshot {
	if now.IsZero() {
		now = time.Now()
	}
	loc := now.Location()
	if loc == nil {
		loc = time.Local
	}
	bounded := truncateTailUTF8(text, MaxQuotaTextBytes)
	cleaned := StripANSI(bounded)
	rawLines := strings.Split(cleaned, "\n")
	lines := make([]string, 0, min(len(rawLines), 256))
	for _, raw := range rawLines {
		if norm := normalizeQuotaLine(raw); norm != "" {
			lines = append(lines, norm)
		}
	}
	if len(lines) == 0 {
		return nil
	}

	var fiveHour, weekly *QuotaWindow
	var rateLimitResetMs *int64
	sawUsage := false
	sawRateLimit := false
	lastEventWasRateLimit := false

	for i := 0; i < len(lines); {
		line := lines[i]
		lower := asciiLower(line)
		if segs := splitInlineQuotaSections(line); len(segs) > 1 {
			for _, seg := range segs {
				if slot, win := parseSingleQuotaSegment(seg, now, loc); slot != slotNone && win != nil {
					assignQuotaWindow(slot, win, &fiveHour, &weekly)
					sawUsage = true
					lastEventWasRateLimit = false
				}
			}
			i++
			continue
		}

		if slot := detectQuotaSectionHeader(lower); slot != slotNone && !isQuotaModelSublimit(lower) {
			pctVal, isUsed, hasPct := extractQuotaPercent(lower)
			resetMs := extractQuotaResetMs(line, now, loc)
			consumed := 0
			for step := 1; step <= 2 && i+step < len(lines); step++ {
				nextLine := lines[i+step]
				nextLower := asciiLower(nextLine)
				if detectQuotaSectionHeader(nextLower) != slotNone || strings.Contains(nextLower, "extra usage") {
					break
				}
				if !hasPct {
					if v, u, ok := extractQuotaPercent(nextLower); ok {
						pctVal, isUsed, hasPct = v, u, true
						consumed = step
					}
				}
				if resetMs == nil {
					if r := extractQuotaResetMs(nextLine, now, loc); r != nil {
						resetMs = r
						consumed = step
					}
				}
			}
			if hasPct {
				mins := FiveHourWindowMinutes
				if slot == slotWeekly {
					mins = WeeklyWindowMinutes
				}
				var win *QuotaWindow
				if isUsed {
					win = QuotaWindowFromUsedPercent(pctVal, mins, resetMs)
				} else {
					win = QuotaWindowFromRemainingPercent(pctVal, mins, resetMs)
				}
				if win != nil {
					assignQuotaWindow(slot, win, &fiveHour, &weekly)
					sawUsage = true
					lastEventWasRateLimit = win.IsExhausted()
					if win.IsExhausted() && resetMs != nil {
						rateLimitResetMs = cloneInt64Ptr(resetMs)
					}
				}
				i += consumed + 1
				continue
			}
		}

		prevLower := ""
		if i > 0 {
			prevLower = asciiLower(lines[i-1])
		}
		nextLine := ""
		if i+1 < len(lines) {
			nextLine = lines[i+1]
		}
		if slot, resetMs, matched := parseQuotaRateLimitBanner(line, lower, prevLower, nextLine, now, loc); matched {
			sawRateLimit = true
			lastEventWasRateLimit = true
			if resetMs != nil {
				rateLimitResetMs = cloneInt64Ptr(resetMs)
			}
			if slot != slotNone {
				mins := FiveHourWindowMinutes
				if slot == slotWeekly {
					mins = WeeklyWindowMinutes
				}
				if win := NewQuotaWindow(mins, 0.0, resetMs); win != nil {
					assignQuotaWindow(slot, win, &fiveHour, &weekly)
				}
			}
		}
		i++
	}

	if !sawUsage && !sawRateLimit {
		return nil
	}
	anyExhausted := (fiveHour != nil && fiveHour.IsExhausted()) || (weekly != nil && weekly.IsExhausted())
	src := QuotaSourceTerminalUsage
	label := "terminal-usage"
	if sawRateLimit && (lastEventWasRateLimit || anyExhausted) {
		src = QuotaSourceTerminalRateLimit
		label = "terminal-rate-limit"
	}
	kind := proto.AgentKind(strings.ToLower(strings.TrimSpace(agentKind)))
	if !kind.Valid() || kind == proto.AgentKindNone {
		kind = proto.AgentKindOther
	}
	snap := &QuotaSnapshot{
		AgentKind:              kind,
		RateLimitResetAtUnixMs: rateLimitResetMs,
		SourceLabel:            label,
		UpdatedAtUnixMs:        now.UnixMilli(),
		FiveHour:               fiveHour,
		Weekly:                 weekly,
		Source:                 src,
	}
	snap.Normalize()
	return snap
}

func truncateTailUTF8(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	start := len(s) - maxBytes
	for start < len(s) && !utf8.RuneStart(s[start]) {
		start++
	}
	return s[start:]
}

func asciiLower(s string) string {
	b := []byte(s)
	for i := range b {
		if b[i] >= 'A' && b[i] <= 'Z' {
			b[i] += 0x20
		}
	}
	return string(b)
}

func normalizeQuotaLine(line string) string {
	var b strings.Builder
	b.Grow(len(line))
	prevSpace := true
	for _, r := range line {
		isBox := (r >= 0x2500 && r <= 0x259F) || r == 0x25AA || r == 0x25AB || r == 0x25CF || r == 0x25CB
		if isBox || r == ' ' || r == '\u00A0' || r == '[' || r == ']' {
			if !prevSpace {
				b.WriteByte(' ')
				prevSpace = true
			}
		} else {
			b.WriteRune(r)
			prevSpace = false
		}
	}
	out := b.String()
	if prevSpace && len(out) > 0 {
		out = out[:len(out)-1]
	}
	return out
}

func assignQuotaWindow(slot windowSlot, win *QuotaWindow, fiveHour, weekly **QuotaWindow) {
	if slot == slotFiveHour {
		*fiveHour = win
	} else if slot == slotWeekly {
		*weekly = win
	}
}

func splitInlineQuotaSections(line string) []string {
	parts := strings.FieldsFunc(line, func(r rune) bool {
		return r == '|' || r == '·' || r == '∙'
	})
	if len(parts) < 2 {
		return []string{line}
	}
	cleaned := make([]string, 0, len(parts))
	headers := 0
	for _, p := range parts {
		t := strings.TrimSpace(p)
		if t == "" {
			continue
		}
		cleaned = append(cleaned, t)
		low := asciiLower(t)
		if _, _, ok := extractQuotaPercent(low); ok && detectQuotaSectionHeader(low) != slotNone {
			headers++
		}
	}
	if headers >= 2 {
		return cleaned
	}
	return []string{line}
}

func parseSingleQuotaSegment(seg string, now time.Time, loc *time.Location) (windowSlot, *QuotaWindow) {
	low := asciiLower(seg)
	slot := detectQuotaSectionHeader(low)
	if slot == slotNone || isQuotaModelSublimit(low) {
		return slotNone, nil
	}
	val, isUsed, ok := extractQuotaPercent(low)
	if !ok {
		return slotNone, nil
	}
	resetMs := extractQuotaResetMs(seg, now, loc)
	mins := FiveHourWindowMinutes
	if slot == slotWeekly {
		mins = WeeklyWindowMinutes
	}
	if isUsed {
		return slot, QuotaWindowFromUsedPercent(val, mins, resetMs)
	}
	return slot, QuotaWindowFromRemainingPercent(val, mins, resetMs)
}

func detectQuotaSectionHeader(lower string) windowSlot {
	if strings.Contains(lower, "current session") || strings.Contains(lower, "5-hour limit") ||
		strings.Contains(lower, "5 hour limit") || strings.Contains(lower, "5h limit") ||
		strings.Contains(lower, "session limit") || hasTokenPrefix(lower, "5h:") ||
		(hasTokenPrefix(lower, "5h") && strings.ContainsRune(lower, '%')) {
		return slotFiveHour
	}
	if strings.Contains(lower, "current week") || strings.Contains(lower, "weekly limit") ||
		strings.Contains(lower, "7-day limit") || strings.Contains(lower, "7 day limit") ||
		strings.Contains(lower, "7d limit") || hasTokenPrefix(lower, "7d:") ||
		(hasTokenPrefix(lower, "7d") && strings.ContainsRune(lower, '%')) {
		return slotWeekly
	}
	return slotNone
}

func isQuotaModelSublimit(lower string) bool {
	return strings.Contains(lower, "(sonnet") || strings.Contains(lower, "(opus") || strings.Contains(lower, "(haiku")
}

func hasTokenPrefix(s, prefix string) bool {
	if !strings.HasPrefix(s, prefix) {
		return false
	}
	if len(s) == len(prefix) || strings.HasSuffix(prefix, ":") {
		return true
	}
	next := s[len(prefix)]
	return next == ' ' || next == ':'
}

func extractQuotaPercent(lower string) (float64, bool, bool) {
	for i := 0; i < len(lower); i++ {
		if lower[i] != '%' {
			continue
		}
		end := i
		for end > 0 && lower[end-1] == ' ' {
			end--
		}
		start := end
		sawDot := false
		for start > 0 {
			c := lower[start-1]
			if c >= '0' && c <= '9' {
				start--
			} else if c == '.' && !sawDot {
				sawDot = true
				start--
			} else {
				break
			}
		}
		if start >= end {
			continue
		}
		if start > 0 {
			prev := lower[start-1]
			if prev == '-' || prev == '.' || (prev >= 'a' && prev <= 'z') {
				continue
			}
		}
		val, err := strconv.ParseFloat(lower[start:end], 64)
		if err != nil || math.IsNaN(val) || math.IsInf(val, 0) || val < 0 || val > 100 {
			continue
		}
		after := i + 1
		for after < len(lower) && lower[after] == ' ' {
			after++
		}
		wordEnd := after
		for wordEnd < len(lower) && lower[wordEnd] >= 'a' && lower[wordEnd] <= 'z' {
			wordEnd++
		}
		word := lower[after:wordEnd]
		if word == "used" {
			return val, true, true
		}
		if word == "left" || word == "remaining" {
			return val, false, true
		}
	}
	return 0, false, false
}

func parseQuotaRateLimitBanner(line, lower, prevLower, nextLine string, now time.Time, loc *time.Location) (windowSlot, *int64, bool) {
	if val, isUsed, ok := extractQuotaPercent(lower); ok {
		if (isUsed && val < 100.0) || (!isUsed && val > 0.0) {
			return slotNone, nil, false
		}
	}
	hasWeekly := strings.Contains(lower, "weekly") || strings.Contains(lower, "7-day") ||
		strings.Contains(lower, "7 day") || strings.Contains(lower, "7d limit")
	hasFiveHour := strings.Contains(lower, "5-hour") || strings.Contains(lower, "5 hour") ||
		strings.Contains(lower, "5h ") || strings.Contains(lower, "5h-") || strings.Contains(lower, "session limit")
	hasHitLimit := strings.Contains(lower, "you've hit your limit") || strings.Contains(lower, "you have hit your limit") ||
		strings.Contains(lower, "you've hit your weekly limit") || strings.Contains(lower, "you have hit your weekly limit")
	hasUsageLimit := strings.Contains(lower, "usage limit") &&
		(strings.Contains(lower, "reached") || strings.Contains(lower, "hit") || strings.Contains(lower, "exceeded"))
	hasExhaustWord := strings.Contains(lower, "limit reached") || strings.Contains(lower, "limit exceeded") ||
		strings.Contains(lower, "quota exceeded") || strings.Contains(lower, "rate limit exceeded") ||
		strings.Contains(lower, "rate_limit_exceeded") || strings.Contains(lower, "too many requests") ||
		strings.Contains(lower, "resource_exhausted") || strings.Contains(lower, "exhausted") ||
		hasHitLimit || hasUsageLimit
	contextHasLimit := hasExhaustWord || strings.Contains(lower, "rate limit") || strings.Contains(lower, "429") ||
		strings.Contains(prevLower, "limit") || strings.Contains(prevLower, "quota") || strings.Contains(prevLower, "429")
	hasRetry := strings.Contains(lower, "try again in") || strings.Contains(lower, "retry after") || strings.Contains(lower, "retry-after")

	if !hasExhaustWord && !(hasRetry && contextHasLimit) && !(strings.Contains(lower, "rate limit") && strings.Contains(lower, "reset")) {
		return slotNone, nil, false
	}
	resetMs := extractQuotaResetMs(line, now, loc)
	if resetMs == nil && nextLine != "" {
		resetMs = extractQuotaResetMs(nextLine, now, loc)
	}
	if hasWeekly {
		return slotWeekly, resetMs, true
	}
	if hasFiveHour || hasHitLimit || hasUsageLimit {
		return slotFiveHour, resetMs, true
	}
	return slotNone, resetMs, true
}

func extractQuotaResetMs(line string, now time.Time, loc *time.Location) *int64 {
	lower := asciiLower(line)
	for _, marker := range []string{"resets in ", "reset in ", "try again in ", "retry after ", "retry-after:", "retry-after "} {
		if idx := strings.Index(lower, marker); idx >= 0 {
			tail := sliceQuotaClause(line[idx+len(marker):])
			if secs, ok := parseRelativeDurationSecs(tail); ok {
				ms := now.UnixMilli() + secs*1000
				return &ms
			}
		}
	}
	for _, marker := range []string{"resets ", "resets:", "reset ", "reset:"} {
		if idx := strings.Index(lower, marker); idx >= 0 {
			tail := sliceQuotaClause(line[idx+len(marker):])
			tl := asciiLower(tail)
			if strings.HasPrefix(tl, "at ") || strings.HasPrefix(tl, "on ") {
				tail = strings.TrimSpace(tail[3:])
			} else if strings.HasPrefix(tl, "in ") {
				if secs, ok := parseRelativeDurationSecs(tail[3:]); ok {
					ms := now.UnixMilli() + secs*1000
					return &ms
				}
			}
			if ms := parseAbsoluteResetMs(tail, now, loc); ms != nil {
				return ms
			}
		}
	}
	return nil
}

func sliceQuotaClause(tail string) string {
	depth := 0
	end := len(tail)
	for i, r := range tail {
		switch r {
		case '(':
			depth++
		case ')':
			if depth == 0 {
				end = i
				goto done
			}
			depth--
		case '|', '·', '∙', ';':
			if depth == 0 {
				end = i
				goto done
			}
		}
	}
done:
	return strings.Trim(tail[:end], " .,")
}

func parseRelativeDurationSecs(raw string) (int64, bool) {
	s := asciiLower(raw)
	i := 0
	var total int64
	matched := false
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == ',') {
			i++
		}
		if matched && strings.HasPrefix(s[i:], "and ") {
			i += 4
			continue
		}
		numStart := i
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i++
		}
		if i == numStart {
			break
		}
		qty, err := strconv.ParseInt(s[numStart:i], 10, 64)
		if err != nil || qty < 0 {
			return 0, false
		}
		for i < len(s) && s[i] == ' ' {
			i++
		}
		unitStart := i
		for i < len(s) && s[i] >= 'a' && s[i] <= 'z' {
			i++
		}
		var mult int64
		switch s[unitStart:i] {
		case "d", "day", "days":
			mult = 86400
		case "h", "hr", "hrs", "hour", "hours":
			mult = 3600
		case "m", "min", "mins", "minute", "minutes":
			mult = 60
		case "s", "sec", "secs", "second", "seconds":
			mult = 1
		default:
			if matched && total > 0 {
				return total, true
			}
			return 0, false
		}
		if qty > maxRelativeSeconds/mult {
			return 0, false
		}
		part := qty * mult
		if total > maxRelativeSeconds-part {
			return 0, false
		}
		total += part
		matched = true
	}
	return total, matched && total > 0
}

func parseAbsoluteResetMs(raw string, now time.Time, fallbackLoc *time.Location) *int64 {
	body, loc := extractQuotaTimezone(raw, fallbackLoc)
	trimmed := strings.Trim(body, " .,")
	if trimmed == "" {
		return nil
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339} {
		if t, err := time.Parse(layout, trimmed); err == nil {
			ms := t.UnixMilli()
			return &ms
		}
	}
	nowInLoc := now.In(loc)
	rawTokens := strings.FieldsFunc(asciiLower(trimmed), func(r rune) bool { return r == ' ' || r == ',' })
	tokens := make([]string, 0, len(rawTokens))
	for _, tok := range rawTokens {
		if tok != "" && tok != "at" {
			tokens = append(tokens, tok)
		}
	}
	if len(tokens) == 0 {
		return nil
	}

	if wd, ok := quotaWeekdays[tokens[0]]; ok {
		h, m, hasClock := parseClockTokens(tokens[1:])
		if !hasClock {
			h, m = 0, 0
		}
		delta := (int(wd) - int(nowInLoc.Weekday()) + 7) % 7
		cand := time.Date(nowInLoc.Year(), nowInLoc.Month(), nowInLoc.Day()+delta, h, m, 0, 0, loc)
		if !cand.After(now) {
			cand = time.Date(nowInLoc.Year(), nowInLoc.Month(), nowInLoc.Day()+delta+7, h, m, 0, 0, loc)
		}
		ms := cand.UnixMilli()
		return &ms
	}

	if month, ok := quotaMonths[tokens[0]]; ok && len(tokens) >= 2 {
		day, err := strconv.Atoi(tokens[1])
		if err != nil || day < 1 || day > 31 {
			return nil
		}
		rest := tokens[2:]
		explicitYear := 0
		if len(rest) > 0 && len(rest[0]) == 4 {
			if y, yerr := strconv.Atoi(rest[0]); yerr == nil && y >= 2000 && y <= 2100 {
				explicitYear = y
				rest = rest[1:]
			}
		}
		h, m, hasClock := parseClockTokens(rest)
		if !hasClock {
			h, m = 0, 0
		}
		years := []int{nowInLoc.Year(), nowInLoc.Year() + 1}
		if explicitYear > 0 {
			years = []int{explicitYear}
		}
		for _, y := range years {
			cand := time.Date(y, month, day, h, m, 0, 0, loc)
			if cand.Month() != month || cand.Day() != day {
				continue
			}
			if explicitYear > 0 || cand.Sub(now) > -time.Minute {
				ms := cand.UnixMilli()
				return &ms
			}
		}
		return nil
	}

	if h, m, ok := parseClockTokens(tokens); ok {
		cand := time.Date(nowInLoc.Year(), nowInLoc.Month(), nowInLoc.Day(), h, m, 0, 0, loc)
		if !cand.After(now) {
			cand = time.Date(nowInLoc.Year(), nowInLoc.Month(), nowInLoc.Day()+1, h, m, 0, 0, loc)
		}
		ms := cand.UnixMilli()
		return &ms
	}
	return nil
}

func extractQuotaTimezone(raw string, fallback *time.Location) (string, *time.Location) {
	open := strings.LastIndexByte(raw, '(')
	if open < 0 {
		return raw, fallback
	}
	closeRel := strings.IndexByte(raw[open:], ')')
	if closeRel <= 1 {
		return raw, fallback
	}
	inner := strings.TrimSpace(raw[open+1 : open+closeRel])
	if inner == "" || len(inner) > 64 {
		return raw, fallback
	}
	var resolved *time.Location
	switch inner {
	case "UTC", "GMT", "Z":
		resolved = time.UTC
	default:
		if isSafeTZIdentifier(inner) {
			if l, err := time.LoadLocation(inner); err == nil {
				resolved = l
			}
		}
	}
	stripped := strings.TrimSpace(raw[:open])
	if stripped == "" {
		stripped = raw
	}
	if resolved == nil {
		return stripped, fallback
	}
	return stripped, resolved
}

func isSafeTZIdentifier(s string) bool {
	if strings.Contains(s, "..") || strings.HasPrefix(s, "/") {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
			c == '_' || c == '/' || c == '+' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

func parseClockTokens(tokens []string) (int, int, bool) {
	if len(tokens) == 0 {
		return 0, 0, false
	}
	spec := tokens[0]
	if len(tokens) >= 2 && (tokens[1] == "am" || tokens[1] == "pm") {
		spec += tokens[1]
	}
	isAM := strings.HasSuffix(spec, "am")
	isPM := strings.HasSuffix(spec, "pm")
	if isAM || isPM {
		spec = spec[:len(spec)-2]
	}
	parts := strings.Split(spec, ":")
	if len(parts) != 1 && len(parts) != 2 {
		return 0, 0, false
	}
	hour, err := strconv.Atoi(parts[0])
	if err != nil {
		return 0, 0, false
	}
	minute := 0
	if len(parts) == 2 {
		minute, err = strconv.Atoi(parts[1])
		if err != nil {
			return 0, 0, false
		}
	}
	if minute < 0 || minute > 59 {
		return 0, 0, false
	}
	if isAM || isPM {
		if hour < 1 || hour > 12 {
			return 0, 0, false
		}
		h24 := hour % 12
		if isPM {
			h24 += 12
		}
		return h24, minute, true
	}
	if len(parts) != 2 || hour < 0 || hour > 23 {
		return 0, 0, false
	}
	return hour, minute, true
}

func parseJSONQuotaWindow(obj map[string]json.RawMessage, defaultMinutes int, baseUnixMs int64) *QuotaWindow {
	mins := defaultMinutes
	if wm := parsePositiveJSONInt(obj["window_minutes"]); wm != nil {
		mins = *wm
	}
	resetMs := parseFlexibleTimestampMs(obj["resets_at"])
	if resetMs == nil {
		if rel := parseFiniteJSONFloat(obj["resets_in_seconds"]); rel != nil && *rel > 0 && *rel <= float64(maxRelativeSeconds) {
			v := baseUnixMs + int64(math.Round(*rel*1000.0))
			resetMs = &v
		}
	}
	for _, k := range []string{"remaining_percentage", "remaining_percent"} {
		if rem := parseFiniteJSONFloat(obj[k]); rem != nil {
			return QuotaWindowFromRemainingPercent(*rem, mins, resetMs)
		}
	}
	for _, k := range []string{"used_percentage", "used_percent"} {
		if used := parseFiniteJSONFloat(obj[k]); used != nil {
			return QuotaWindowFromUsedPercent(*used, mins, resetMs)
		}
	}
	return nil
}

func parseCodexTokenUsage(raw json.RawMessage) *int {
	obj := decodeJSONObject(raw)
	if obj == nil {
		return nil
	}
	if total := parsePositiveJSONInt(obj["total_tokens"]); total != nil {
		return total
	}
	in := parseNonNegativeJSONInt(obj["input_tokens"])
	cached := parseNonNegativeJSONInt(obj["cached_input_tokens"])
	out := parseNonNegativeJSONInt(obj["output_tokens"])
	sum := safeAddNonNeg(in, cached)
	sum = safeAddNonNeg(&sum, out)
	if sum > 0 {
		return &sum
	}
	return nil
}

func parseClaudeCurrentUsage(obj map[string]json.RawMessage) *int {
	in := parseNonNegativeJSONInt(obj["input_tokens"])
	cc := parseNonNegativeJSONInt(obj["cache_creation_input_tokens"])
	cr := parseNonNegativeJSONInt(obj["cache_read_input_tokens"])
	out := parseNonNegativeJSONInt(obj["output_tokens"])
	if in == nil && cc == nil && cr == nil && out == nil {
		return nil
	}
	sum := safeAddNonNeg(in, cc)
	sum = safeAddNonNeg(&sum, cr)
	sum = safeAddNonNeg(&sum, out)
	return &sum
}

func safeAddNonNeg(a, b *int) int {
	va, vb := 0, 0
	if a != nil && *a > 0 {
		va = *a
	}
	if b != nil && *b > 0 {
		vb = *b
	}
	if va > math.MaxInt-vb {
		return math.MaxInt
	}
	return va + vb
}

func decodeJSONObject(raw json.RawMessage) map[string]json.RawMessage {
	t := bytes.TrimSpace(raw)
	if len(t) == 0 || t[0] != '{' {
		return nil
	}
	var out map[string]json.RawMessage
	if err := json.Unmarshal(t, &out); err != nil {
		return nil
	}
	return out
}

func firstJSONString(fields ...json.RawMessage) string {
	for _, raw := range fields {
		t := bytes.TrimSpace(raw)
		if len(t) == 0 || t[0] != '"' {
			continue
		}
		var s string
		if err := json.Unmarshal(t, &s); err == nil {
			if trimmed := strings.TrimSpace(s); trimmed != "" {
				return trimmed
			}
		}
	}
	return ""
}

func parseFiniteJSONFloat(raw json.RawMessage) *float64 {
	t := bytes.TrimSpace(raw)
	if len(t) == 0 || bytes.Equal(t, []byte("null")) || t[0] == '"' || t[0] == 't' || t[0] == 'f' {
		return nil
	}
	var v float64
	if err := json.Unmarshal(t, &v); err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	return &v
}

func parsePositiveJSONInt(raw json.RawMessage) *int {
	f := parseFiniteJSONFloat(raw)
	if f == nil || *f < 1 || *f > float64(math.MaxInt) {
		return nil
	}
	v := int(math.Round(*f))
	if v <= 0 {
		return nil
	}
	return &v
}

func parseNonNegativeJSONInt(raw json.RawMessage) *int {
	f := parseFiniteJSONFloat(raw)
	if f == nil || *f < 0 || *f > float64(math.MaxInt) {
		return nil
	}
	v := int(math.Round(*f))
	if v < 0 {
		return nil
	}
	return &v
}

func parseFlexibleTimestampMs(raw json.RawMessage) *int64 {
	t := bytes.TrimSpace(raw)
	if len(t) == 0 || bytes.Equal(t, []byte("null")) {
		return nil
	}
	if t[0] == '"' {
		var s string
		if err := json.Unmarshal(t, &s); err != nil {
			return nil
		}
		s = strings.TrimSpace(s)
		if s == "" {
			return nil
		}
		if f, err := strconv.ParseFloat(s, 64); err == nil {
			return normalizeFloatTimestampMs(f)
		}
		for _, layout := range []string{time.RFC3339Nano, time.RFC3339} {
			if parsed, err := time.Parse(layout, s); err == nil {
				ms := parsed.UnixMilli()
				if ms > 0 {
					return &ms
				}
				return nil
			}
		}
		return nil
	}
	var i64 int64
	if err := json.Unmarshal(t, &i64); err == nil {
		return normalizeIntTimestampMs(i64)
	}
	if f := parseFiniteJSONFloat(t); f != nil {
		return normalizeFloatTimestampMs(*f)
	}
	return nil
}

func normalizeIntTimestampMs(v int64) *int64 {
	if v <= 0 {
		return nil
	}
	var ms int64
	switch {
	case v < 1_000_000_000_000:
		ms = v * 1000
	case v < 1_000_000_000_000_000:
		ms = v
	case v < 1_000_000_000_000_000_000:
		ms = v / 1000
	default:
		ms = v / 1_000_000
	}
	return &ms
}

func normalizeFloatTimestampMs(f float64) *int64 {
	if math.IsNaN(f) || math.IsInf(f, 0) || f <= 0 {
		return nil
	}
	var ms int64
	switch {
	case f < 1_000_000_000_000:
		ms = int64(math.Round(f * 1000))
	case f < 1_000_000_000_000_000:
		ms = int64(math.Round(f))
	case f < 1_000_000_000_000_000_000:
		ms = int64(math.Round(f / 1000))
	default:
		ms = int64(math.Round(f / 1_000_000))
	}
	if ms <= 0 {
		return nil
	}
	return &ms
}

func isPathWithin(candidate, root string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

func clampUnit(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func cloneIntPtr(p *int) *int {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func cloneInt64Ptr(p *int64) *int64 {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func cloneFloatPtr(p *float64) *float64 {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}
