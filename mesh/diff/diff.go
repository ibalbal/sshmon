// Package diff provides a pure-stdlib, safe Git diff runner with in-process
// singleflight/debounce coalescing and an atomic 0600 per-workspace diff review
// comment store (Master Plan Section 7.2 M3 & Section 7.3).
package diff

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	// DefaultCollapseLineThreshold automatically flags files with more than 800
	// total changed lines (additions + deletions) as collapsed by default.
	DefaultCollapseLineThreshold = 800
	// DefaultMaxFilesInSummary caps the number of file stat entries returned.
	DefaultMaxFilesInSummary = 500
	// DefaultMaxPatchBytes is the default unified diff patch response cap (512 KiB).
	DefaultMaxPatchBytes = 512 * 1024
	// MaxPatchBytes is the hard upper bound for unified diff patch reads (2 MiB).
	MaxPatchBytes = 2 * 1024 * 1024
	// DefaultMinInterval is the default debounce cache window coalescing repeated
	// identical git diff invocations against subprocess storms (Section 7.3).
	DefaultMinInterval = 250 * time.Millisecond

	defaultGitTimeout    = 30 * time.Second
	maxSummaryOutputSize = 8 * 1024 * 1024
	maxCacheEntries      = 128
	maxRefBytes          = 256
	maxPathBytes         = 4096
)

var (
	// ErrInvalidRef is returned when a git ref argument contains unsafe syntax.
	ErrInvalidRef = errors.New("invalid git ref")
	// ErrInvalidPath is returned when a repository or relative file path is unsafe.
	ErrInvalidPath = errors.New("invalid path")
	// ErrPathEscape is returned when a target path or symlink escapes the repo root.
	ErrPathEscape = errors.New("path escapes repository root")
	// ErrNotGitRepo is returned when the requested directory is not inside a git work tree.
	ErrNotGitRepo = errors.New("not a git repository")
)

// FileStatus enumerates canonical camelCase file change kinds matching SSHMonCore.
type FileStatus string

const (
	StatusAdded       FileStatus = "added"
	StatusModified    FileStatus = "modified"
	StatusDeleted     FileStatus = "deleted"
	StatusRenamed     FileStatus = "renamed"
	StatusCopied      FileStatus = "copied"
	StatusTypeChanged FileStatus = "typeChanged"
	StatusUntracked   FileStatus = "untracked"
)

// DiffFileStat summarizes line delta and collapse metadata for one changed file.
type DiffFileStat struct {
	Path      string     `json:"path"`
	OldPath   string     `json:"oldPath,omitempty"`
	Status    FileStatus `json:"status"`
	Additions int        `json:"additions"`
	Deletions int        `json:"deletions"`
	Binary    bool       `json:"binary"`
	Collapsed bool       `json:"collapsed"`
}

// DiffSummary represents the aggregated file-level git diff status.
type DiffSummary struct {
	RepoRoot       string         `json:"repoRoot"`
	Branch         string         `json:"branch"`
	BaseRef        string         `json:"baseRef"`
	Staged         bool           `json:"staged"`
	Files          []DiffFileStat `json:"files"`
	TotalAdditions int            `json:"totalAdditions"`
	TotalDeletions int            `json:"totalDeletions"`
	Truncated      bool           `json:"truncated"`
}

func (s DiffSummary) clone() DiffSummary {
	out := s
	if s.Files == nil {
		out.Files = []DiffFileStat{}
	} else {
		out.Files = make([]DiffFileStat, len(s.Files))
		copy(out.Files, s.Files)
	}
	return out
}

// DiffPatch represents a bounded unified diff patch for a single repository file.
type DiffPatch struct {
	RepoRoot  string `json:"repoRoot"`
	BaseRef   string `json:"baseRef"`
	File      string `json:"file"`
	Staged    bool   `json:"staged"`
	Patch     string `json:"patch"`
	Bytes     int    `json:"bytes"`
	Truncated bool   `json:"truncated"`
	Binary    bool   `json:"binary"`
}

type gitExecFunc func(ctx context.Context, dir string, maxBytes int, args ...string) (stdout []byte, truncated bool, err error)

type flightCall[T any] struct {
	done chan struct{}
	val  T
	err  error
}

