package aiops

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

const (
	botStoreVersion    = 1
	maxBotsInStore     = 64
	maxIncidentsStored = 500
	maxBotStoreBytes   = 8 * 1024 * 1024
	maxCmdOutputBytes  = 16 * 1024
	maxEvidenceLines   = 64
	maxSampleLogs      = 64
)

var (
	ErrTriagePolicyDisabled   = errors.New("read-only triage agent is disabled by NodeSelfPolicy")
	ErrToolRoundLimitExceeded = errors.New("triage command count exceeds maxToolRounds cap")
	ErrBotStoreLimitReached   = errors.New("AIOps bot store limit reached")
)

// AIOpsFixSuggestion represents a remediation command proposed by read-only triage.
// RequiresEd25519Approval is ALWAYS forced true and Executed is ALWAYS forced false.
type AIOpsFixSuggestion struct {
	Command                 string `json:"command"`
	RiskLevel               string `json:"riskLevel"`
	RequiresEd25519Approval bool   `json:"requiresEd25519Approval"`
	Executed                bool   `json:"executed"`
	Rationale               string `json:"rationale"`
}

// MarshalJSON enforces the fail-closed approval and non-execution invariants on serialization.
func (f AIOpsFixSuggestion) MarshalJSON() ([]byte, error) {
	type alias AIOpsFixSuggestion
	out := alias(f)
	out.RequiresEd25519Approval = true
	out.Executed = false
	return json.Marshal(out)
}

// UnmarshalJSON enforces the fail-closed approval and non-execution invariants even on deserialized payloads.
func (f *AIOpsFixSuggestion) UnmarshalJSON(data []byte) error {
	type alias AIOpsFixSuggestion
	var raw alias
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	raw.RequiresEd25519Approval = true
	raw.Executed = false
	*f = AIOpsFixSuggestion(raw)
	return nil
}

// AIOpsDiagnosticCard is the structured, secret-redacted output of a bounded read-only triage run.
type AIOpsDiagnosticCard struct {
	ID                   string               `json:"id"`
	IncidentID           string               `json:"incidentId"`
	NodeID               string               `json:"nodeId"`
	MetricKind           string               `json:"metricKind"`
	SummaryRedacted      string               `json:"summaryRedacted"`
	EvidenceLogs         []string             `json:"evidenceLogs"`
	SuspectedRootCause   string               `json:"suspectedRootCause"`
	Confidence           float64              `json:"confidence"`
	SuggestedFixCommands []AIOpsFixSuggestion `json:"suggestedFixCommands"`
	CreatedAtUnixMs      int64                `json:"createdAtUnixMs"`
	ToolRoundsUsed       int                  `json:"toolRoundsUsed"`
	DurationMs           int64                `json:"durationMs"`
}

// AIOpsIncidentRecord stores one triage trigger event (executed or deduplicated).
type AIOpsIncidentRecord struct {
	ID              string               `json:"id"`
	BotID           string               `json:"botId,omitempty"`
	NodeID          string               `json:"nodeId"`
	MetricKind      string               `json:"metricKind"`
	IncidentID      string               `json:"incidentId,omitempty"`
	IncidentKey     string               `json:"incidentKey"`
	Deduplicated    bool                 `json:"deduplicated"`
	Manual          bool                 `json:"manual,omitempty"`
	Status          string               `json:"status"`
	SummaryRedacted string               `json:"summaryRedacted,omitempty"`
	CreatedAtUnixMs int64                `json:"createdAtUnixMs"`
	CardID          string               `json:"cardId,omitempty"`
	Card            *AIOpsDiagnosticCard `json:"card,omitempty"`
}

// TriageRequest parameterizes RunTriage and POST /v1/aiops/triage.
type TriageRequest struct {
	BotID                    string   `json:"botId,omitempty"`
	NodeID                   string   `json:"nodeId"`
	MetricKind               string   `json:"metricKind"`
	IncidentID               string   `json:"incidentId,omitempty"`
	Manual                   bool     `json:"manual,omitempty"`
	Commands                 []string `json:"commands,omitempty"`
	AllowReadOnlyTriageAgent bool     `json:"allowReadOnlyTriageAgent"`
	PolicySigned             bool     `json:"policySigned,omitempty"`
	SampleLogs               []string `json:"sampleLogs,omitempty"`
	MaxToolRounds            int      `json:"maxToolRounds,omitempty"`
	MaxDurationSec           int      `json:"maxDurationSec,omitempty"`
}

