package dispatch

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	// MaxHandoffPatchBytes bounds the unified diff patch collected during hot handoff (2 MiB).
	MaxHandoffPatchBytes  = 2 * 1024 * 1024
	maxHandoffStatusBytes = 256 * 1024
	defaultGitTimeout     = 30 * time.Second
	maxGitBranchBytes     = 128

	HandoffBranchPrefix = "airtty/handoff-"

	HandoffLowBatteryPercent  = 20
	HandoffLongRunMinutes     = 30
	HandoffMinRemoteNodeScore = 50.0
)

var (
	ErrInvalidBranchRef = errors.New("invalid git branch ref")
	ErrNotGitRepo       = errors.New("not a git repository")

	gitBranchRefRegex = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9/._-]{0,127}$`)
	gitSHARegex       = regexp.MustCompile(`^[0-9a-fA-F]{40,64}$`)

	// Strict allowlist of non-secret build/toolchain environment variable KEY NAMES only.
	// Values are NEVER read, serialized, or transmitted in HandoffPackage.
	allowedEnvHintKeys = map[string]struct{}{
		"BUILD_TYPE":                {},
		"CARGO_BUILD_JOBS":          {},
		"CARGO_TARGET_DIR":          {},
		"CGO_ENABLED":               {},
		"CI":                        {},
		"CMAKE_BUILD_TYPE":          {},
		"COLORTERM":                 {},
		"DEBUG":                     {},
		"GOARCH":                    {},
		"GOFLAGS":                   {},
		"GOOS":                      {},
		"LANG":                      {},
		"LC_ALL":                    {},
		"LOG_LEVEL":                 {},
		"MAKEFLAGS":                 {},
		"NODE_ENV":                  {},
		"PYTHONDONTWRITEBYTECODE":   {},
		"PYTHONUNBUFFERED":          {},
		"RUSTFLAGS":                 {},
		"RUSTUP_TOOLCHAIN":          {},
		"SWIFT_BUILD_CONFIGURATION": {},
		"SWIFT_BUILD_FLAGS":         {},
		"TERM":                      {},
		"TOOLCHAIN":                 {},
		"TZ":                        {},
		"VIRTUAL_ENV":               {},
	}

	forbiddenEnvKeySubstrings = []string{
		"SECRET", "TOKEN", "KEY", "PASS", "PWD", "AUTH", "CRED",
		"COOKIE", "PRIVATE", "CERT", "DSN", "URL", "SIG", "JWT", "BEARER",
	}
)

// HandoffRequest parameterizes PrepareHandoff and POST /v1/worktrees/handoff.
type HandoffRequest struct {
	RepoRoot       string   `json:"repoRoot"`
	WorkspaceID    string   `json:"workspaceId,omitempty"`
	SourceNode     string   `json:"sourceNode,omitempty"`
	TargetNode     string   `json:"targetNode"`
	Branch         string   `json:"branch,omitempty"`
	Summary        string   `json:"summary,omitempty"`
	EnvHintKeys    []string `json:"envHintKeys,omitempty"`
	SuspendLocal   bool     `json:"suspendLocal,omitempty"`
	BatteryPercent int      `json:"batteryPercent,omitempty"`
	OnACPower      bool     `json:"onACPower,omitempty"`
	ActiveMinutes  int      `json:"activeMinutes,omitempty"`
	MaxPatchBytes  int      `json:"-"`
}

// HandoffPackage carries a redacted, secret-free Git handoff bundle for cross-machine continuation.
type HandoffPackage struct {
	ID              string   `json:"id"`
	SourceNode      string   `json:"sourceNode"`
	TargetNode      string   `json:"targetNode"`
	TempBranch      string   `json:"tempBranch"`
	BaseCommit      string   `json:"baseCommit"`
	StatusPorcelain string   `json:"statusPorcelain"`
	Patch           string   `json:"patch"`
	PatchBytes      int      `json:"patchBytes"`
	PatchTruncated  bool     `json:"patchTruncated"`
	SummaryRedacted string   `json:"summaryRedacted"`
	EnvHints        []string `json:"envHints"`
	CreatedAtUnixMs int64    `json:"createdAtUnixMs"`
	LocalSuspended  bool     `json:"localSuspended"`
}

// HandoffSuggestion advises handing off a long-running or low-battery local session
// to an eligible high-scoring remote Tier 3 node.
type HandoffSuggestion struct {
	Reason               string  `json:"reason"`
	RecommendedNodeID    string  `json:"recommendedNodeId"`
	RecommendedNodeLabel string  `json:"recommendedNodeLabel"`
	RecommendedScore     float64 `json:"recommendedScore"`
}

// ValidateSafeGitBranchRef enforces strict Git branch ref safety (no option injection,
// path traversal, lock suffix, reflog syntax, glob/shell metacharacters, or whitespace).
func ValidateSafeGitBranchRef(ref string) error {
	if len(ref) == 0 || len(ref) > maxGitBranchBytes || !utf8.ValidString(ref) || hasControlChars(ref) {
		return fmt.Errorf("%w: empty or overlong ref", ErrInvalidBranchRef)
	}
	if strings.HasPrefix(ref, "-") || strings.HasPrefix(ref, "/") || strings.HasSuffix(ref, "/") || strings.HasSuffix(ref, ".") {
		return fmt.Errorf("%w: unsafe ref boundary %q", ErrInvalidBranchRef, proto.RedactPreview(ref, 64))
	}
	if strings.Contains(ref, "..") || strings.Contains(ref, "//") || strings.Contains(ref, "@{") || strings.HasSuffix(ref, ".lock") {
		return fmt.Errorf("%w: forbidden sequence in ref %q", ErrInvalidBranchRef, proto.RedactPreview(ref, 64))
	}
	for _, seg := range strings.Split(ref, "/") {
		if seg == "" || seg == "." || seg == ".." || strings.HasPrefix(seg, ".") || strings.HasSuffix(seg, ".lock") {
			return fmt.Errorf("%w: unsafe ref segment %q", ErrInvalidBranchRef, proto.RedactPreview(ref, 64))
		}
	}
	if !gitBranchRefRegex.MatchString(ref) {
		return fmt.Errorf("%w: disallowed characters in ref %q", ErrInvalidBranchRef, proto.RedactPreview(ref, 64))
	}
	return nil
}

// SanitizeEnvHintKeys filters candidate environment keys down to a sorted, deduplicated list
// of strictly allowlisted non-secret key names. Secret patterns and key=value pairs are always dropped.
func SanitizeEnvHintKeys(keys []string) []string {
	out := make([]string, 0, len(keys))
	seen := make(map[string]struct{}, len(keys))
	for _, raw := range keys {
		if strings.ContainsRune(raw, '=') || hasControlChars(raw) || !utf8.ValidString(raw) {
			continue
		}
		k := strings.ToUpper(strings.TrimSpace(raw))
		if k == "" {
			continue
		}
		if _, allowed := allowedEnvHintKeys[k]; !allowed {
			continue
		}
		blocked := false
		for _, sub := range forbiddenEnvKeySubstrings {
			if strings.Contains(k, sub) {
				blocked = true
				break
			}
		}
		if blocked {
			continue
		}
		if _, dup := seen[k]; dup {
			continue
		}
		seen[k] = struct{}{}
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// EvaluateHandoffHint returns a handoff suggestion when the local Mac is on low battery
// (< 20% unplugged) or has been running an active session >= 30 minutes and bestRemoteScore
// meets the eligibility floor (>= 50.0 on a 0..100 scale).
func EvaluateHandoffHint(batteryPct int, onAC bool, activeMinutes int, bestRemoteScore float64) *HandoffSuggestion {
	if math.IsNaN(bestRemoteScore) || math.IsInf(bestRemoteScore, 0) || bestRemoteScore < HandoffMinRemoteNodeScore {
		return nil
	}
	lowBattery := batteryPct > 0 && batteryPct < HandoffLowBatteryPercent && !onAC
	longSession := activeMinutes >= HandoffLongRunMinutes
	if !lowBattery && !longSession {
		return nil
	}
	reason := ""
	switch {
	case lowBattery && longSession:
		reason = fmt.Sprintf("low battery (%d%% unplugged) and active session (%dm >= 30m)", batteryPct, activeMinutes)
	case lowBattery:
		reason = fmt.Sprintf("low battery (%d%% unplugged)", batteryPct)
	default:
		reason = fmt.Sprintf("active session (%dm >= 30m)", activeMinutes)
	}
	return &HandoffSuggestion{
		Reason:           reason,
		RecommendedScore: roundScore(bestRemoteScore),
	}
}

func isTier3RemoteTier(tier string) bool {
	switch strings.ToLower(strings.TrimSpace(tier)) {
	case "mesh_netd", "tier3", "tier_3", "tier-3", "3":
		return true
	default:
		return false
	}
}

// EvaluateHandoffSuggestion picks the highest-scoring eligible remote Tier 3 node and returns a
// populated HandoffSuggestion when low-battery or long-session thresholds trigger.
func EvaluateHandoffSuggestion(batteryPct int, onAC bool, activeMinutes int, ranked []NodeScoreResult) *HandoffSuggestion {
	var best *NodeScoreResult
	for i := range ranked {
		cand := &ranked[i]
		if !cand.Eligible {
			continue
		}
		if cand.NodeID == "local" || !isTier3RemoteTier(cand.Tier) {
			continue
		}
		if best == nil || cand.Score > best.Score {
			best = cand
		}
	}
	if best == nil {
		return nil
	}
	hint := EvaluateHandoffHint(batteryPct, onAC, activeMinutes, best.Score)
	if hint == nil {
		return nil
	}
	hint.RecommendedNodeID = best.NodeID
	hint.RecommendedNodeLabel = best.Label
	return hint
}

// PrepareHandoff builds a cross-machine HandoffPackage directly via sanitized Git invocations
// (zero shell, --literal-pathspecs, --no-ext-diff, --no-textconv), creates the temp branch ref
// at HEAD without mutating the working tree, collects bounded status and unified diff (<= 2 MiB),
// redacts the summary, and strictly strips env values/non-allowlisted env keys.
func PrepareHandoff(ctx context.Context, req HandoffRequest) (HandoffPackage, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, defaultGitTimeout)
		defer cancel()
	}

	rawRepo := strings.TrimSpace(req.RepoRoot)
	if rawRepo == "" || len(rawRepo) > 4096 || hasControlChars(rawRepo) || !utf8.ValidString(rawRepo) {
		return HandoffPackage{}, fmt.Errorf("%w: repoRoot is required", ErrInvalidPath)
	}
	absRepo, err := filepath.Abs(rawRepo)
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	if err := verifyNoSymlinkAncestors(absRepo); err != nil {
		return HandoffPackage{}, err
	}
	repoInfo, err := os.Lstat(absRepo)
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	if repoInfo.Mode()&os.ModeSymlink != 0 {
		return HandoffPackage{}, fmt.Errorf("%w: repoRoot is a symlink", ErrSymlinkForbidden)
	}
	if !repoInfo.IsDir() {
		return HandoffPackage{}, fmt.Errorf("%w: repoRoot is not a directory", ErrInvalidPath)
	}

	targetNode, err := validateSafeID(req.TargetNode, "targetNode", true)
	if err != nil {
		return HandoffPackage{}, err
	}
	sourceNode, err := validateSafeID(req.SourceNode, "sourceNode", false)
	if err != nil {
		return HandoffPackage{}, err
	}
	if sourceNode == "" {
		sourceNode = "local"
	}

	topOut, _, err := runGitBounded(ctx, absRepo, 8192, "rev-parse", "--show-toplevel")
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("%w: %v", ErrNotGitRepo, err)
	}
	repoRoot := strings.TrimSpace(string(topOut))
	if repoRoot == "" {
		return HandoffPackage{}, ErrNotGitRepo
	}

	headOut, _, err := runGitBounded(ctx, repoRoot, 256, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("resolve HEAD commit: %w", err)
	}
	baseCommit := strings.TrimSpace(string(headOut))
	if !gitSHARegex.MatchString(baseCommit) {
		return HandoffPackage{}, fmt.Errorf("unexpected HEAD commit SHA %q", proto.RedactPreview(baseCommit, 32))
	}

	shortID := newShortHexID()
	tempBranch := strings.TrimSpace(req.Branch)
	if tempBranch == "" {
		tempBranch = HandoffBranchPrefix + shortID
	}
	if !strings.HasPrefix(tempBranch, HandoffBranchPrefix) || len(tempBranch) <= len(HandoffBranchPrefix) {
		return HandoffPackage{}, fmt.Errorf("%w: handoff branch must start with %q", ErrInvalidBranchRef, HandoffBranchPrefix)
	}
	if err := ValidateSafeGitBranchRef(tempBranch); err != nil {
		return HandoffPackage{}, err
	}

	// Strictly create-only ref creation (all-zero old OID prevents overwriting any existing branch).
	fullRef := "refs/heads/" + tempBranch
	zeroOID := strings.Repeat("0", len(baseCommit))
	if _, _, err := runGitBounded(ctx, repoRoot, 1024, "update-ref", fullRef, baseCommit, zeroOID); err != nil {
		return HandoffPackage{}, fmt.Errorf("create handoff branch ref %s: %w", tempBranch, err)
	}

	statusBytes, _, err := runGitBounded(ctx, repoRoot, maxHandoffStatusBytes, "status", "--porcelain=v2")
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("collect git status: %w", err)
	}

	maxPatch := req.MaxPatchBytes
	if maxPatch <= 0 || maxPatch > MaxHandoffPatchBytes {
		maxPatch = MaxHandoffPatchBytes
	}
	patchBytes, truncated, err := runGitBounded(ctx, repoRoot, maxPatch, "diff", "--no-ext-diff", "--no-textconv", baseCommit)
	if err != nil {
		return HandoffPackage{}, fmt.Errorf("collect git diff: %w", err)
	}

	return HandoffPackage{
		ID:              "hoff-" + shortID,
		SourceNode:      sourceNode,
		TargetNode:      targetNode,
		TempBranch:      tempBranch,
		BaseCommit:      baseCommit,
		StatusPorcelain: string(statusBytes),
		Patch:           string(patchBytes),
		PatchBytes:      len(patchBytes),
		PatchTruncated:  truncated,
		SummaryRedacted: proto.RedactPreview(req.Summary, proto.DefaultMaxSummaryRunes),
		EnvHints:        SanitizeEnvHintKeys(req.EnvHintKeys),
		CreatedAtUnixMs: time.Now().UTC().UnixMilli(),
		LocalSuspended:  req.SuspendLocal,
	}, nil
}

func runGitBounded(ctx context.Context, dir string, maxBytes int, args ...string) ([]byte, bool, error) {
	if maxBytes <= 0 {
		maxBytes = MaxHandoffPatchBytes
	}
	cmdCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	fullArgs := make([]string, 0, len(args)+7)
	fullArgs = append(fullArgs, "--literal-pathspecs", "-c", "core.quotepath=false", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=")
	fullArgs = append(fullArgs, args...)

	cmd := exec.CommandContext(cmdCtx, "git", fullArgs...)
	cmd.Dir = dir
	cmd.Env = sanitizedGitEnv()

	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		return nil, false, err
	}
	var stderrBuf limitedWriter
	stderrBuf.limit = 8 * 1024
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		return nil, false, err
	}

	data, readErr := io.ReadAll(io.LimitReader(stdoutPipe, int64(maxBytes)+1))
	truncated := false
	if len(data) > maxBytes {
		truncated = true
		data = data[:maxBytes]
		cancel()
		_ = stdoutPipe.Close()
	}

	waitErr := cmd.Wait()
	if truncated {
		data = trimIncompleteTrailingUTF8(data)
		return data, true, nil
	}
	if readErr != nil {
		return nil, false, readErr
	}
	if waitErr != nil {
		msg := strings.TrimSpace(stderrBuf.buf.String())
		msg = strings.ReplaceAll(strings.ReplaceAll(msg, "\r", " "), "\n", " ")
		if msg != "" {
			return nil, false, fmt.Errorf("%v: %s", waitErr, proto.RedactPreview(msg, 200))
		}
		return nil, false, waitErr
	}
	return data, false, nil
}

// trimIncompleteTrailingUTF8 trims at most utf8.UTFMax-1 trailing bytes in O(1).
func trimIncompleteTrailingUTF8(data []byte) []byte {
	n := len(data)
	if n == 0 {
		return data
	}
	limit := n - utf8.UTFMax
	if limit < 0 {
		limit = 0
	}
	i := n - 1
	for i > limit && !utf8.RuneStart(data[i]) {
		i--
	}
	if utf8.RuneStart(data[i]) && !utf8.FullRune(data[i:]) {
		return data[:i]
	}
	return data
}

func sanitizedGitEnv() []string {
	base := os.Environ()
	out := make([]string, 0, len(base)+2)
	for _, kv := range base {
		eq := strings.IndexByte(kv, '=')
		if eq <= 0 {
			continue
		}
		key := strings.ToUpper(kv[:eq])
		if strings.HasPrefix(key, "GIT_CONFIG") {
			continue
		}
		switch key {
		case "GIT_EXTERNAL_DIFF",
			"GIT_DIFF_OPTS",
			"GIT_PAGER",
			"GIT_DIR",
			"GIT_WORK_TREE",
			"GIT_INDEX_FILE",
			"GIT_COMMON_DIR",
			"GIT_OBJECT_DIRECTORY",
			"GIT_ALTERNATE_OBJECT_DIRECTORIES",
			"GIT_EXEC_PATH",
			"GIT_TEMPLATE_DIR",
			"GIT_TERMINAL_PROMPT",
			"GIT_OPTIONAL_LOCKS",
			"PAGER":
			continue
		}
		out = append(out, kv)
	}
	out = append(out, "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0")
	return out
}

type limitedWriter struct {
	buf   bytes.Buffer
	limit int
}

func (w *limitedWriter) Write(p []byte) (int, error) {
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

func newShortHexID() string {
	var b [4]byte
	if _, err := rand.Read(b[:]); err == nil {
		return hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("%08x", time.Now().UnixNano()&0xffffffff)
}