type cacheEntry[T any] struct {
	at  time.Time
	val T
}

// RunnerOption configures a Runner instance.
type RunnerOption func(*Runner)

// WithMinInterval sets the debounce cache TTL (0 disables caching while keeping
// concurrent in-flight singleflight coalescing active).
func WithMinInterval(d time.Duration) RunnerOption {
	return func(r *Runner) {
		if d < 0 {
			d = 0
		}
		r.minInterval = d
	}
}

// WithCollapseLineThreshold overrides DefaultCollapseLineThreshold when positive.
func WithCollapseLineThreshold(n int) RunnerOption {
	return func(r *Runner) {
		if n > 0 {
			r.collapseThreshold = n
		}
	}
}

// WithMaxFiles overrides DefaultMaxFilesInSummary when positive.
func WithMaxFiles(n int) RunnerOption {
	return func(r *Runner) {
		if n > 0 {
			r.maxFiles = n
		}
	}
}

// WithClock overrides the clock used for debounce TTL tracking.
func WithClock(now func() time.Time) RunnerOption {
	return func(r *Runner) {
		if now != nil {
			r.now = now
		}
	}
}

// Runner runs safe git diff operations with singleflight + debounce coalescing.
type Runner struct {
	minInterval       time.Duration
	collapseThreshold int
	maxFiles          int
	gitTimeout        time.Duration
	now               func() time.Time
	execGit           gitExecFunc

	mu              sync.Mutex
	summaryInflight map[string]*flightCall[DiffSummary]
	summaryCache    map[string]cacheEntry[DiffSummary]
	patchInflight   map[string]*flightCall[DiffPatch]
	patchCache      map[string]cacheEntry[DiffPatch]
}

// NewRunner constructs a Runner with safe defaults and optional overrides.
func NewRunner(opts ...RunnerOption) *Runner {
	r := &Runner{
		minInterval:       DefaultMinInterval,
		collapseThreshold: DefaultCollapseLineThreshold,
		maxFiles:          DefaultMaxFilesInSummary,
		gitTimeout:        defaultGitTimeout,
		now:               time.Now,
		execGit:           runGitBounded,
		summaryInflight:   make(map[string]*flightCall[DiffSummary]),
		summaryCache:      make(map[string]cacheEntry[DiffSummary]),
		patchInflight:     make(map[string]*flightCall[DiffPatch]),
		patchCache:        make(map[string]cacheEntry[DiffPatch]),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(r)
		}
	}
	return r
}

var defaultRunner = NewRunner()

// Summary computes a DiffSummary using the default coalescing Runner.
func Summary(ctx context.Context, repoPath, baseRef string, staged bool) (DiffSummary, error) {
	return defaultRunner.Summary(ctx, repoPath, baseRef, staged)
}

// Patch computes a bounded unified DiffPatch using the default coalescing Runner.
func Patch(ctx context.Context, repoPath, baseRef, relPath string, staged bool, maxBytes int) (DiffPatch, error) {
	return defaultRunner.Patch(ctx, repoPath, baseRef, relPath, staged, maxBytes)
}

// ValidateGitRef verifies that ref is safe to pass as a git revision argument.
// Empty ref is allowed (means working tree vs index or index vs HEAD).
func ValidateGitRef(ref string) (string, error) {
	if hasControlChars(ref) || !utf8.ValidString(ref) {
		return "", fmt.Errorf("%w: contains control characters or invalid UTF-8", ErrInvalidRef)
	}
	trimmed := strings.TrimSpace(ref)
	if trimmed == "" {
		return "", nil
	}
	if len(trimmed) > maxRefBytes {
		return "", fmt.Errorf("%w: exceeds %d byte limit", ErrInvalidRef, maxRefBytes)
	}
	if strings.HasPrefix(trimmed, "-") {
		return "", fmt.Errorf("%w: leading '-' is forbidden", ErrInvalidRef)
	}
	if strings.Contains(trimmed, "..") || strings.Contains(trimmed, "@{") {
		return "", fmt.Errorf("%w: traversal or reflog syntax is forbidden", ErrInvalidRef)
	}
	if strings.ContainsAny(trimmed, " \t\\:*?[]") {
		return "", fmt.Errorf("%w: contains forbidden characters", ErrInvalidRef)
	}
	if strings.HasPrefix(trimmed, "/") || strings.HasSuffix(trimmed, "/") || strings.HasSuffix(trimmed, ".") || strings.HasSuffix(trimmed, ".lock") {
		return "", fmt.Errorf("%w: malformed ref name", ErrInvalidRef)
	}
	return trimmed, nil
}