// CommandExecutor runs a pre-validated argv WITHOUT any shell and returns bounded stdout/stderr.
type CommandExecutor func(ctx context.Context, argv []string) (string, error)

// DirectReadOnlyExecutor invokes argv[0] directly (zero shell) after re-checking that argv is non-empty,
// capping captured output to 16 KiB.
func DirectReadOnlyExecutor(ctx context.Context, argv []string) (string, error) {
	if len(argv) == 0 {
		return "", fmt.Errorf("%w: empty argv", ErrCommandRejected)
	}
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	env := []string{
		"LANG=C.UTF-8",
		"LC_ALL=C",
		"PAGER=cat",
		"SYSTEMD_PAGER=cat",
		"NO_COLOR=1",
	}
	if p := os.Getenv("PATH"); p != "" {
		env = append(env, "PATH="+p)
	}
	cmd.Env = env
	var out limitedBuf
	out.limit = maxCmdOutputBytes
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.buf.String(), err
}

// RunTriage validates policy authorization and every command against the fail-closed read-only
// whitelist before executing up to maxToolRounds (<= 8) within maxDurationSec (<= 90s),
// returning a strictly redacted AIOpsDiagnosticCard with 0 executed remediation commands.
func RunTriage(ctx context.Context, req TriageRequest, execFn CommandExecutor) (AIOpsDiagnosticCard, error) {
	if !req.AllowReadOnlyTriageAgent {
		return AIOpsDiagnosticCard{}, ErrTriagePolicyDisabled
	}
	nodeID := strings.TrimSpace(req.NodeID)
	if nodeID == "" || !safeBotIDRegex.MatchString(nodeID) {
		return AIOpsDiagnosticCard{}, fmt.Errorf("%w: valid nodeId is required", ErrInvalidBotConfig)
	}
	metricKind := strings.ToLower(strings.TrimSpace(req.MetricKind))
	if metricKind == "" || len(metricKind) > 64 || hasControlChars(metricKind) {
		return AIOpsDiagnosticCard{}, fmt.Errorf("%w: valid metricKind is required", ErrInvalidBotConfig)
	}
	incidentID := strings.TrimSpace(req.IncidentID)
	if incidentID == "" {
		incidentID = newRandomID("inc")
	}

	maxRounds := req.MaxToolRounds
	if maxRounds <= 0 || maxRounds > MaxToolRoundsCap {
		maxRounds = MaxToolRoundsCap
	}
	maxDur := req.MaxDurationSec
	if maxDur <= 0 || maxDur > MaxDurationSecCap {
		maxDur = MaxDurationSecCap
	}

	if len(req.Commands) > maxRounds {
		return AIOpsDiagnosticCard{}, fmt.Errorf("%w: %d > %d", ErrToolRoundLimitExceeded, len(req.Commands), maxRounds)
	}

	// Validate ALL commands fail-closed BEFORE running anything.
	validatedArgvs := make([][]string, 0, len(req.Commands))
	for _, rawCmd := range req.Commands {
		argv, err := ValidateReadOnlyCommand(rawCmd)
		if err != nil {
			return AIOpsDiagnosticCard{}, err
		}
		validatedArgvs = append(validatedArgvs, argv)
	}

	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithTimeout(ctx, time.Duration(maxDur)*time.Second)
	defer cancel()

	started := time.Now().UTC()
	evidence := make([]string, 0, maxEvidenceLines)
	roundsUsed := 0

	for _, argv := range validatedArgvs {
		if runCtx.Err() != nil {
			break
		}
		roundsUsed++
		if execFn == nil {
			evidence = appendRedactedEvidence(evidence, fmt.Sprintf("$ %s (validated read-only, dry-run)", strings.Join(argv, " ")))
			continue
		}
		out, err := execFn(runCtx, argv)
		if err != nil {
			evidence = appendRedactedEvidence(evidence, fmt.Sprintf("$ %s -> error: %s", strings.Join(argv, " "), err.Error()))
		}
		out = scrubMultilinePEM(strings.ReplaceAll(out, "\r\n", "\n"))
		for _, line := range strings.Split(out, "\n") {
			if strings.TrimSpace(line) == "" {
				continue
			}
			evidence = appendRedactedEvidence(evidence, line)
		}
	}

	sampleLimit := len(req.SampleLogs)
	if sampleLimit > maxSampleLogs {
		sampleLimit = maxSampleLogs
	}
	for i := 0; i < sampleLimit; i++ {
		if strings.TrimSpace(req.SampleLogs[i]) == "" {
			continue
		}
		evidence = appendRedactedEvidence(evidence, scrubMultilinePEM(req.SampleLogs[i]))
	}

	rootCause, confidence, fixes := synthesizeDiagnosis(metricKind, evidence)
	for i := range fixes {
		// Fail-closed invariant: read-only triage NEVER executes fixes and ALWAYS demands Ed25519 approval.
		fixes[i].RequiresEd25519Approval = true
		fixes[i].Executed = false
	}

	elapsedMs := time.Since(started).Milliseconds()
	if elapsedMs < 0 {
		elapsedMs = 0
	}
	summary := proto.RedactPreview(
		fmt.Sprintf("Read-only triage for %s on %s inspected %d round(s) and %d evidence line(s).",
			metricKind, nodeID, roundsUsed, len(evidence)),
		proto.DefaultMaxSummaryRunes,
	)

	return AIOpsDiagnosticCard{
		ID:                   newRandomID("card"),
		IncidentID:           incidentID,
		NodeID:               nodeID,
		MetricKind:           metricKind,
		SummaryRedacted:      summary,
		EvidenceLogs:         evidence,
		SuspectedRootCause:   proto.RedactPreview(rootCause, 280),
		Confidence:           clampConfidence(confidence),
		SuggestedFixCommands: fixes,
		CreatedAtUnixMs:      time.Now().UTC().UnixMilli(),
		ToolRoundsUsed:       roundsUsed,
		DurationMs:           elapsedMs,
	}, nil
}

