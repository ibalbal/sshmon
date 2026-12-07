package worktree

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

const (
	CloneMethodAPFS         = "apfs_clonefile"
	CloneMethodCopyFallback = "copy_fallback"

	defaultHookTimeout    = 2 * time.Minute
	maxHookOutputRunes    = 1024
	maxHookOutputBytes    = 64 * 1024
	maxSleepStateBytes    = 1024 * 1024
	defaultWorktreeIDSize = 12
)

var (
	// ErrPathEscape is returned when a worktree or relative file path escapes its allowed root.
	ErrPathEscape = errors.New("path escapes allowed directory")
	// ErrSymlinkForbidden is returned when a disallowed symlink is encountered.
	ErrSymlinkForbidden = errors.New("symlink is forbidden")
	// ErrDirtyWorktree is returned when closing a worktree with uncommitted or untracked changes without Force.
	ErrDirtyWorktree = errors.New("worktree has uncommitted changes")
	// ErrUnmergedBranch is returned when closing a worktree with commits unmerged into the base branch without Force.
	ErrUnmergedBranch = errors.New("worktree branch has unmerged commits")
	// ErrArchiveHookFailed is returned when hooks.archive exits non-zero and gateRemovalOnArchiveHook is true.
	ErrArchiveHookFailed = errors.New("archive hook failed and blocked worktree removal")
	// ErrMainWorktreeProtected is returned when attempting to remove the primary repository worktree.
	ErrMainWorktreeProtected = errors.New("refusing to remove main repository worktree")
	// ErrWorktreeNotFound is returned when the requested worktree path is not registered with git.
	ErrWorktreeNotFound = errors.New("worktree not found")
	// ErrInvalidRef is returned for unsafe or malformed git branch/ref names.
	ErrInvalidRef = errors.New("invalid git ref name")
)

// WorktreeState represents the runtime lifecycle state of a worktree.
type WorktreeState string

const (
	WorktreeActive   WorktreeState = "active"
	WorktreeSleeping WorktreeState = "sleeping"
)

// ResumeRecord preserves metadata required to wake a sleeping worktree in place.
type ResumeRecord struct {
	WorktreeID     string `json:"worktreeId"`
	Path           string `json:"path,omitempty"`
	Branch         string `json:"branch,omitempty"`
	AgentKind      string `json:"agentKind,omitempty"`
	AgentSessionID string `json:"agentSessionId,omitempty"`
	LastSummary    string `json:"lastSummary,omitempty"`
	SleptAtMs      int64  `json:"sleptAtMs"`
}

// WorktreeInfo describes a single entry returned by `git worktree list --porcelain -z`.
type WorktreeInfo struct {
	ID          string        `json:"id"`
	Path        string        `json:"path"`
	Head        string        `json:"head,omitempty"`
	Branch      string        `json:"branch,omitempty"`
	Bare        bool          `json:"bare,omitempty"`
	Detached    bool          `json:"detached,omitempty"`
	Locked      bool          `json:"locked,omitempty"`
	LockReason  string        `json:"lockReason,omitempty"`
	Prunable    bool          `json:"prunable,omitempty"`
	PruneReason string        `json:"pruneReason,omitempty"`
	IsMain      bool          `json:"isMain,omitempty"`
	State       WorktreeState `json:"state"`
	Resume      *ResumeRecord `json:"resume,omitempty"`
}

// CreateRequest configures worktree creation.
type CreateRequest struct {
	RepoRoot          string
	BaseDir           string   // Allowed parent directory; falls back to Manager.AllowedBaseDir.
	WorktreePath      string   // Relative to BaseDir or absolute path strictly inside BaseDir.
	Branch            string   // New branch name (git worktree add -b) unless UseExistingBranch is true.
	BaseRef           string   // Base ref/commit (defaults to Config.DefaultBranch or HEAD).
	UseExistingBranch bool     // Attach an existing local branch instead of passing -b.
	Config            *Config  // Optional parsed airtty.yaml configuration.
	RawConfig         []byte   // Optional raw airtty.yaml bytes verified via TrustStore when present.
	RunSetupHook      bool     // Execute Config.Hooks.Setup when explicitly enabled.
	CopyFiles         []string // Optional override/extra relative copyFiles paths.
	APFSCloneDirs     []string // Optional override/extra relative apfsCloneDirs paths.
}

// CreateResult reports the newly created worktree and hydrated files/directories.
type CreateResult struct {
	Worktree     WorktreeInfo      `json:"worktree"`
	CopiedFiles  []string          `json:"copiedFiles,omitempty"`
	ClonedDirs   map[string]string `json:"clonedDirs,omitempty"`
	SetupHookRan bool              `json:"setupHookRan,omitempty"`
	SetupOutput  string            `json:"setupOutput,omitempty"`
}

// CloseRequest configures guarded worktree removal.
type CloseRequest struct {
	RepoRoot        string
	WorktreePath    string
	BaseBranch      string  // Comparison ref for unmerged commit detection.
	Force           bool    // Overrides dirty/unmerged/archive-hook gates.
	DeleteBranch    bool    // Also delete the associated branch after removal.
	Config          *Config // Optional parsed airtty.yaml configuration.
	RawConfig       []byte  // Optional raw airtty.yaml bytes verified via TrustStore when present.
	SkipArchiveHook bool    // Suppresses hooks.archive execution.
}

// CloseResult summarizes a worktree removal outcome.
type CloseResult struct {
	Removed         bool   `json:"removed"`
	BranchDeleted   bool   `json:"branchDeleted,omitempty"`
	ArchiveHookRan  bool   `json:"archiveHookRan,omitempty"`
	ArchiveHookErr  string `json:"archiveHookErr,omitempty"`
	ArchiveOutput   string `json:"archiveOutput,omitempty"`
	DirtyFilesCount int    `json:"dirtyFilesCount,omitempty"`
	UnmergedCommits int    `json:"unmergedCommits,omitempty"`
}

// ManagerOption customizes a Manager instance.
type ManagerOption func(*Manager)

// WithAllowedBaseDir configures the default parent directory allowed for Create.
func WithAllowedBaseDir(dir string) ManagerOption {
	return func(m *Manager) { m.allowedBaseDir = dir }
}