// ValidateRelPath verifies a repository-relative slash path and rejects option
// injection (leading '-'), path traversal ('..'), NUL/control bytes, absolute
// paths, backslashes, and .git metadata paths.
func ValidateRelPath(raw string) (string, error) {
	if hasControlChars(raw) || !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: contains control characters or invalid UTF-8", ErrInvalidPath)
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("%w: relative file path is required", ErrInvalidPath)
	}
	if len(trimmed) > maxPathBytes {
		return "", fmt.Errorf("%w: exceeds %d byte limit", ErrInvalidPath, maxPathBytes)
	}
	if strings.HasPrefix(trimmed, "-") {
		return "", fmt.Errorf("%w: leading '-' is forbidden", ErrInvalidPath)
	}
	if strings.ContainsRune(trimmed, '\\') {
		return "", fmt.Errorf("%w: backslash is forbidden", ErrInvalidPath)
	}
	if strings.ContainsRune(trimmed, ':') {
		return "", fmt.Errorf("%w: ':' pathspec magic is forbidden", ErrInvalidPath)
	}
	if strings.HasPrefix(trimmed, "/") || filepath.IsAbs(trimmed) {
		return "", fmt.Errorf("%w: absolute path is forbidden", ErrInvalidPath)
	}
	for _, seg := range strings.Split(trimmed, "/") {
		if seg == ".." {
			return "", fmt.Errorf("%w: '..' traversal is forbidden", ErrPathEscape)
		}
		if strings.EqualFold(seg, ".git") {
			return "", fmt.Errorf("%w: .git metadata path is forbidden", ErrPathEscape)
		}
	}
	cleaned := path.Clean(trimmed)
	if cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") || strings.HasPrefix(cleaned, "/") || strings.HasPrefix(cleaned, "-") {
		return "", fmt.Errorf("%w: escapes repository root", ErrPathEscape)
	}
	for _, seg := range strings.Split(cleaned, "/") {
		if strings.EqualFold(seg, ".git") {
			return "", fmt.Errorf("%w: .git metadata path is forbidden", ErrPathEscape)
		}
	}
	return cleaned, nil
}

// ValidateRepoPath checks basic safety on a local repository path argument.
func ValidateRepoPath(raw string) (string, error) {
	if hasControlChars(raw) || !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: repo path contains control characters or invalid UTF-8", ErrInvalidPath)
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("%w: repo path is required", ErrInvalidPath)
	}
	if len(trimmed) > maxPathBytes {
		return "", fmt.Errorf("%w: repo path exceeds %d byte limit", ErrInvalidPath, maxPathBytes)
	}
	if strings.HasPrefix(trimmed, "-") {
		return "", fmt.Errorf("%w: repo path must not start with '-'", ErrInvalidPath)
	}
	return trimmed, nil
}

// ResolveRepoRoot resolves repoPath to its canonical symlink-resolved git top-level directory.
func (r *Runner) ResolveRepoRoot(ctx context.Context, repoPath string) (string, error) {
	clean, err := ValidateRepoPath(repoPath)
	if err != nil {
		return "", err
	}
	abs, err := filepath.Abs(clean)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	evalDir, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrInvalidPath, err)
	}
	info, err := os.Stat(evalDir)
	if err != nil || !info.IsDir() {
		return "", fmt.Errorf("%w: repository directory does not exist", ErrInvalidPath)
	}
	out, _, err := r.execGit(ctx, evalDir, 16*1024, "rev-parse", "--show-toplevel")
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrNotGitRepo, err)
	}
	top := strings.TrimSpace(string(out))
	if top == "" {
		return "", ErrNotGitRepo
	}
	evalTop, err := filepath.EvalSymlinks(top)
	if err != nil {
		return "", fmt.Errorf("%w: resolve toplevel: %v", ErrNotGitRepo, err)
	}
	return evalTop, nil
}

