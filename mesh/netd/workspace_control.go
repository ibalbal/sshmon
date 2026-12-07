package netd

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"sshmon/mesh/autopilot"
	"sshmon/mesh/diff"
	"sshmon/mesh/proto"
	"sshmon/mesh/worktree"
)

const (
	maxWorkspaceParamBytes = 4096
	maxWorkspaceGoalBytes  = 8192
	maxWorkspaceIDBytes    = 128
	maxAutopilotActorBytes = 128

	worktreeTrustFileName = "worktree_trust.json"
	worktreeSleepFileName = "worktree_sleep.json"
	diffCommentsFileName  = "diff_comments.json"
)

type workspaceControlRuntime struct {
	worktrees    *worktree.Manager
	trustStore   *worktree.ConfigTrustStore
	diffRunner   *diff.Runner
	commentStore *diff.CommentStore
}

func (d *Daemon) ensureWorkspaceControl() (*workspaceControlRuntime, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	d.workspaceMu.Lock()
	defer d.workspaceMu.Unlock()
	if d.workspaceRT != nil {
		return d.workspaceRT, nil
	}
	stateDir := strings.TrimSpace(d.cfg.StateDir)
	if stateDir == "" {
		return nil, errors.New("daemon state directory is not configured")
	}
	if err := EnsureSecureDir(stateDir); err != nil {
		return nil, fmt.Errorf("ensure state directory: %w", err)
	}
	trustStore := worktree.NewConfigTrustStore(filepath.Join(stateDir, worktreeTrustFileName))
	mgr := worktree.NewManager(
		worktree.WithTrustStore(trustStore),
		worktree.WithSleepStateFile(filepath.Join(stateDir, worktreeSleepFileName)),
	)
	rt := &workspaceControlRuntime{
		worktrees:    mgr,
		trustStore:   trustStore,
		diffRunner:   diff.NewRunner(),
		commentStore: diff.NewCommentStore(filepath.Join(stateDir, diffCommentsFileName)),
	}
	d.workspaceRT = rt
	return rt, nil
}

func (d *Daemon) registerWorkspaceControlRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/worktrees", d.handleControlWorktreesList)
	mux.HandleFunc("/v1/worktrees/create", d.handleControlWorktreesCreate)
	mux.HandleFunc("/v1/worktrees/sleep", d.handleControlWorktreesSleep)
	mux.HandleFunc("/v1/worktrees/wake", d.handleControlWorktreesWake)
	mux.HandleFunc("/v1/worktrees/close", d.handleControlWorktreesClose)
	mux.HandleFunc("/v1/worktrees/check-config", d.handleControlWorktreesCheckConfig)
	mux.HandleFunc("/v1/worktrees/trust-config", d.handleControlWorktreesTrustConfig)

	mux.HandleFunc("/v1/autopilot/plan", d.handleControlAutopilotPlan)
	mux.HandleFunc("/v1/autopilot/validate", d.handleControlAutopilotValidate)

	mux.HandleFunc("/v1/diff/summary", d.handleControlDiffSummary)
	mux.HandleFunc("/v1/diff/patch", d.handleControlDiffPatch)
	mux.HandleFunc("/v1/diff/comments", d.handleControlDiffComments)
	mux.HandleFunc("/v1/diff/reply", d.handleControlDiffReply)
}

func writeWorkspaceControlError(w http.ResponseWriter, code int, err error) {
	msg := "internal error"
	if err != nil && strings.TrimSpace(err.Error()) != "" {
		msg = strings.ReplaceAll(strings.ReplaceAll(err.Error(), "\r", " "), "\n", " ")
		msg = proto.RedactPreview(msg, proto.DefaultMaxPreviewRunes)
	}
	writeControlJSON(w, code, map[string]string{"error": msg})
}

func hasStrictControlChars(s string) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func validateControlParam(raw, field string, maxBytes int, required bool) (string, error) {
	if hasStrictControlChars(raw) {
		return "", fmt.Errorf("invalid control character in %s", field)
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if required {
			return "", fmt.Errorf("%s is required", field)
		}
		return "", nil
	}
	if len(trimmed) > maxBytes {
		return "", fmt.Errorf("%s exceeds %d byte limit", field, maxBytes)
	}
	return trimmed, nil
}