// WithTrustStore attaches a ConfigTrustStore verified before executing hooks.
func WithTrustStore(store *ConfigTrustStore) ManagerOption {
	return func(m *Manager) { m.trustStore = store }
}

// WithSleepStateFile persists sleeping worktree records atomically with mode 0600.
func WithSleepStateFile(path string) ManagerOption {
	return func(m *Manager) { m.sleepStateFile = path }
}

// WithHookTimeout overrides the shell hook execution timeout.
func WithHookTimeout(d time.Duration) ManagerOption {
	return func(m *Manager) {
		if d > 0 {
			m.hookTimeout = d
		}
	}
}

// SleepOption supplies optional resume metadata to SetSleep.
type SleepOption func(*ResumeRecord)

// WithResumeRecord populates branch/agent/session metadata saved while sleeping.
func WithResumeRecord(rec ResumeRecord) SleepOption {
	return func(dst *ResumeRecord) {
		dst.Path = rec.Path
		dst.Branch = rec.Branch
		dst.AgentKind = rec.AgentKind
		dst.AgentSessionID = rec.AgentSessionID
		dst.LastSummary = proto.RedactPreview(rec.LastSummary, proto.DefaultMaxSummaryRunes)
	}
}

// Manager manages Git worktrees with path-escape protection, APFS clonefile(2)
// hydration, sleep/wake metadata, and dirty/unmerged/hook removal gates.
type Manager struct {
	allowedBaseDir string
	trustStore     *ConfigTrustStore
	sleepStateFile string
	hookTimeout    time.Duration
	now            func() time.Time
	cloneDirFn     func(ctx context.Context, src, dst string) (string, error)

	mu       sync.Mutex
	sleeping map[string]ResumeRecord
	loaded   bool
}

// NewManager constructs a Worktree Manager.
func NewManager(opts ...ManagerOption) *Manager {
	m := &Manager{
		hookTimeout: defaultHookTimeout,
		now:         time.Now,
		cloneDirFn:  cloneDirectory,
		sleeping:    make(map[string]ResumeRecord),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(m)
		}
	}
	return m
}

// WorktreeID derives a deterministic short identifier from a worktree path.
func WorktreeID(wtPath string) string {
	clean := canonicalBestEffort(wtPath)
	sum := sha256.Sum256([]byte(clean))
	return "wt-" + hex.EncodeToString(sum[:])[:defaultWorktreeIDSize]
}

// ParseWorktreeListPorcelainZ parses output from `git worktree list --porcelain -z`.
// It safely handles paths containing spaces, quotes, UTF-8 characters, and newlines.
func ParseWorktreeListPorcelainZ(raw []byte) ([]WorktreeInfo, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	tokens := bytes.Split(raw, []byte{0})
	var result []WorktreeInfo
	var cur *WorktreeInfo
	flush := func() {
		if cur == nil {
			return
		}
		cur.ID = WorktreeID(cur.Path)
		cur.State = WorktreeActive
		if len(result) == 0 {
			cur.IsMain = true
		}
		result = append(result, *cur)
		cur = nil
	}

	for _, tokBytes := range tokens {
		if len(tokBytes) == 0 {
			flush()
			continue
		}
		tok := string(tokBytes)
		key, val, hasVal := strings.Cut(tok, " ")
		switch key {
		case "worktree":
			if cur != nil {
				flush()
			}
			if !hasVal || val == "" {
				return nil, errors.New("malformed git worktree porcelain entry: empty path")
			}
			cur = &WorktreeInfo{Path: val}
		case "HEAD":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: HEAD before worktree")
			}
			cur.Head = val
		case "branch":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: branch before worktree")
			}
			cur.Branch = strings.TrimPrefix(val, "refs/heads/")
		case "bare":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: bare before worktree")
			}
			cur.Bare = true
		case "detached":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: detached before worktree")
			}
			cur.Detached = true
		case "locked":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: locked before worktree")
			}
			cur.Locked = true
			if hasVal {
				cur.LockReason = val
			}
		case "prunable":
			if cur == nil {
				return nil, errors.New("malformed git worktree porcelain entry: prunable before worktree")
			}
			cur.Prunable = true
			if hasVal {
				cur.PruneReason = val
			}
		default:
			// Forward-compatible: ignore unknown future porcelain attributes inside a record.
			if cur == nil {
				return nil, fmt.Errorf("malformed git worktree porcelain entry: unexpected attribute %q", key)
			}
		}
	}
	flush()
	return result, nil
}

// List enumerates all registered worktrees for repoRoot via `git worktree list --porcelain -z`.
func (m *Manager) List(ctx context.Context, repoRoot string) ([]WorktreeInfo, error) {
	if strings.TrimSpace(repoRoot) == "" {
		return nil, errors.New("repoRoot is required")
	}
	out, err := runGit(ctx, repoRoot, "worktree", "list", "--porcelain", "-z")
	if err != nil {
		return nil, err
	}
	list, err := ParseWorktreeListPorcelainZ(out)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.ensureSleepLoadedLocked(); err != nil {
		return nil, err
	}
	for i := range list {
		if rec, ok := m.sleeping[list[i].ID]; ok {
			cp := rec
			list[i].State = WorktreeSleeping
			list[i].Resume = &cp
		}
	}
	return list, nil
}

// SetSleep marks a worktree ID as sleeping while preserving resume metadata.
func (m *Manager) SetSleep(id string, opts ...SleepOption) error {
	cleanID := strings.TrimSpace(id)
	if cleanID == "" {
		return errors.New("worktree id is required")
	}
	rec := ResumeRecord{
		WorktreeID: cleanID,
		SleptAtMs:  m.now().UnixMilli(),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(&rec)
		}
	}
	rec.WorktreeID = cleanID

	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.ensureSleepLoadedLocked(); err != nil {
		return err
	}
	m.sleeping[cleanID] = rec
	return m.saveSleepLocked()
}