// Summary returns file-level git diff statistics for repoPath, coalescing
// concurrent or bursty identical calls via singleflight and debounce TTL.
func (r *Runner) Summary(ctx context.Context, repoPath, baseRef string, staged bool) (DiffSummary, error) {
	ref, err := ValidateGitRef(baseRef)
	if err != nil {
		return DiffSummary{}, err
	}
	repoRoot, err := r.ResolveRepoRoot(ctx, repoPath)
	if err != nil {
		return DiffSummary{}, err
	}
	key := fmt.Sprintf("sum\x00%s\x00%s\x00%t", repoRoot, ref, staged)

	r.mu.Lock()
	if r.minInterval > 0 {
		if entry, ok := r.summaryCache[key]; ok && r.now().Sub(entry.at) < r.minInterval {
			cloned := entry.val.clone()
			r.mu.Unlock()
			return cloned, nil
		}
	}
	if call, ok := r.summaryInflight[key]; ok {
		r.mu.Unlock()
		select {
		case <-call.done:
			if call.err != nil {
				return DiffSummary{}, call.err
			}
			return call.val.clone(), nil
		case <-ctx.Done():
			return DiffSummary{}, ctx.Err()
		}
	}
	call := &flightCall[DiffSummary]{done: make(chan struct{})}
	r.summaryInflight[key] = call
	r.mu.Unlock()

	go func() {
		runCtx, cancel := context.WithTimeout(context.Background(), r.gitTimeout)
		defer cancel()
		val, runErr := r.computeSummary(runCtx, repoRoot, ref, staged)
		call.val = val
		call.err = runErr

		r.mu.Lock()
		delete(r.summaryInflight, key)
		if runErr == nil && r.minInterval > 0 {
			pruneCacheLocked(r.summaryCache, r.now(), r.minInterval)
			r.summaryCache[key] = cacheEntry[DiffSummary]{at: r.now(), val: val.clone()}
		}
		r.mu.Unlock()
		close(call.done)
	}()

	select {
	case <-call.done:
		if call.err != nil {
			return DiffSummary{}, call.err
		}
		return call.val.clone(), nil
	case <-ctx.Done():
		return DiffSummary{}, ctx.Err()
	}
}

func (r *Runner) computeSummary(ctx context.Context, repoRoot, baseRef string, staged bool) (DiffSummary, error) {
	branch := r.currentBranch(ctx, repoRoot)

	baseArgs := []string{"diff", "--no-ext-diff", "--no-textconv", "--no-color", "-M", "-z"}
	if staged {
		baseArgs = append(baseArgs, "--cached")
	}

	nameArgs := append(append([]string(nil), baseArgs...), "--name-status")
	numArgs := append(append([]string(nil), baseArgs...), "--numstat")
	if baseRef != "" {
		nameArgs = append(nameArgs, baseRef)
		numArgs = append(numArgs, baseRef)
	}
	nameArgs = append(nameArgs, "--")
	numArgs = append(numArgs, "--")

	nameOut, nameTrunc, err := r.execGit(ctx, repoRoot, maxSummaryOutputSize, nameArgs...)
	if err != nil {
		return DiffSummary{}, fmt.Errorf("git diff --name-status: %w", err)
	}
	numOut, numTrunc, err := r.execGit(ctx, repoRoot, maxSummaryOutputSize, numArgs...)
	if err != nil {
		return DiffSummary{}, fmt.Errorf("git diff --numstat: %w", err)
	}

	files := parseNameStatusZ(nameOut)
	numStats := parseNumStatZ(numOut)

	byPath := make(map[string]int, len(files))
	for i := range files {
		byPath[files[i].Path] = i
	}
	for _, ns := range numStats {
		if idx, ok := byPath[ns.path]; ok {
			files[idx].Additions = ns.additions
			files[idx].Deletions = ns.deletions
			files[idx].Binary = ns.binary
			if files[idx].OldPath == "" && ns.oldPath != "" {
				files[idx].OldPath = ns.oldPath
			}
		} else {
			st := StatusModified
			if ns.oldPath != "" {
				st = StatusRenamed
			}
			byPath[ns.path] = len(files)
			files = append(files, DiffFileStat{
				Path:      ns.path,
				OldPath:   ns.oldPath,
				Status:    st,
				Additions: ns.additions,
				Deletions: ns.deletions,
				Binary:    ns.binary,
			})
		}
	}

	totalAdd := 0
	totalDel := 0
	for i := range files {
		totalAdd += files[i].Additions
		totalDel += files[i].Deletions
		files[i].Collapsed = files[i].Binary || (files[i].Additions+files[i].Deletions) > r.collapseThreshold
	}

	truncated := nameTrunc || numTrunc
	if r.maxFiles > 0 && len(files) > r.maxFiles {
		files = files[:r.maxFiles]
		truncated = true
	}
	if files == nil {
		files = []DiffFileStat{}
	}

	return DiffSummary{
		RepoRoot:       repoRoot,
		Branch:         branch,
		BaseRef:        baseRef,
		Staged:         staged,
		Files:          files,
		TotalAdditions: totalAdd,
		TotalDeletions: totalDel,
		Truncated:      truncated,
	}, nil
}