func appendRedactedEvidence(dst []string, line string) []string {
	if len(dst) >= maxEvidenceLines {
		return dst
	}
	clean := proto.RedactPreview(line, 240)
	if clean == "" {
		return dst
	}
	return append(dst, clean)
}

func clampConfidence(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, -1) || v < 0 {
		return 0
	}
	if math.IsInf(v, 1) || v > 1 {
		return 1
	}
	return math.Round(v*1000) / 1000
}

func synthesizeDiagnosis(metricKind string, evidence []string) (string, float64, []AIOpsFixSuggestion) {
	joined := strings.ToLower(strings.Join(evidence, "\n"))
	switch {
	case strings.Contains(joined, "out of memory") || strings.Contains(joined, "oom-killer") || metricKind == "memory" || metricKind == "mem":
		conf := 0.62
		cause := "Elevated memory footprint or sustained memory pressure on host processes"
		if strings.Contains(joined, "oom") {
			conf = 0.86
			cause = "Kernel OOM-killer events observed under memory exhaustion"
		}
		return cause, conf, []AIOpsFixSuggestion{
			{
				Command:                 "systemctl restart <affected-service>",
				RiskLevel:               "high",
				RequiresEd25519Approval: true,
				Executed:                false,
				Rationale:               "Reclaim leaked RSS after capturing read-only heap/process evidence in an interactive PTY.",
			},
		}
	case strings.Contains(joined, "no space left") || metricKind == "disk":
		conf := 0.68
		cause := "High disk utilization on target volume or accumulated build/log artifacts"
		if strings.Contains(joined, "no space left") {
			conf = 0.91
			cause = "Filesystem exhausted (ENOSPC) reported in diagnostic logs"
		}
		return cause, conf, []AIOpsFixSuggestion{
			{
				Command:                 "journalctl --vacuum-time=7d",
				RiskLevel:               "medium",
				RequiresEd25519Approval: true,
				Executed:                false,
				Rationale:               "Trim aged systemd journal segments interactively after reviewing root cause.",
			},
		}
	case metricKind == "gpu" || strings.Contains(joined, "cuda out of memory"):
		conf := 0.72
		cause := "GPU compute or VRAM saturation detected during concurrent workloads"
		return cause, conf, []AIOpsFixSuggestion{
			{
				Command:                 "airtty ws sleep --id <idle-gpu-workspace>",
				RiskLevel:               "low",
				RequiresEd25519Approval: true,
				Executed:                false,
				Rationale:               "Suspend idle GPU worktree session preserving resume record before retrying.",
			},
		}
	default:
		conf := 0.55
		cause := fmt.Sprintf("Sustained %s anomaly detected; inspect evidence logs for hotspot process", metricKind)
		if len(evidence) > 0 {
			conf = 0.65
		}
		return cause, conf, []AIOpsFixSuggestion{
			{
				Command:                 "airtty ws sleep --id <oldest-idle-workspace>",
				RiskLevel:               "low",
				RequiresEd25519Approval: true,
				Executed:                false,
				Rationale:               "Pause oldest idle workspace to relieve host load before escalating.",
			},
		}
	}
}