// Wake transitions a sleeping worktree ID back to active state.
func (m *Manager) Wake(id string) error {
	cleanID := strings.TrimSpace(id)
	if cleanID == "" {
		return errors.New("worktree id is required")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.ensureSleepLoadedLocked(); err != nil {
		return err
	}
	if _, ok := m.sleeping[cleanID]; !ok {
		return nil
	}
	delete(m.sleeping, cleanID)
	return m.saveSleepLocked()
}

// GetSleepState returns the saved resume record when worktree id is sleeping.
func (m *Manager) GetSleepState(id string) (ResumeRecord, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.ensureSleepLoadedLocked(); err != nil {
		return ResumeRecord{}, false
	}
	rec, ok := m.sleeping[strings.TrimSpace(id)]
	return rec, ok
}

func (m *Manager) ensureSleepLoadedLocked() error {
	if m.loaded || m.sleepStateFile == "" {
		m.loaded = true
		return nil
	}
	lst, err := os.Lstat(m.sleepStateFile)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			m.loaded = true
			return nil
		}
		return err
	}
	if lst.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: sleep state file %s", ErrSymlinkForbidden, m.sleepStateFile)
	}
	if !lst.Mode().IsRegular() {
		return fmt.Errorf("sleep state file %s must be a regular file", m.sleepStateFile)
	}
	if lst.Size() > maxSleepStateBytes {
		return fmt.Errorf("sleep state file %s exceeds max size (%d bytes)", m.sleepStateFile, maxSleepStateBytes)
	}
	f, err := os.Open(m.sleepStateFile)
	if err != nil {
		return err
	}
	defer f.Close()
	fst, err := f.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(lst, fst) || !fst.Mode().IsRegular() {
		return fmt.Errorf("sleep state file %s changed during read", m.sleepStateFile)
	}
	data, err := io.ReadAll(io.LimitReader(f, maxSleepStateBytes+1))
	if err != nil {
		return err
	}
	if len(data) > maxSleepStateBytes {
		return fmt.Errorf("sleep state file %s exceeds max size (%d bytes)", m.sleepStateFile, maxSleepStateBytes)
	}
	if len(strings.TrimSpace(string(data))) > 0 {
		var saved map[string]ResumeRecord
		if err := json.Unmarshal(data, &saved); err != nil {
			return fmt.Errorf("parse sleep state file: %w", err)
		}
		if saved != nil {
			m.sleeping = saved
		}
	}
	m.loaded = true
	return nil
}

func (m *Manager) saveSleepLocked() error {
	if m.sleepStateFile == "" {
		return nil
	}
	payload, err := json.MarshalIndent(m.sleeping, "", "  ")
	if err != nil {
		return err
	}
	payload = append(payload, '\n')
	return writeAtomicFile0600(m.sleepStateFile, payload)
}

// Create creates a Git worktree strictly inside the allowed base directory,
// copies configured copyFiles (refusing symlinks & traversal), clones
// apfsCloneDirs (via APFS clonefile on macOS with safe copy fallback), and
// optionally runs hooks.setup.
func (m *Manager) Create(ctx context.Context, req CreateRequest) (CreateResult, error) {
	if strings.TrimSpace(req.RepoRoot) == "" {
		return CreateResult{}, errors.New("repoRoot is required")
	}
	repoAbs, err := resolveExistingDir(req.RepoRoot)
	if err != nil {
		return CreateResult{}, fmt.Errorf("invalid repoRoot: %w", err)
	}

	baseDir := strings.TrimSpace(req.BaseDir)
	if baseDir == "" {
		baseDir = strings.TrimSpace(m.allowedBaseDir)
	}
	if baseDir == "" {
		return CreateResult{}, errors.New("baseDir is required to confine worktree path")
	}
	targetPath, err := resolveConfinedWorktreeTarget(baseDir, req.WorktreePath)
	if err != nil {
		return CreateResult{}, err
	}
	if _, err := os.Lstat(targetPath); err == nil {
		return CreateResult{}, fmt.Errorf("worktree target path already exists: %s", targetPath)
	} else if !errors.Is(err, os.ErrNotExist) {
		return CreateResult{}, err
	}

	if err := validateGitRefName(req.Branch, "branch"); err != nil {
		return CreateResult{}, err
	}
	baseRef := strings.TrimSpace(req.BaseRef)
	if baseRef == "" && req.Config != nil && req.Config.DefaultBranch != "" {
		baseRef = req.Config.DefaultBranch
	}
	if baseRef != "" {
		if err := validateGitRefName(baseRef, "baseRef"); err != nil {
			return CreateResult{}, err
		}
	}

	copyList := mergeUniqueStrings(configCopyFiles(req.Config), req.CopyFiles)
	cloneList := mergeUniqueStrings(configCloneDirs(req.Config), req.APFSCloneDirs)
	for _, rel := range copyList {
		if _, err := validateRelativeRepoPath(rel); err != nil {
			return CreateResult{}, fmt.Errorf("copyFiles %q: %w", rel, err)
		}
	}
	for _, rel := range cloneList {
		if _, err := validateRelativeRepoPath(rel); err != nil {
			return CreateResult{}, fmt.Errorf("apfsCloneDirs %q: %w", rel, err)
		}
	}

	if req.RunSetupHook && req.Config != nil && strings.TrimSpace(req.Config.Hooks.Setup) != "" {
		if err := m.verifyHookTrust(repoAbs, req.Config, req.RawConfig); err != nil {
			return CreateResult{}, err
		}
	}

	if err := os.MkdirAll(filepath.Dir(targetPath), 0o755); err != nil {
		return CreateResult{}, fmt.Errorf("create worktree parent dir: %w", err)
	}

	args := []string{"worktree", "add"}
	if req.UseExistingBranch {
		args = append(args, "--", targetPath, req.Branch)
	} else {
		args = append(args, "-b", req.Branch, "--", targetPath)
		if baseRef != "" {
			args = append(args, baseRef)
		}
	}
	if _, err := runGit(ctx, repoAbs, args...); err != nil {
		return CreateResult{}, fmt.Errorf("git worktree add: %w", err)
	}

	rollback := func() {
		_, _ = runGit(context.Background(), repoAbs, "worktree", "remove", "--force", "--", targetPath)
		if !req.UseExistingBranch {
			_, _ = runGit(context.Background(), repoAbs, "branch", "-D", "--", req.Branch)
		}
	}

	res := CreateResult{}
	for _, rel := range copyList {
		copied, err := copyRepoFileSafe(ctx, repoAbs, targetPath, rel)
		if err != nil {
			rollback()
			return CreateResult{}, fmt.Errorf("copyFile %q: %w", rel, err)
		}
		if copied {
			res.CopiedFiles = append(res.CopiedFiles, rel)
		}
	}

	for _, rel := range cloneList {
		method, cloned, err := m.cloneRepoDirSafe(ctx, repoAbs, targetPath, rel)
		if err != nil {
			rollback()
			return CreateResult{}, fmt.Errorf("apfsCloneDir %q: %w", rel, err)
		}
		if cloned {
			if res.ClonedDirs == nil {
				res.ClonedDirs = make(map[string]string)
			}
			res.ClonedDirs[rel] = method
		}
	}

	if req.RunSetupHook && req.Config != nil && strings.TrimSpace(req.Config.Hooks.Setup) != "" {
		out, herr := m.runHook(ctx, req.Config.Hooks.Setup, repoAbs, targetPath, req.Branch)
		res.SetupHookRan = true
		res.SetupOutput = out
		if herr != nil {
			rollback()
			return CreateResult{}, fmt.Errorf("setup hook failed: %w", herr)
		}
	}

	infos, err := m.List(ctx, repoAbs)
	if err == nil {
		want := canonicalBestEffort(targetPath)
		for _, info := range infos {
			if canonicalBestEffort(info.Path) == want {
				res.Worktree = info
				break
			}
		}
	}
	if res.Worktree.Path == "" {
		res.Worktree = WorktreeInfo{
			ID:     WorktreeID(targetPath),
			Path:   targetPath,
			Branch: req.Branch,
			State:  WorktreeActive,
		}
	}
	return res, nil
}