// Patch returns a bounded unified diff for relPath inside repoPath, rejecting
// any path or symlink escaping repoRoot (via EvalSymlinks).
func (r *Runner) Patch(ctx context.Context, repoPath, baseRef, relPath string, staged bool, maxBytes int) (DiffPatch, error) {
	ref, err := ValidateGitRef(baseRef)
	if err != nil {
		return DiffPatch{}, err
	}
	cleanRel, err := ValidateRelPath(relPath)
	if err != nil {
		return DiffPatch{}, err
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxPatchBytes
	}
	if maxBytes > MaxPatchBytes {
		maxBytes = MaxPatchBytes
	}
	repoRoot, err := r.ResolveRepoRoot(ctx, repoPath)
	if err != nil {
		return DiffPatch{}, err
	}
	if err := ensurePathWithinRepo(repoRoot, cleanRel); err != nil {
		return DiffPatch{}, err
	}

	key := fmt.Sprintf("pat\x00%s\x00%s\x00%s\x00%t\x00%d", repoRoot, ref, cleanRel, staged, maxBytes)

	r.mu.Lock()
	if r.minInterval > 0 {
		if entry, ok := r.patchCache[key]; ok && r.now().Sub(entry.at) < r.minInterval {
			val := entry.val
			r.mu.Unlock()
			return val, nil
		}
	}
	if call, ok := r.patchInflight[key]; ok {
		r.mu.Unlock()
		select {
		case <-call.done:
			if call.err != nil {
				return DiffPatch{}, call.err
			}
			return call.val, nil
		case <-ctx.Done():
			return DiffPatch{}, ctx.Err()
		}
	}
	call := &flightCall[DiffPatch]{done: make(chan struct{})}
	r.patchInflight[key] = call
	r.mu.Unlock()

	go func() {
		runCtx, cancel := context.WithTimeout(context.Background(), r.gitTimeout)
		defer cancel()
		args := []string{"diff", "--no-ext-diff", "--no-textconv", "--no-color", "-M"}
		if staged {
			args = append(args, "--cached")
		}
		if ref != "" {
			args = append(args, ref)
		}
		args = append(args, "--", cleanRel)

		out, truncated, runErr := r.execGit(runCtx, repoRoot, maxBytes, args...)
		var val DiffPatch
		if runErr == nil {
			patchStr := string(out)
			val = DiffPatch{
				RepoRoot:  repoRoot,
				BaseRef:   ref,
				File:      cleanRel,
				Staged:    staged,
				Patch:     patchStr,
				Bytes:     len(out),
				Truncated: truncated,
				Binary:    isBinaryPatchOutput(patchStr),
			}
		} else {
			runErr = fmt.Errorf("git diff patch: %w", runErr)
		}
		call.val = val
		call.err = runErr

		r.mu.Lock()
		delete(r.patchInflight, key)
		if runErr == nil && r.minInterval > 0 {
			pruneCacheLocked(r.patchCache, r.now(), r.minInterval)
			r.patchCache[key] = cacheEntry[DiffPatch]{at: r.now(), val: val}
		}
		r.mu.Unlock()
		close(call.done)
	}()

	select {
	case <-call.done:
		if call.err != nil {
			return DiffPatch{}, call.err
		}
		return call.val, nil
	case <-ctx.Done():
		return DiffPatch{}, ctx.Err()
	}
}