type botStoreFile struct {
	Version   int                   `json:"version"`
	Bots      []AIOpsBotConfig      `json:"bots"`
	Incidents []AIOpsIncidentRecord `json:"incidents"`
}

// BotStore persists AIOps bot configs and incident history atomically (0600, O_NOFOLLOW).
type BotStore struct {
	mu   sync.Mutex
	path string
}

// NewBotStore creates a BotStore backed by filePath.
func NewBotStore(filePath string) *BotStore {
	return &BotStore{path: strings.TrimSpace(filePath)}
}

// List returns persisted bot configs and incident records (newest incidents first, never nil slices).
func (s *BotStore) List() ([]AIOpsBotConfig, []AIOpsIncidentRecord, error) {
	if s == nil || s.path == "" {
		return nil, nil, fmt.Errorf("%w: store path is required", ErrInvalidMemoryPath)
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return nil, nil, err
	}
	bots := append([]AIOpsBotConfig(nil), doc.Bots...)
	sort.Slice(bots, func(i, j int) bool { return bots[i].ID < bots[j].ID })
	incidents := append([]AIOpsIncidentRecord(nil), doc.Incidents...)
	sort.Slice(incidents, func(i, j int) bool {
		if incidents[i].CreatedAtUnixMs != incidents[j].CreatedAtUnixMs {
			return incidents[i].CreatedAtUnixMs > incidents[j].CreatedAtUnixMs
		}
		return incidents[i].ID < incidents[j].ID
	})
	return bots, incidents, nil
}

// GetBot fetches a bot configuration by ID.
func (s *BotStore) GetBot(botID string) (AIOpsBotConfig, bool, error) {
	bots, _, err := s.List()
	if err != nil {
		return AIOpsBotConfig{}, false, err
	}
	id := strings.TrimSpace(botID)
	for _, b := range bots {
		if b.ID == id {
			return b, true, nil
		}
	}
	return AIOpsBotConfig{}, false, nil
}