// Close removes a worktree after enforcing dirty-tree, unmerged-branch, and
// gateRemovalOnArchiveHook safety gates (unless Force is explicitly set).
func (m *Manager) Close(ctx context.Context, req CloseRequest) (CloseResult, error) {
	if strings.TrimSpace(req.RepoRoot) == "" {
		return CloseResult{}, errors.New("repoRoot is required")
	}
	if strings.TrimSpace(req.WorktreePath) == "" {
		return CloseResult{}, errors.New("worktreePath is required")
	}
	repoAbs, err := resolveExistingDir(req.RepoRoot)
	if err != nil {
		return CloseResult{}, fmt.Errorf("invalid repoRoot: %w", err)
	}
	infos, err := m.List(ctx, repoAbs)
	if err != nil {
		return CloseResult{}, err
	}
	want := canonicalBestEffort(req.WorktreePath)
	var target *WorktreeInfo
	var mainBranch string
	for i := range infos {
		if infos[i].IsMain {
			mainBranch = infos[i].Branch
		}
		if canonicalBestEffort(infos[i].Path) == want {
			cp := infos[i]
			target = &cp
		}
	}
	if target == nil {
		return CloseResult{}, fmt.Errorf("%w: %s", ErrWorktreeNotFound, req.WorktreePath)
	}
	if target.IsMain {
		return CloseResult{}, fmt.Errorf("%w: %s", ErrMainWorktreeProtected, target.Path)
	}

	var res CloseResult

	// 1. Dirty working tree gate (unless Force).
	if _, statErr := os.Stat(target.Path); statErr == nil {
		dirtyCount, derr := countDirtyEntries(ctx, target.Path)
		if derr != nil && !req.Force {
			return res, fmt.Errorf("check worktree status: %w", derr)
		}
		res.DirtyFilesCount = dirtyCount
		if dirtyCount > 0 && !req.Force {
			return res, fmt.Errorf("%w: %d modified/untracked item(s) in %s", ErrDirtyWorktree, dirtyCount, target.Path)
		}
	} else if !errors.Is(statErr, os.ErrNotExist) && !req.Force {
		return res, fmt.Errorf("stat worktree %s: %w", target.Path, statErr)
	}

	// 2. Unmerged branch/detached commit gate (unless Force).
	baseRef := strings.TrimSpace(req.BaseBranch)
	if baseRef == "" && req.Config != nil && req.Config.DefaultBranch != "" {
		baseRef = req.Config.DefaultBranch
	}
	if baseRef == "" {
		baseRef = mainBranch
	}
	if baseRef == "" {
		baseRef = "HEAD"
	}
	if err := validateGitRefName(baseRef, "baseBranch"); err != nil && !req.Force {
		return res, err
	}

	checkRef := ""
	if target.Branch != "" {
		checkRef = "refs/heads/" + target.Branch
	} else if target.Detached && target.Head != "" {
		checkRef = target.Head
	}
	if checkRef != "" && !req.Force {
		unmerged, uerr := countUnmergedCommits(ctx, repoAbs, baseRef, checkRef)
		if uerr != nil {
			return res, fmt.Errorf("%w: unable to verify merge status against %s: %v", ErrUnmergedBranch, baseRef, uerr)
		}
		res.UnmergedCommits = unmerged
		if unmerged > 0 {
			return res, fmt.Errorf("%w: %d commit(s) not merged into %s", ErrUnmergedBranch, unmerged, baseRef)
		}
	}

	// 3. Archive lifecycle hook & gateRemovalOnArchiveHook.
	if !req.SkipArchiveHook && req.Config != nil && strings.TrimSpace(req.Config.Hooks.Archive) != "" {
		if err := m.verifyHookTrust(repoAbs, req.Config, req.RawConfig); err != nil {
			return res, err
		}
		out, herr := m.runHook(ctx, req.Config.Hooks.Archive, repoAbs, target.Path, target.Branch)
		res.ArchiveHookRan = true
		res.ArchiveOutput = out
		if herr != nil {
			res.ArchiveHookErr = proto.RedactPreview(herr.Error(), 240)
			if req.Config.GateRemovalOnArchiveHook && !req.Force {
				return res, fmt.Errorf("%w: %v", ErrArchiveHookFailed, herr)
			}
		}
	}

	// 4. Remove the worktree.
	args := []string{"worktree", "remove"}
	if req.Force {
		args = append(args, "--force")
	}
	args = append(args, "--", target.Path)
	if _, err := runGit(ctx, repoAbs, args...); err != nil {
		return res, fmt.Errorf("git worktree remove: %w", err)
	}
	res.Removed = true
	_ = m.Wake(target.ID)

	if req.DeleteBranch && target.Branch != "" && target.Branch != mainBranch {
		flag := "-d"
		if req.Force {
			flag = "-D"
		}
		if _, berr := runGit(ctx, repoAbs, "branch", flag, "--", target.Branch); berr != nil {
			return res, fmt.Errorf("worktree removed but failed to delete branch %q: %w", target.Branch, berr)
		}
		res.BranchDeleted = true
	}
	return res, nil
}