func (r *Runner) currentBranch(ctx context.Context, repoRoot string) string {
	out, _, err := r.execGit(ctx, repoRoot, 1024, "symbolic-ref", "--short", "-q", "HEAD")
	if err == nil {
		if b := strings.TrimSpace(string(out)); b != "" {
			return b
		}
	}
	out, _, err = r.execGit(ctx, repoRoot, 1024, "rev-parse", "--short", "-q", "HEAD")
	if err == nil {
		return strings.TrimSpace(string(out))
	}
	return ""
}

// ensurePathWithinRepo fails closed if cleanRel (or any symlink along its path,
// including dangling symlinks pointing outside repoRoot) escapes repoRoot.
func ensurePathWithinRepo(repoRoot, cleanRel string) error {
	evalRoot, err := filepath.EvalSymlinks(repoRoot)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrPathEscape, err)
	}
	full := filepath.Join(evalRoot, filepath.FromSlash(cleanRel))
	if !isWithinRoot(evalRoot, full) {
		return ErrPathEscape
	}

	// Check every path segment from repoRoot downward using Lstat so symlinks
	// escaping repoRoot (even dangling ones or parent directory symlinks of a
	// deleted leaf) are rejected fail-closed.
	cur := evalRoot
	for _, seg := range strings.Split(cleanRel, "/") {
		cur = filepath.Join(cur, seg)
		info, lerr := os.Lstat(cur)
		if lerr != nil {
			if errors.Is(lerr, os.ErrNotExist) {
				break
			}
			return fmt.Errorf("%w: %v", ErrPathEscape, lerr)
		}
		if info.Mode()&os.ModeSymlink != 0 {
			resolved, rerr := filepath.EvalSymlinks(cur)
			if rerr != nil {
				// Dangling symlink: inspect link target manually; fail closed if outside root.
				target, readErr := os.Readlink(cur)
				if readErr != nil {
					return fmt.Errorf("%w: unreadable symlink", ErrPathEscape)
				}
				candidate := target
				if !filepath.IsAbs(candidate) {
					candidate = filepath.Join(filepath.Dir(cur), target)
				}
				candidate = filepath.Clean(candidate)
				if !isWithinRoot(evalRoot, candidate) {
					return fmt.Errorf("%w: symlink targets outside repository", ErrPathEscape)
				}
				return fmt.Errorf("%w: dangling symlink target unverified", ErrPathEscape)
			}
			if !isWithinRoot(evalRoot, resolved) {
				return fmt.Errorf("%w: symlink escapes repository root", ErrPathEscape)
			}
			if hasGitMetadataSegment(evalRoot, resolved) {
				return fmt.Errorf("%w: symlink resolves into .git metadata", ErrPathEscape)
			}
		}
	}

	if _, serr := os.Lstat(full); serr == nil {
		resolved, rerr := filepath.EvalSymlinks(full)
		if rerr != nil || !isWithinRoot(evalRoot, resolved) {
			return fmt.Errorf("%w: resolved path escapes repository root", ErrPathEscape)
		}
		if hasGitMetadataSegment(evalRoot, resolved) {
			return fmt.Errorf("%w: resolved path enters .git metadata", ErrPathEscape)
		}
	}
	return nil
}

func hasGitMetadataSegment(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return true
	}
	for _, seg := range strings.Split(filepath.ToSlash(rel), "/") {
		if strings.EqualFold(seg, ".git") {
			return true
		}
	}
	return false
}

func isWithinRoot(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return false
	}
	if rel == "." {
		return true
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return false
	}
	return true
}