// SaveBot validates, normalizes, and upserts cfg atomically with mode 0600.
func (s *BotStore) SaveBot(cfg AIOpsBotConfig) (AIOpsBotConfig, error) {
	if s == nil || s.path == "" {
		return AIOpsBotConfig{}, fmt.Errorf("%w: store path is required", ErrInvalidMemoryPath)
	}
	norm, err := NormalizeBotConfig(cfg)
	if err != nil {
		return AIOpsBotConfig{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return AIOpsBotConfig{}, err
	}
	updated := false
	for i := range doc.Bots {
		if doc.Bots[i].ID == norm.ID {
			doc.Bots[i] = norm
			updated = true
			break
		}
	}
	if !updated {
		if len(doc.Bots) >= maxBotsInStore {
			return AIOpsBotConfig{}, fmt.Errorf("%w: max %d bots", ErrBotStoreLimitReached, maxBotsInStore)
		}
		doc.Bots = append(doc.Bots, norm)
	}
	if err := s.saveLocked(doc); err != nil {
		return AIOpsBotConfig{}, err
	}
	return norm, nil
}

// AppendIncident records an incident (evicting oldest beyond maxIncidentsStored).
func (s *BotStore) AppendIncident(inc AIOpsIncidentRecord) (AIOpsIncidentRecord, error) {
	if s == nil || s.path == "" {
		return AIOpsIncidentRecord{}, fmt.Errorf("%w: store path is required", ErrInvalidMemoryPath)
	}
	if strings.TrimSpace(inc.ID) == "" {
		inc.ID = newRandomID("airec")
	}
	if inc.CreatedAtUnixMs <= 0 {
		inc.CreatedAtUnixMs = time.Now().UTC().UnixMilli()
	}
	if inc.Card != nil {
		if inc.CardID == "" {
			inc.CardID = inc.Card.ID
		}
		for i := range inc.Card.SuggestedFixCommands {
			inc.Card.SuggestedFixCommands[i].RequiresEd25519Approval = true
			inc.Card.SuggestedFixCommands[i].Executed = false
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	doc, err := s.loadLocked()
	if err != nil {
		return AIOpsIncidentRecord{}, err
	}
	doc.Incidents = append(doc.Incidents, inc)
	if len(doc.Incidents) > maxIncidentsStored {
		doc.Incidents = doc.Incidents[len(doc.Incidents)-maxIncidentsStored:]
	}
	if err := s.saveLocked(doc); err != nil {
		return AIOpsIncidentRecord{}, err
	}
	return inc, nil
}

func (s *BotStore) loadLocked() (botStoreFile, error) {
	empty := botStoreFile{
		Version:   botStoreVersion,
		Bots:      []AIOpsBotConfig{},
		Incidents: []AIOpsIncidentRecord{},
	}
	if err := verifyNonSymlinkParent(s.path, false); err != nil {
		return empty, err
	}
	f, info, err := openRegularNoFollow(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return empty, nil
		}
		return empty, err
	}
	defer f.Close()
	if info.Size() > maxBotStoreBytes {
		return empty, ErrBotStoreLimitReached
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBotStoreBytes+1))
	if err != nil {
		return empty, err
	}
	if len(data) > maxBotStoreBytes {
		return empty, ErrBotStoreLimitReached
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return empty, nil
	}
	var doc botStoreFile
	if err := json.Unmarshal(data, &doc); err != nil {
		return empty, fmt.Errorf("parse aiops store json: %w", err)
	}
	if doc.Bots == nil {
		doc.Bots = []AIOpsBotConfig{}
	}
	if doc.Incidents == nil {
		doc.Incidents = []AIOpsIncidentRecord{}
	}
	return doc, nil
}

func (s *BotStore) saveLocked(doc botStoreFile) error {
	if err := verifyNonSymlinkParent(s.path, true); err != nil {
		return err
	}
	if info, err := os.Lstat(s.path); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.Base(s.path))
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%w: target is not a regular file", ErrInvalidMemoryPath)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	doc.Version = botStoreVersion
	encoded, err := json.Marshal(doc)
	if err != nil {
		return err
	}
	encoded = append(encoded, '\n')
	if len(encoded) > maxBotStoreBytes {
		return ErrBotStoreLimitReached
	}
	return writeAtomicFile0600(s.path, encoded)
}

type limitedBuf struct {
	buf   bytes.Buffer
	limit int
}

func (w *limitedBuf) Write(p []byte) (int, error) {
	rem := w.limit - w.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			_, _ = w.buf.Write(p[:rem])
		} else {
			_, _ = w.buf.Write(p)
		}
	}
	return len(p), nil
}

func newRandomID(prefix string) string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err == nil {
		return prefix + "-" + hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("%s-%d", prefix, time.Now().UnixNano())
}