func (m *Manager) verifyHookTrust(repoRoot string, cfg *Config, rawConfig []byte) error {
	if m.trustStore == nil {
		return nil
	}
	raw := rawConfig
	if len(raw) == 0 {
		var err error
		_, raw, err = LoadConfig(repoRoot)
		if err != nil {
			return fmt.Errorf("verify airtty.yaml trust: %w", err)
		}
	}
	if _, err := m.trustStore.Verify(repoRoot, raw); err != nil {
		return err
	}
	trustedCfg, err := ParseConfig(raw)
	if err != nil {
		return fmt.Errorf("parse verified airtty.yaml: %w", err)
	}
	if cfg != nil && (trustedCfg.Hooks.Setup != cfg.Hooks.Setup ||
		trustedCfg.Hooks.Archive != cfg.Hooks.Archive ||
		trustedCfg.GateRemovalOnArchiveHook != cfg.GateRemovalOnArchiveHook) {
		return fmt.Errorf("%w: requested hook configuration does not match verified airtty.yaml", ErrConfigChanged)
	}
	return nil
}

func (m *Manager) runHook(ctx context.Context, script, repoRoot, wtPath, branch string) (string, error) {
	hookCtx, cancel := context.WithTimeout(ctx, m.hookTimeout)
	defer cancel()

	cmd := exec.CommandContext(hookCtx, "/bin/sh", "-c", script)
	cmd.Dir = wtPath
	slug := sanitizeSlug(filepath.Base(wtPath))
	cmd.Env = append(os.Environ(),
		"AIRTTY_REPO_ROOT="+repoRoot,
		"AIRTTY_WORKTREE_PATH="+wtPath,
		"AIRTTY_WORKTREE_BRANCH="+branch,
		"AIRTTY_WORKTREE_SLUG="+slug,
		"AIRTTY_WORKTREE_ID="+WorktreeID(wtPath),
	)
	var buf limitedBuffer
	buf.limit = maxHookOutputBytes
	cmd.Stdout = &buf
	cmd.Stderr = &buf
	err := cmd.Run()
	return proto.RedactPreview(buf.String(), maxHookOutputRunes), err
}

type limitedBuffer struct {
	b     bytes.Buffer
	limit int
}

func (l *limitedBuffer) Write(p []byte) (int, error) {
	origLen := len(p)
	if l.limit > 0 {
		rem := l.limit - l.b.Len()
		if rem <= 0 {
			return origLen, nil
		}
		if len(p) > rem {
			p = p[:rem]
		}
	}
	_, _ = l.b.Write(p)
	return origLen, nil
}

func (l *limitedBuffer) String() string { return l.b.String() }

func sanitizeSlug(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" {
		return "worktree"
	}
	return out
}

func runGit(ctx context.Context, dir string, args ...string) ([]byte, error) {
	fullArgs := append([]string{"-C", dir}, args...)
	cmd := exec.CommandContext(ctx, "git", fullArgs...)
	cmd.Env = append(os.Environ(),
		"LC_ALL=C",
		"GIT_TERMINAL_PROMPT=0",
	)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			return nil, err
		}
		return nil, fmt.Errorf("%w: %s", err, proto.RedactPreview(msg, 320))
	}
	return stdout.Bytes(), nil
}

func countDirtyEntries(ctx context.Context, wtPath string) (int, error) {
	out, err := runGit(ctx, wtPath, "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none")
	if err != nil {
		return 0, err
	}
	if len(out) == 0 {
		return 0, nil
	}
	parts := bytes.Split(out, []byte{0})
	count := 0
	for i := 0; i < len(parts); i++ {
		if len(parts[i]) == 0 {
			continue
		}
		count++
		// Rename/copy entries consume an extra NUL-terminated original path.
		if len(parts[i]) >= 2 && (parts[i][0] == 'R' || parts[i][0] == 'C' || parts[i][1] == 'R' || parts[i][1] == 'C') {
			i++
		}
	}
	return count, nil
}

func countUnmergedCommits(ctx context.Context, repoRoot, baseRef, checkRef string) (int, error) {
	out, err := runGit(ctx, repoRoot, "rev-list", "--count", baseRef+".."+checkRef, "--")
	if err != nil {
		return 0, err
	}
	var n int
	if _, err := fmt.Sscanf(strings.TrimSpace(string(out)), "%d", &n); err != nil {
		return 0, fmt.Errorf("parse rev-list count %q: %w", string(out), err)
	}
	return n, nil
}

func resolveExistingDir(dir string) (string, error) {
	abs, err := filepath.Abs(strings.TrimSpace(dir))
	if err != nil {
		return "", err
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", err
	}
	st, err := os.Stat(resolved)
	if err != nil {
		return "", err
	}
	if !st.IsDir() {
		return "", fmt.Errorf("%s is not a directory", dir)
	}
	return filepath.Clean(resolved), nil
}