func (d *Daemon) resolveCanonicalRepo(ctx context.Context, rt *workspaceControlRuntime, rawRepo string) (string, error) {
	param, err := validateControlParam(rawRepo, "repo", maxWorkspaceParamBytes, true)
	if err != nil {
		return "", err
	}
	expanded := ExpandPath(param)
	return rt.diffRunner.ResolveRepoRoot(ctx, expanded)
}

func parseOptionalBoolQuery(raw string) (bool, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false, nil
	}
	if hasStrictControlChars(trimmed) || len(trimmed) > 16 {
		return false, fmt.Errorf("invalid boolean parameter %q", trimmed)
	}
	return strconv.ParseBool(trimmed)
}

func loadOptionalRepoConfig(repoRoot string) (*worktree.Config, []byte, bool, error) {
	cfg, raw, err := worktree.LoadConfig(repoRoot)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil, false, nil
		}
		return nil, nil, false, err
	}
	return &cfg, raw, true, nil
}

// --- Worktree Control Handlers ---

type worktreesListResponse struct {
	RepoRoot  string                  `json:"repoRoot"`
	Worktrees []worktree.WorktreeInfo `json:"worktrees"`
}

type worktreeCreateControlRequest struct {
	RepoRoot          string   `json:"repoRoot"`
	BaseDir           string   `json:"baseDir,omitempty"`
	WorktreePath      string   `json:"worktreePath"`
	Branch            string   `json:"branch"`
	BaseRef           string   `json:"baseRef,omitempty"`
	UseExistingBranch bool     `json:"useExistingBranch,omitempty"`
	RunSetupHook      bool     `json:"runSetupHook,omitempty"`
	CopyFiles         []string `json:"copyFiles,omitempty"`
	APFSCloneDirs     []string `json:"apfsCloneDirs,omitempty"`
}

type worktreeSleepControlRequest struct {
	RepoRoot       string `json:"repoRoot,omitempty"`
	ID             string `json:"id,omitempty"`
	WorktreePath   string `json:"worktreePath,omitempty"`
	Branch         string `json:"branch,omitempty"`
	AgentKind      string `json:"agentKind,omitempty"`
	AgentSessionID string `json:"agentSessionId,omitempty"`
	LastSummary    string `json:"lastSummary,omitempty"`
}

type worktreeSleepControlResponse struct {
	OK         bool                   `json:"ok"`
	WorktreeID string                 `json:"worktreeId"`
	State      worktree.WorktreeState `json:"state"`
	Resume     worktree.ResumeRecord  `json:"resume"`
}

type worktreeWakeControlRequest struct {
	RepoRoot     string `json:"repoRoot,omitempty"`
	ID           string `json:"id,omitempty"`
	WorktreePath string `json:"worktreePath,omitempty"`
}

type worktreeWakeControlResponse struct {
	OK             bool                   `json:"ok"`
	WorktreeID     string                 `json:"worktreeId"`
	State          worktree.WorktreeState `json:"state"`
	PreviousResume *worktree.ResumeRecord `json:"previousResume,omitempty"`
}

type worktreeCloseControlRequest struct {
	RepoRoot        string `json:"repoRoot"`
	WorktreePath    string `json:"worktreePath"`
	BaseBranch      string `json:"baseBranch,omitempty"`
	Force           bool   `json:"force,omitempty"`
	DeleteBranch    bool   `json:"deleteBranch,omitempty"`
	SkipArchiveHook bool   `json:"skipArchiveHook,omitempty"`
}

type worktreeRepoOnlyRequest struct {
	RepoRoot string `json:"repoRoot"`
}

type worktreeCheckConfigResponse struct {
	RepoRoot string                     `json:"repoRoot"`
	Exists   bool                       `json:"exists"`
	Trust    *worktree.TrustCheckResult `json:"trust,omitempty"`
	Config   *worktree.Config           `json:"config,omitempty"`
	Findings []worktree.RiskFinding     `json:"findings"`
}

type worktreeTrustConfigRequest struct {
	RepoRoot       string `json:"repoRoot"`
	ExpectedSHA256 string `json:"expectedSha256,omitempty"`
	Revoke         bool   `json:"revoke,omitempty"`
}

type worktreeTrustConfigResponse struct {
	OK       bool                 `json:"ok"`
	RepoRoot string               `json:"repoRoot"`
	Revoked  bool                 `json:"revoked,omitempty"`
	Entry    *worktree.TrustEntry `json:"entry,omitempty"`
}