func parseNameStatusZ(raw []byte) []DiffFileStat {
	if len(raw) == 0 {
		return nil
	}
	parts := bytes.Split(raw, []byte{0})
	out := make([]DiffFileStat, 0, len(parts)/2)
	for i := 0; i < len(parts); {
		code := string(parts[i])
		i++
		if code == "" {
			continue
		}
		lead := code[0]
		switch lead {
		case 'R', 'C':
			if i+1 >= len(parts) {
				return out
			}
			oldP := string(parts[i])
			newP := string(parts[i+1])
			i += 2
			st := StatusRenamed
			if lead == 'C' {
				st = StatusCopied
			}
			out = append(out, DiffFileStat{
				Path:    newP,
				OldPath: oldP,
				Status:  st,
			})
		default:
			if i >= len(parts) {
				return out
			}
			p := string(parts[i])
			i++
			out = append(out, DiffFileStat{
				Path:   p,
				Status: mapGitStatusCode(lead),
			})
		}
	}
	return out
}

func mapGitStatusCode(lead byte) FileStatus {
	switch lead {
	case 'A':
		return StatusAdded
	case 'D':
		return StatusDeleted
	case 'R':
		return StatusRenamed
	case 'C':
		return StatusCopied
	case 'T':
		return StatusTypeChanged
	case '?':
		return StatusUntracked
	default:
		return StatusModified
	}
}

type numStatEntry struct {
	path      string
	oldPath   string
	additions int
	deletions int
	binary    bool
}

func parseNumStatZ(raw []byte) []numStatEntry {
	if len(raw) == 0 {
		return nil
	}
	parts := bytes.Split(raw, []byte{0})
	out := make([]numStatEntry, 0, len(parts))
	for i := 0; i < len(parts); {
		tok := string(parts[i])
		i++
		if tok == "" {
			continue
		}
		tab1 := strings.IndexByte(tok, '\t')
		if tab1 < 0 {
			continue
		}
		tab2Rel := strings.IndexByte(tok[tab1+1:], '\t')
		if tab2Rel < 0 {
			continue
		}
		tab2 := tab1 + 1 + tab2Rel
		addStr := tok[:tab1]
		delStr := tok[tab1+1 : tab2]
		pathPart := tok[tab2+1:]

		var entry numStatEntry
		if addStr == "-" || delStr == "-" {
			entry.binary = true
		} else {
			entry.additions, _ = strconv.Atoi(addStr)
			entry.deletions, _ = strconv.Atoi(delStr)
		}
		if pathPart == "" {
			// Rename/copy under `git diff --numstat -z`: followed by oldPath\0newPath\0.
			if i+1 >= len(parts) {
				return out
			}
			entry.oldPath = string(parts[i])
			entry.path = string(parts[i+1])
			i += 2
		} else {
			entry.path = pathPart
		}
		out = append(out, entry)
	}
	return out
}

func isBinaryPatchOutput(patch string) bool {
	if strings.Contains(patch, "\nGIT binary patch\n") || strings.HasPrefix(patch, "GIT binary patch\n") {
		return true
	}
	for _, line := range strings.Split(patch, "\n") {
		if strings.HasPrefix(line, "Binary files ") && strings.HasSuffix(line, " differ") {
			return true
		}
	}
	return false
}

func runGitBounded(ctx context.Context, dir string, maxBytes int, args ...string) ([]byte, bool, error) {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxPatchBytes
	}
	cmdCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	fullArgs := make([]string, 0, len(args)+5)
	fullArgs = append(fullArgs, "--literal-pathspecs", "-c", "core.quotepath=false", "-c", "core.fsmonitor=false")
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
		// Stop git promptly instead of reading gigabytes of output.
		cancel()
		_ = stdoutPipe.Close()
	}

	waitErr := cmd.Wait()
	if truncated {
		// Trim only an incomplete trailing multi-byte UTF-8 sequence in O(1)
		// without rescanning the full buffer or discarding valid non-UTF-8 bytes.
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
			return nil, false, fmt.Errorf("%v: %s", waitErr, msg)
		}
		return nil, false, waitErr
	}
	return data, false, nil
}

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

func pruneCacheLocked[T any](m map[string]cacheEntry[T], now time.Time, ttl time.Duration) {
	for k, v := range m {
		if now.Sub(v.at) >= ttl {
			delete(m, k)
		}
	}
	for len(m) >= maxCacheEntries {
		var oldestKey string
		var oldestTime time.Time
		first := true
		for k, v := range m {
			if first || v.at.Before(oldestTime) {
				oldestKey = k
				oldestTime = v.at
				first = false
			}
		}
		if first {
			break
		}
		delete(m, oldestKey)
	}
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}