// resolveConfinedWorktreeTarget ensures worktreePath lies strictly inside baseDir
// and that no existing intermediate segment beneath baseDir is a symlink.
func resolveConfinedWorktreeTarget(baseDir, rawTarget string) (string, error) {
	if strings.TrimSpace(rawTarget) == "" {
		return "", errors.New("worktreePath is required")
	}
	if strings.ContainsAny(rawTarget, "\x00\r\n") {
		return "", fmt.Errorf("%w: worktreePath contains control characters", ErrPathEscape)
	}
	absBase, err := filepath.Abs(baseDir)
	if err != nil {
		return "", err
	}
	evalBase, err := evalExistingPath(absBase)
	if err != nil {
		return "", fmt.Errorf("resolve baseDir: %w", err)
	}

	var candidate string
	if filepath.IsAbs(rawTarget) {
		candidate = filepath.Clean(rawTarget)
	} else {
		candidate = filepath.Clean(filepath.Join(absBase, rawTarget))
	}

	// Map candidate under evalBase if absBase itself traverses a system symlink (e.g. /var -> /private/var on macOS).
	relFromAbs, relErr := filepath.Rel(absBase, candidate)
	if relErr == nil && relFromAbs != "." && relFromAbs != ".." && !strings.HasPrefix(relFromAbs, ".."+string(os.PathSeparator)) {
		candidate = filepath.Join(evalBase, relFromAbs)
	}

	rel, err := filepath.Rel(evalBase, candidate)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		// Handle callers passing an un-resolved system prefix (e.g. /var vs /private/var on macOS)
		// while still rejecting any path or symlink that resolves outside evalBase.
		evalCand, evalErr := evalExistingPath(candidate)
		if evalErr != nil {
			return "", fmt.Errorf("%w: %q is outside base %q", ErrPathEscape, rawTarget, evalBase)
		}
		rel2, rel2Err := filepath.Rel(evalBase, evalCand)
		if rel2Err != nil || rel2 == "." || rel2 == ".." || strings.HasPrefix(rel2, ".."+string(os.PathSeparator)) {
			return "", fmt.Errorf("%w: %q is outside base %q", ErrPathEscape, rawTarget, evalBase)
		}
		candidate = evalCand
		rel = rel2
	}

	// Walk every segment beneath evalBase; refuse any existing symlink to prevent symlink escapes.
	cur := evalBase
	for _, seg := range strings.Split(rel, string(os.PathSeparator)) {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			return "", fmt.Errorf("%w: traversal segment in %q", ErrPathEscape, rawTarget)
		}
		cur = filepath.Join(cur, seg)
		if st, lerr := os.Lstat(cur); lerr == nil {
			if st.Mode()&os.ModeSymlink != 0 {
				return "", fmt.Errorf("%w: symlink component %q inside baseDir", ErrSymlinkForbidden, seg)
			}
		} else if !errors.Is(lerr, os.ErrNotExist) {
			return "", lerr
		}
	}

	evalTarget, err := evalExistingPath(candidate)
	if err != nil {
		return "", err
	}
	prefix := evalBase + string(os.PathSeparator)
	if !strings.HasPrefix(evalTarget, prefix) {
		return "", fmt.Errorf("%w: resolved path %q escapes %q", ErrPathEscape, evalTarget, evalBase)
	}
	return evalTarget, nil
}

func evalExistingPath(p string) (string, error) {
	clean := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(clean); err == nil {
		return filepath.Clean(resolved), nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	var tail []string
	cur := clean
	for {
		parent := filepath.Dir(cur)
		if parent == cur {
			return clean, nil
		}
		tail = append(tail, filepath.Base(cur))
		cur = parent
		if resolved, err := filepath.EvalSymlinks(cur); err == nil {
			out := filepath.Clean(resolved)
			for i := len(tail) - 1; i >= 0; i-- {
				out = filepath.Join(out, tail[i])
			}
			return out, nil
		} else if !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
	}
}

func canonicalBestEffort(p string) string {
	abs, err := filepath.Abs(strings.TrimSpace(p))
	if err != nil {
		return filepath.Clean(p)
	}
	if resolved, err := evalExistingPath(abs); err == nil {
		return resolved
	}
	return filepath.Clean(abs)
}

func ensureNoSymlinkComponents(root, relOS string, checkLeaf bool) (os.FileInfo, error) {
	parts := strings.Split(relOS, string(os.PathSeparator))
	cur := root
	for i, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		cur = filepath.Join(cur, seg)
		st, err := os.Lstat(cur)
		if err != nil {
			return nil, err
		}
		isLeaf := i == len(parts)-1
		if (!isLeaf || checkLeaf) && st.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.ToSlash(relOS))
		}
		if isLeaf {
			return st, nil
		}
		if !st.IsDir() {
			return nil, fmt.Errorf("non-directory component %q in %s", seg, relOS)
		}
	}
	return os.Lstat(root)
}

func copyRepoFileSafe(ctx context.Context, repoRoot, wtRoot, rawRel string) (bool, error) {
	relOS, err := validateRelativeRepoPath(rawRel)
	if err != nil {
		return false, err
	}
	srcSt, err := ensureNoSymlinkComponents(repoRoot, relOS, true)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	// Verify no existing path component inside destination is a symlink and create parents safely.
	if err := ensureDstParentDirsNoSymlinks(wtRoot, relOS); err != nil {
		return false, err
	}
	srcPath := filepath.Join(repoRoot, relOS)
	dstPath := filepath.Join(wtRoot, relOS)
	if srcSt.IsDir() {
		if err := safeCopyDir(ctx, srcPath, dstPath, false); err != nil {
			return false, err
		}
		return true, nil
	}
	if !srcSt.Mode().IsRegular() {
		return false, fmt.Errorf("refusing to copy non-regular file %s", rawRel)
	}
	if err := copyRegularFile(srcPath, dstPath, srcSt.Mode().Perm()); err != nil {
		return false, err
	}
	return true, nil
}

func (m *Manager) cloneRepoDirSafe(ctx context.Context, repoRoot, wtRoot, rawRel string) (string, bool, error) {
	relOS, err := validateRelativeRepoPath(rawRel)
	if err != nil {
		return "", false, err
	}
	srcSt, err := ensureNoSymlinkComponents(repoRoot, relOS, true)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", false, nil
		}
		return "", false, err
	}
	if !srcSt.IsDir() {
		return "", false, fmt.Errorf("apfsCloneDirs entry %q is not a directory", rawRel)
	}
	if err := ensureDstParentDirsNoSymlinks(wtRoot, relOS); err != nil {
		return "", false, err
	}
	srcPath := filepath.Join(repoRoot, relOS)
	dstPath := filepath.Join(wtRoot, relOS)
	if _, err := os.Lstat(dstPath); err == nil {
		// Destination already exists (e.g., tracked in git); skip overwriting tracked dir.
		return "", false, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", false, err
	}
	method, err := m.cloneDirFn(ctx, srcPath, dstPath)
	if err != nil {
		return "", false, err
	}
	return method, true, nil
}

func ensureDstNoSymlinks(wtRoot, relOS string) error {
	parts := strings.Split(relOS, string(os.PathSeparator))
	cur := wtRoot
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		cur = filepath.Join(cur, seg)
		st, err := os.Lstat(cur)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return nil
			}
			return err
		}
		if st.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: destination component %s", ErrSymlinkForbidden, seg)
		}
	}
	return nil
}