func (d *Daemon) handleControlWorktreesList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree management is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, r.URL.Query().Get("repo"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	items, err := rt.worktrees.List(r.Context(), repoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if items == nil {
		items = []worktree.WorktreeInfo{}
	}
	writeControlJSON(w, http.StatusOK, worktreesListResponse{
		RepoRoot:  repoRoot,
		Worktrees: items,
	})
}

func (d *Daemon) handleControlWorktreesCreate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree management is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeCreateControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	wtPath, err := validateControlParam(req.WorktreePath, "worktreePath", maxWorkspaceParamBytes, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	branch, err := validateControlParam(req.Branch, "branch", 256, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	baseRef, err := validateControlParam(req.BaseRef, "baseRef", 256, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	baseDir, err := validateControlParam(req.BaseDir, "baseDir", maxWorkspaceParamBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if baseDir != "" {
		baseDir = ExpandPath(baseDir)
	} else {
		parent := filepath.Dir(repoRoot)
		if parent == "" || parent == repoRoot {
			writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("baseDir is required"))
			return
		}
		baseDir = parent
	}

	cfg, rawCfg, _, err := loadOptionalRepoConfig(repoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}

	res, err := rt.worktrees.Create(r.Context(), worktree.CreateRequest{
		RepoRoot:          repoRoot,
		BaseDir:           baseDir,
		WorktreePath:      ExpandPath(wtPath),
		Branch:            branch,
		BaseRef:           baseRef,
		UseExistingBranch: req.UseExistingBranch,
		Config:            cfg,
		RawConfig:         rawCfg,
		RunSetupHook:      req.RunSetupHook,
		CopyFiles:         req.CopyFiles,
		APFSCloneDirs:     req.APFSCloneDirs,
	})
	if err != nil {
		code := http.StatusBadRequest
		switch {
		case errors.Is(err, worktree.ErrConfigUntrusted), errors.Is(err, worktree.ErrConfigChanged):
			code = http.StatusForbidden
		case errors.Is(err, worktree.ErrPathEscape), errors.Is(err, worktree.ErrSymlinkForbidden):
			code = http.StatusForbidden
		}
		writeWorkspaceControlError(w, code, err)
		return
	}
	writeControlJSON(w, http.StatusCreated, res)
}

func resolveWorktreeControlID(rawID, rawPath string) (string, string, error) {
	id, err := validateControlParam(rawID, "id", maxWorkspaceIDBytes, false)
	if err != nil {
		return "", "", err
	}
	wtPath, err := validateControlParam(rawPath, "worktreePath", maxWorkspaceParamBytes, false)
	if err != nil {
		return "", "", err
	}
	if wtPath != "" {
		expanded := ExpandPath(wtPath)
		if abs, aerr := filepath.Abs(expanded); aerr == nil {
			expanded = abs
		}
		if eval, eerr := filepath.EvalSymlinks(expanded); eerr == nil {
			expanded = eval
		}
		wtPath = expanded
	}
	if id == "" {
		if wtPath == "" {
			return "", "", errors.New("id or worktreePath is required")
		}
		id = worktree.WorktreeID(wtPath)
	}
	return id, wtPath, nil
}

func (d *Daemon) handleControlWorktreesSleep(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree management is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeSleepControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if strings.TrimSpace(req.RepoRoot) != "" {
		if _, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
	}
	id, wtPath, err := resolveWorktreeControlID(req.ID, req.WorktreePath)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	branch, err := validateControlParam(req.Branch, "branch", 256, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	agentKind, err := validateControlParam(req.AgentKind, "agentKind", 64, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	agentSessID, err := validateControlParam(req.AgentSessionID, "agentSessionId", maxWorkspaceIDBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	summary := proto.RedactPreview(req.LastSummary, proto.DefaultMaxSummaryRunes)

	rec := worktree.ResumeRecord{
		WorktreeID:     id,
		Path:           wtPath,
		Branch:         branch,
		AgentKind:      agentKind,
		AgentSessionID: agentSessID,
		LastSummary:    summary,
		SleptAtMs:      time.Now().UnixMilli(),
	}
	if err := rt.worktrees.SetSleep(id, worktree.WithResumeRecord(rec)); err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	saved, ok := rt.worktrees.GetSleepState(id)
	if !ok {
		saved = rec
	}
	writeControlJSON(w, http.StatusOK, worktreeSleepControlResponse{
		OK:         true,
		WorktreeID: id,
		State:      worktree.WorktreeSleeping,
		Resume:     saved,
	})
}

func (d *Daemon) handleControlWorktreesWake(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree management is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeWakeControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if strings.TrimSpace(req.RepoRoot) != "" {
		if _, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
	}
	id, _, err := resolveWorktreeControlID(req.ID, req.WorktreePath)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	var prevPtr *worktree.ResumeRecord
	if prev, ok := rt.worktrees.GetSleepState(id); ok {
		cp := prev
		prevPtr = &cp
	}
	if err := rt.worktrees.Wake(id); err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	writeControlJSON(w, http.StatusOK, worktreeWakeControlResponse{
		OK:             true,
		WorktreeID:     id,
		State:          worktree.WorktreeActive,
		PreviousResume: prevPtr,
	})
}

func (d *Daemon) handleControlWorktreesClose(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree management is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeCloseControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	wtPath, err := validateControlParam(req.WorktreePath, "worktreePath", maxWorkspaceParamBytes, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	baseBranch, err := validateControlParam(req.BaseBranch, "baseBranch", 256, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	cfg, rawCfg, _, err := loadOptionalRepoConfig(repoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	res, err := rt.worktrees.Close(r.Context(), worktree.CloseRequest{
		RepoRoot:        repoRoot,
		WorktreePath:    ExpandPath(wtPath),
		BaseBranch:      baseBranch,
		Force:           req.Force,
		DeleteBranch:    req.DeleteBranch,
		Config:          cfg,
		RawConfig:       rawCfg,
		SkipArchiveHook: req.SkipArchiveHook,
	})
	if err != nil {
		msg := proto.RedactPreview(strings.ReplaceAll(strings.ReplaceAll(err.Error(), "\r", " "), "\n", " "), proto.DefaultMaxPreviewRunes)
		switch {
		case errors.Is(err, worktree.ErrDirtyWorktree),
			errors.Is(err, worktree.ErrUnmergedBranch),
			errors.Is(err, worktree.ErrArchiveHookFailed),
			errors.Is(err, worktree.ErrMainWorktreeProtected):
			writeControlJSON(w, http.StatusConflict, map[string]any{
				"error":           msg,
				"result":          res,
				"dirtyFilesCount": res.DirtyFilesCount,
				"unmergedCommits": res.UnmergedCommits,
				"archiveHookErr":  res.ArchiveHookErr,
			})
		case errors.Is(err, worktree.ErrWorktreeNotFound):
			writeWorkspaceControlError(w, http.StatusNotFound, err)
		case errors.Is(err, worktree.ErrConfigUntrusted),
			errors.Is(err, worktree.ErrConfigChanged),
			errors.Is(err, worktree.ErrPathEscape),
			errors.Is(err, worktree.ErrSymlinkForbidden):
			writeWorkspaceControlError(w, http.StatusForbidden, err)
		default:
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
		}
		return
	}
	writeControlJSON(w, http.StatusOK, res)
}

func (d *Daemon) handleControlWorktreesCheckConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree config check is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeRepoOnlyRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	cfg, raw, exists, err := loadOptionalRepoConfig(repoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if !exists {
		writeControlJSON(w, http.StatusOK, worktreeCheckConfigResponse{
			RepoRoot: repoRoot,
			Exists:   false,
			Findings: []worktree.RiskFinding{},
		})
		return
	}
	trustRes, err := rt.trustStore.Check(repoRoot, raw)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	findings := worktree.ScanRiskyRules(*cfg)
	if findings == nil {
		findings = []worktree.RiskFinding{}
	}
	writeControlJSON(w, http.StatusOK, worktreeCheckConfigResponse{
		RepoRoot: repoRoot,
		Exists:   true,
		Trust:    &trustRes,
		Config:   cfg,
		Findings: findings,
	})
}

func (d *Daemon) handleControlWorktreesTrustConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree config trust is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req worktreeTrustConfigRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, req.RepoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if req.Revoke {
		if err := rt.trustStore.Revoke(repoRoot); err != nil {
			writeWorkspaceControlError(w, http.StatusInternalServerError, err)
			return
		}
		writeControlJSON(w, http.StatusOK, worktreeTrustConfigResponse{
			OK:       true,
			RepoRoot: repoRoot,
			Revoked:  true,
		})
		return
	}
	expectedHash, err := validateControlParam(req.ExpectedSHA256, "expectedSha256", 64, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	normExpected := strings.ToLower(expectedHash)
	if !isHex64(normExpected) {
		writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("expectedSha256 must be a 64-character hex SHA-256 digest"))
		return
	}
	_, raw, exists, err := loadOptionalRepoConfig(repoRoot)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if !exists {
		writeWorkspaceControlError(w, http.StatusNotFound, errors.New("airtty.yaml not found in repository"))
		return
	}
	actualHash := worktree.ComputeConfigSHA256(raw)
	if len(normExpected) != len(actualHash) || subtle.ConstantTimeCompare([]byte(normExpected), []byte(actualHash)) != 1 {
		writeWorkspaceControlError(w, http.StatusConflict, worktree.ErrConfigChanged)
		return
	}
	entry, err := rt.trustStore.Trust(repoRoot, raw)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	writeControlJSON(w, http.StatusOK, worktreeTrustConfigResponse{
		OK:       true,
		RepoRoot: repoRoot,
		Entry:    &entry,
	})
}

func isHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

// --- Autopilot Control Handlers ---

type autopilotPlanControlRequest struct {
	RunID           string                  `json:"runId,omitempty"`
	Goal            string                  `json:"goal"`
	RepoRoot        string                  `json:"repoRoot,omitempty"`
	PreferredNode   string                  `json:"preferredNode,omitempty"`
	DefaultAgent    string                  `json:"defaultAgent,omitempty"`
	AutoStartSimple *bool                   `json:"autoStartSimple,omitempty"`
	AutoStartMulti  bool                    `json:"autoStartMulti,omitempty"`
	MaxRetries      int                     `json:"maxRetries,omitempty"`
	DisableRetry    bool                    `json:"disableRetry,omitempty"`
	MaxRunMinutes   int                     `json:"maxRunMinutes,omitempty"`
	MaxConcurrency  int                     `json:"maxConcurrency,omitempty"`
	Subtasks        []autopilot.SubtaskSpec `json:"subtasks,omitempty"`
	Approve         bool                    `json:"approve,omitempty"`
	Actor           string                  `json:"actor,omitempty"`
}

type autopilotPlanControlResponse struct {
	Plan autopilot.RunPlan  `json:"plan"`
	Card autopilot.PlanCard `json:"card"`
}

type autopilotValidateControlResponse struct {
	Valid  bool                `json:"valid"`
	Error  string              `json:"error,omitempty"`
	Card   *autopilot.PlanCard `json:"card,omitempty"`
	Digest string              `json:"digest,omitempty"`
}

func (d *Daemon) handleControlAutopilotPlan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req autopilotPlanControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	runID, err := validateControlParam(req.RunID, "runId", maxWorkspaceIDBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	goal := strings.TrimSpace(req.Goal)
	if goal == "" || len(goal) > maxWorkspaceGoalBytes || !utf8.ValidString(goal) || strings.ContainsRune(goal, 0) {
		writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("goal is required and must be valid UTF-8"))
		return
	}
	repoRoot, err := validateControlParam(req.RepoRoot, "repoRoot", maxWorkspaceParamBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if repoRoot != "" {
		repoRoot = ExpandPath(repoRoot)
	}
	preferredNode, err := validateControlParam(req.PreferredNode, "preferredNode", maxWorkspaceIDBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	actor, err := validateControlParam(req.Actor, "actor", maxAutopilotActorBytes, false)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if req.MaxRunMinutes < 0 || req.MaxRunMinutes > worktree.MaxRunMinutesCap {
		writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("maxRunMinutes must be between 0 and %d", worktree.MaxRunMinutesCap))
		return
	}
	defaultAgent := proto.AgentKind(strings.ToLower(strings.TrimSpace(req.DefaultAgent)))
	if defaultAgent != "" && !defaultAgent.Valid() {
		writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("invalid defaultAgent %q", req.DefaultAgent))
		return
	}
	autoStartSimple := true
	if req.AutoStartSimple != nil {
		autoStartSimple = *req.AutoStartSimple
	}
	spec := autopilot.RunSpec{
		RunID:           runID,
		Goal:            goal,
		RepoRoot:        repoRoot,
		PreferredNode:   preferredNode,
		AutoStartSimple: autoStartSimple,
		AutoStartMulti:  req.AutoStartMulti,
		MaxRetries:      req.MaxRetries,
		DisableRetry:    req.DisableRetry,
		MaxRunDuration:  time.Duration(req.MaxRunMinutes) * time.Minute,
		MaxConcurrency:  req.MaxConcurrency,
	}
	now := time.Now()
	var plan autopilot.RunPlan
	if len(req.Subtasks) > 0 {
		plan, err = autopilot.NewRunPlan(spec, req.Subtasks, now)
	} else {
		plan, err = autopilot.BuildHeuristicPlan(spec, defaultAgent, now)
	}
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	if req.Approve {
		if actor == "" {
			actor = "operator"
		}
		plan.ApprovePlan(actor, now)
	}
	card, err := plan.PlanCard()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, autopilotPlanControlResponse{
		Plan: plan,
		Card: card,
	})
}

func (d *Daemon) handleControlAutopilotValidate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var raw map[string]json.RawMessage
	if err := decodeAgentControlJSON(w, r, &raw, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	var plan autopilot.RunPlan
	if planRaw, ok := raw["plan"]; ok && len(planRaw) > 0 {
		if err := json.Unmarshal(planRaw, &plan); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("invalid plan json: %w", err))
			return
		}
	} else {
		reencoded, err := json.Marshal(raw)
		if err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("plan is required"))
			return
		}
		if err := json.Unmarshal(reencoded, &plan); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("invalid plan json: %w", err))
			return
		}
	}
	if err := plan.Validate(); err != nil {
		writeControlJSON(w, http.StatusOK, autopilotValidateControlResponse{
			Valid: false,
			Error: proto.RedactPreview(strings.ReplaceAll(strings.ReplaceAll(err.Error(), "\r", " "), "\n", " "), proto.DefaultMaxPreviewRunes),
		})
		return
	}
	card, err := plan.PlanCard()
	if err != nil {
		writeControlJSON(w, http.StatusOK, autopilotValidateControlResponse{
			Valid: false,
			Error: proto.RedactPreview(err.Error(), proto.DefaultMaxPreviewRunes),
		})
		return
	}
	writeControlJSON(w, http.StatusOK, autopilotValidateControlResponse{
		Valid:  true,
		Card:   &card,
		Digest: plan.Digest(),
	})
}