func ensureDstParentDirsNoSymlinks(wtRoot, relOS string) error {
	if err := ensureDstNoSymlinks(wtRoot, relOS); err != nil {
		return err
	}
	parentRel := filepath.Dir(relOS)
	if parentRel == "." || parentRel == "" {
		return nil
	}
	cur := wtRoot
	for _, seg := range strings.Split(parentRel, string(os.PathSeparator)) {
		if seg == "" || seg == "." {
			continue
		}
		cur = filepath.Join(cur, seg)
		st, err := os.Lstat(cur)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				if mkErr := os.Mkdir(cur, 0o755); mkErr != nil {
					return mkErr
				}
				continue
			}
			return err
		}
		if st.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: destination component %s", ErrSymlinkForbidden, seg)
		}
		if !st.IsDir() {
			return fmt.Errorf("destination parent %s is not a directory", cur)
		}
	}
	return nil
}

func isDotEnvFile(p string) bool {
	base := strings.ToLower(filepath.Base(p))
	return strings.HasPrefix(base, ".env")
}

func effectiveFileCopyMode(dst string, perm fs.FileMode) fs.FileMode {
	mode := perm & 0o777
	if mode == 0 {
		mode = 0o644
	}
	if isDotEnvFile(dst) {
		mode &= 0o600
		if mode == 0 {
			mode = 0o600
		}
	}
	return mode
}

func clampDotEnvFilesInTree(root string) error {
	absRoot, err := filepath.Abs(root)
	if err != nil {
		return err
	}
	return walkDirNoFollow(absRoot, absRoot, func(curPath string, info os.FileInfo) error {
		if info.Mode().IsRegular() && isDotEnvFile(curPath) {
			targetMode := effectiveFileCopyMode(curPath, info.Mode().Perm())
			if info.Mode().Perm() != targetMode {
				return os.Chmod(curPath, targetMode)
			}
		}
		return nil
	})
}

func ensureParentDir(dst string) error {
	return os.MkdirAll(filepath.Dir(dst), 0o755)
}

func copyRegularFile(src, dst string, perm fs.FileMode) error {
	parent := filepath.Dir(dst)
	pst, err := os.Lstat(parent)
	if err != nil {
		return err
	}
	if pst.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: destination parent directory %s", ErrSymlinkForbidden, parent)
	}
	if !pst.IsDir() {
		return fmt.Errorf("destination parent %s is not a directory", parent)
	}
	if dstSt, derr := os.Lstat(dst); derr == nil {
		if dstSt.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: destination file %s", ErrSymlinkForbidden, dst)
		}
		if !dstSt.Mode().IsRegular() {
			return fmt.Errorf("refusing to overwrite non-regular destination %s", dst)
		}
	} else if !errors.Is(derr, os.ErrNotExist) {
		return derr
	}

	srcLst, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if srcLst.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: source file %s", ErrSymlinkForbidden, src)
	}
	if !srcLst.Mode().IsRegular() {
		return fmt.Errorf("refusing to copy non-regular file %s", src)
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if srcFst, ferr := in.Stat(); ferr != nil {
		return ferr
	} else if !os.SameFile(srcLst, srcFst) || !srcFst.Mode().IsRegular() {
		return fmt.Errorf("source file %s changed during open", src)
	}

	mode := effectiveFileCopyMode(dst, perm)

	// Write to a sibling temp file in the verified parent dir, chmod BEFORE copying
	// bytes (so .env* files are never world-readable on disk), then atomically rename
	// so rename never follows a symlink at dst.
	tmp, err := os.CreateTemp(parent, ".airtty-copy-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := io.Copy(tmp, in); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if dstSt, derr := os.Lstat(dst); derr == nil {
		if dstSt.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: destination file %s", ErrSymlinkForbidden, dst)
		}
		if !dstSt.Mode().IsRegular() {
			return fmt.Errorf("refusing to overwrite non-regular destination %s", dst)
		}
	} else if !errors.Is(derr, os.ErrNotExist) {
		return derr
	}
	if err := os.Rename(tmpName, dst); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// verifyCloneSourceTree checks that src is a real directory containing no
// special files and no symlinks that resolve outside src.
func verifyCloneSourceTree(src string) error {
	st, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if st.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: clone source %s", ErrSymlinkForbidden, src)
	}
	if !st.IsDir() {
		return fmt.Errorf("clone source %s is not a directory", src)
	}
	absSrc, err := filepath.Abs(src)
	if err != nil {
		return err
	}
	absSrc = filepath.Clean(absSrc)
	return walkDirNoFollow(absSrc, absSrc, func(curPath string, info os.FileInfo) error {
		mode := info.Mode()
		switch {
		case mode&os.ModeSymlink != 0:
			return validateInternalSymlink(absSrc, curPath)
		case mode.IsDir(), mode.IsRegular():
			return nil
		default:
			return fmt.Errorf("refusing to clone special file %s", curPath)
		}
	})
}

func walkDirNoFollow(root, dir string, fn func(path string, info os.FileInfo) error) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		p := filepath.Join(dir, entry.Name())
		info, err := os.Lstat(p)
		if err != nil {
			return err
		}
		if err := fn(p, info); err != nil {
			return err
		}
		if info.Mode().IsDir() && info.Mode()&os.ModeSymlink == 0 {
			if err := walkDirNoFollow(root, p, fn); err != nil {
				return err
			}
		}
	}
	return nil
}

func validateInternalSymlink(rootAbs, linkPath string) error {
	target, err := os.Readlink(linkPath)
	if err != nil {
		return err
	}
	if target == "" {
		return fmt.Errorf("%w: empty symlink target at %s", ErrSymlinkForbidden, linkPath)
	}
	if filepath.IsAbs(target) || strings.HasPrefix(target, "/") || strings.ContainsRune(target, '\\') {
		return fmt.Errorf("%w: absolute symlink %s -> %s", ErrSymlinkForbidden, linkPath, target)
	}
	evalRoot, err := filepath.EvalSymlinks(rootAbs)
	if err != nil {
		return err
	}
	evalRoot = filepath.Clean(evalRoot)

	// Step through target segments starting from the symlink's parent without calling
	// lexical filepath.Clean upfront, rejecting if ANY intermediate ".." exits rootAbs
	// (prevents ../outside_link/../vendor/secret bypasses).
	relParent, err := filepath.Rel(rootAbs, filepath.Dir(linkPath))
	if err != nil || relParent == ".." || strings.HasPrefix(relParent, ".."+string(os.PathSeparator)) {
		return fmt.Errorf("%w: symlink %s outside root", ErrSymlinkForbidden, linkPath)
	}
	var stack []string
	if relParent != "." {
		for _, seg := range strings.Split(relParent, string(os.PathSeparator)) {
			if seg != "" && seg != "." {
				stack = append(stack, seg)
			}
		}
	}
	for _, seg := range strings.Split(filepath.ToSlash(target), "/") {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			if len(stack) == 0 {
				return fmt.Errorf("%w: escaping symlink %s -> %s", ErrSymlinkForbidden, linkPath, target)
			}
			stack = stack[:len(stack)-1]
			continue
		}
		stack = append(stack, seg)
		stepPath := filepath.Join(append([]string{rootAbs}, stack...)...)
		if evStep, serr := filepath.EvalSymlinks(stepPath); serr == nil {
			if !isPathWithinRoot(evalRoot, evStep) {
				return fmt.Errorf("%w: intermediate symlink %s -> %s escapes root", ErrSymlinkForbidden, linkPath, target)
			}
			// Re-anchor stack to the kernel-resolved relative path so subsequent ".."
			// segments are evaluated against the real target directory, not the symlink alias.
			relEv, rerr := filepath.Rel(evalRoot, evStep)
			if rerr != nil {
				return fmt.Errorf("%w: symlink %s -> %s escapes root", ErrSymlinkForbidden, linkPath, target)
			}
			stack = stack[:0]
			if relEv != "." {
				for _, p := range strings.Split(relEv, string(os.PathSeparator)) {
					if p != "" && p != "." {
						stack = append(stack, p)
					}
				}
			}
		} else if !errors.Is(serr, os.ErrNotExist) {
			return fmt.Errorf("%w: unresolvable symlink %s -> %s: %v", ErrSymlinkForbidden, linkPath, target, serr)
		}
	}

	// Also verify full kernel symlink resolution of linkPath itself when target exists.
	if evFinal, ferr := filepath.EvalSymlinks(linkPath); ferr == nil {
		if !isPathWithinRoot(evalRoot, evFinal) {
			return fmt.Errorf("%w: chained symlink %s -> %s escapes root", ErrSymlinkForbidden, linkPath, target)
		}
	} else if !errors.Is(ferr, os.ErrNotExist) {
		return fmt.Errorf("%w: unresolvable symlink %s -> %s: %v", ErrSymlinkForbidden, linkPath, target, ferr)
	}
	return nil
}

func isPathWithinRoot(evalRoot, candidate string) bool {
	rel, err := filepath.Rel(evalRoot, filepath.Clean(candidate))
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator))
}

func safeCopyDir(ctx context.Context, src, dst string, allowInternalSymlinks bool) error {
	absSrc, err := filepath.Abs(src)
	if err != nil {
		return err
	}
	absSrc = filepath.Clean(absSrc)
	return safeCopyDirRec(ctx, absSrc, absSrc, dst, allowInternalSymlinks)
}

func safeCopyDirRec(ctx context.Context, rootAbs, srcDir, dstDir string, allowInternalSymlinks bool) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	srcSt, err := os.Lstat(srcDir)
	if err != nil {
		return err
	}
	if srcSt.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: %s", ErrSymlinkForbidden, srcDir)
	}
	if !srcSt.IsDir() {
		return fmt.Errorf("%s is not a directory", srcDir)
	}
	dirPerm := (srcSt.Mode().Perm() & 0o777) | 0o700
	if dstSt, derr := os.Lstat(dstDir); derr == nil {
		if dstSt.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%w: destination directory %s", ErrSymlinkForbidden, dstDir)
		}
		if !dstSt.IsDir() {
			return fmt.Errorf("destination %s exists and is not a directory", dstDir)
		}
	} else if errors.Is(derr, os.ErrNotExist) {
		if err := os.Mkdir(dstDir, dirPerm); err != nil {
			return err
		}
	} else {
		return derr
	}
	entries, err := os.ReadDir(srcDir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if err := ctx.Err(); err != nil {
			return err
		}
		sp := filepath.Join(srcDir, entry.Name())
		dp := filepath.Join(dstDir, entry.Name())
		info, err := os.Lstat(sp)
		if err != nil {
			return err
		}
		mode := info.Mode()
		switch {
		case mode&os.ModeSymlink != 0:
			if !allowInternalSymlinks {
				return fmt.Errorf("%w: %s", ErrSymlinkForbidden, sp)
			}
			if err := validateInternalSymlink(rootAbs, sp); err != nil {
				return err
			}
			if _, derr := os.Lstat(dp); derr == nil {
				return fmt.Errorf("%w: refusing to overwrite existing destination %s with symlink", ErrSymlinkForbidden, dp)
			} else if !errors.Is(derr, os.ErrNotExist) {
				return derr
			}
			target, err := os.Readlink(sp)
			if err != nil {
				return err
			}
			if err := os.Symlink(target, dp); err != nil {
				return err
			}
		case mode.IsDir():
			if err := safeCopyDirRec(ctx, rootAbs, sp, dp, allowInternalSymlinks); err != nil {
				return err
			}
		case mode.IsRegular():
			if err := copyRegularFile(sp, dp, mode.Perm()); err != nil {
				return err
			}
		default:
			return fmt.Errorf("refusing to copy special file %s", sp)
		}
	}
	return nil
}

func configCopyFiles(cfg *Config) []string {
	if cfg == nil {
		return nil
	}
	return cfg.CopyFiles
}

func configCloneDirs(cfg *Config) []string {
	if cfg == nil {
		return nil
	}
	return cfg.APFSCloneDirs
}

func mergeUniqueStrings(a, b []string) []string {
	if len(a) == 0 && len(b) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(a)+len(b))
	out := make([]string, 0, len(a)+len(b))
	for _, list := range [][]string{a, b} {
		for _, item := range list {
			if _, ok := seen[item]; ok {
				continue
			}
			seen[item] = struct{}{}
			out = append(out, item)
		}
	}
	return out
}