// --- Diff & Review Comment Control Handlers ---

type diffCommentsListResponse struct {
	WorkspaceID string             `json:"workspaceId"`
	Comments    []diff.DiffComment `json:"comments"`
}

type diffCommentAddRequest struct {
	ID          string             `json:"id,omitempty"`
	WorkspaceID string             `json:"workspaceId"`
	FilePath    string             `json:"filePath"`
	Side        diff.CommentSide   `json:"side"`
	StartLine   int                `json:"startLine"`
	EndLine     int                `json:"endLine,omitempty"`
	AnchorText  string             `json:"anchorText,omitempty"`
	Body        string             `json:"body"`
	Status      diff.CommentStatus `json:"status,omitempty"`
}

type diffCommentSingleResponse struct {
	Comment diff.DiffComment `json:"comment"`
}

type diffReplyRequest struct {
	WorkspaceID string `json:"workspaceId"`
	CommentID   string `json:"commentId"`
	Author      string `json:"author,omitempty"`
	Body        string `json:"body"`
	Resolve     bool   `json:"resolve,omitempty"`
}

type diffReplyResponse struct {
	Comment diff.DiffComment `json:"comment"`
	Reply   diff.DiffReply   `json:"reply"`
}

func (d *Daemon) handleControlDiffSummary(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("diff inspection is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	q := r.URL.Query()
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, q.Get("repo"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	baseRef, err := diff.ValidateGitRef(q.Get("base"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	staged, err := parseOptionalBoolQuery(q.Get("staged"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	sum, err := rt.diffRunner.Summary(r.Context(), repoRoot, baseRef, staged)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, sum)
}

func (d *Daemon) handleControlDiffPatch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("diff inspection is disabled in sandbox mode"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	q := r.URL.Query()
	repoRoot, err := d.resolveCanonicalRepo(r.Context(), rt, q.Get("repo"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	baseRef, err := diff.ValidateGitRef(q.Get("base"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	relFile, err := diff.ValidateRelPath(q.Get("file"))
	if err != nil {
		code := http.StatusBadRequest
		if errors.Is(err, diff.ErrPathEscape) {
			code = http.StatusForbidden
		}
		writeWorkspaceControlError(w, code, err)
		return
	}
	staged, err := parseOptionalBoolQuery(q.Get("staged"))
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	maxBytes := diff.DefaultMaxPatchBytes
	if rawMax := strings.TrimSpace(q.Get("maxBytes")); rawMax != "" {
		parsed, perr := strconv.Atoi(rawMax)
		if perr != nil || parsed <= 0 {
			writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("maxBytes must be a positive integer"))
			return
		}
		if parsed > diff.MaxPatchBytes {
			parsed = diff.MaxPatchBytes
		}
		maxBytes = parsed
	}
	patch, err := rt.diffRunner.Patch(r.Context(), repoRoot, baseRef, relFile, staged, maxBytes)
	if err != nil {
		code := http.StatusBadRequest
		if errors.Is(err, diff.ErrPathEscape) {
			code = http.StatusForbidden
		}
		writeWorkspaceControlError(w, code, err)
		return
	}
	writeControlJSON(w, http.StatusOK, patch)
}

// handleControlDiffComments serves GET/POST /v1/diff/comments against the daemon-owned
// diff_comments.json inside StateDir (no host subprocesses or arbitrary filesystem paths,
// so SandboxInProcess may store review notes safely just like approval resolutions).
func (d *Daemon) handleControlDiffComments(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	switch r.Method {
	case http.MethodGet:
		q := r.URL.Query()
		wsID, err := diff.ValidateWorkspaceID(q.Get("ws"))
		if err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		fileFilter := q.Get("file")
		statusFilter := q.Get("status")
		items, err := rt.commentStore.ListFiltered(wsID, fileFilter, statusFilter)
		if err != nil {
			code := http.StatusBadRequest
			if errors.Is(err, diff.ErrPathEscape) || errors.Is(err, diff.ErrSymlinkForbidden) {
				code = http.StatusForbidden
			}
			writeWorkspaceControlError(w, code, err)
			return
		}
		writeControlJSON(w, http.StatusOK, diffCommentsListResponse{
			WorkspaceID: wsID,
			Comments:    items,
		})

	case http.MethodPost:
		var req diffCommentAddRequest
		if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		added, err := rt.commentStore.Add(diff.DiffComment{
			ID:          req.ID,
			WorkspaceID: req.WorkspaceID,
			FilePath:    req.FilePath,
			Side:        req.Side,
			StartLine:   req.StartLine,
			EndLine:     req.EndLine,
			AnchorText:  req.AnchorText,
			Body:        req.Body,
			Status:      req.Status,
		})
		if err != nil {
			code := http.StatusBadRequest
			switch {
			case errors.Is(err, diff.ErrCommentExists):
				code = http.StatusConflict
			case errors.Is(err, diff.ErrStoreLimitReached):
				code = http.StatusRequestEntityTooLarge
			case errors.Is(err, diff.ErrSymlinkForbidden):
				code = http.StatusForbidden
			}
			writeWorkspaceControlError(w, code, err)
			return
		}
		writeControlJSON(w, http.StatusCreated, diffCommentSingleResponse{Comment: added})

	default:
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func (d *Daemon) handleControlDiffReply(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureWorkspaceControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req diffReplyRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	updated, reply, err := rt.commentStore.AddReply(req.WorkspaceID, req.CommentID, req.Author, req.Body, req.Resolve)
	if err != nil {
		code := http.StatusBadRequest
		switch {
		case errors.Is(err, diff.ErrCommentNotFound):
			code = http.StatusNotFound
		case errors.Is(err, diff.ErrStoreLimitReached):
			code = http.StatusRequestEntityTooLarge
		case errors.Is(err, diff.ErrSymlinkForbidden):
			code = http.StatusForbidden
		}
		writeWorkspaceControlError(w, code, err)
		return
	}
	writeControlJSON(w, http.StatusOK, diffReplyResponse{
		Comment: updated,
		Reply:   reply,
	})
}
