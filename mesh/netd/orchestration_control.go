package netd

import (
	"cmp"
	"errors"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	"sshmon/mesh/aiops"
	"sshmon/mesh/dispatch"
	"sshmon/mesh/worktree"
)

const (
	dagRunsFileName   = "dag_runs.json"
	aiopsBotsFileName = "aiops_bots.json"
	aiopsMemDirName   = "aiops_memory"
)

type orchestrationControlRuntime struct {
	runs       *dispatch.RunStore
	watchdog   *dispatch.PressureWatchdog
	bots       *aiops.BotStore
	triggers   *aiops.TriggerEngine
	memory     *aiops.MemoryStore
	triageExec aiops.CommandExecutor
}

func (d *Daemon) ensureOrchestrationControl() (*orchestrationControlRuntime, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	d.orchestrationMu.Lock()
	defer d.orchestrationMu.Unlock()
	if d.orchestrationRT != nil {
		return d.orchestrationRT, nil
	}
	stateDir := strings.TrimSpace(d.cfg.StateDir)
	if stateDir == "" {
		return nil, errors.New("daemon state directory is not configured")
	}
	if err := EnsureSecureDir(stateDir); err != nil {
		return nil, fmt.Errorf("ensure state directory: %w", err)
	}
	rt := &orchestrationControlRuntime{
		runs:       dispatch.NewRunStore(filepath.Join(stateDir, dagRunsFileName)),
		watchdog:   dispatch.NewPressureWatchdog(dispatch.SustainedPressureThresholdSec * time.Second),
		bots:       aiops.NewBotStore(filepath.Join(stateDir, aiopsBotsFileName)),
		triggers:   aiops.NewTriggerEngine(aiops.DefaultTriageCooldown, aiops.DefaultDailyBudget),
		memory:     aiops.NewMemoryStore(filepath.Join(stateDir, aiopsMemDirName)),
		triageExec: aiops.DirectReadOnlyExecutor,
	}
	d.orchestrationRT = rt
	return rt, nil
}

func (d *Daemon) registerOrchestrationControlRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/nodes/score", d.handleControlNodesScore)

	mux.HandleFunc("/v1/runs", d.handleControlRuns)
	mux.HandleFunc("/v1/runs/cancel", d.handleControlRunsCancel)
	mux.HandleFunc("/v1/runs/dispatch", d.handleControlRunsDispatch)
	mux.HandleFunc("/v1/runs/dispatch/done", d.handleControlRunsDispatchDone)

	mux.HandleFunc("/v1/gates/ask", d.handleControlGatesAsk)
	mux.HandleFunc("/v1/gates/resolve", d.handleControlGatesResolve)

	mux.HandleFunc("/v1/worktrees/handoff", d.handleControlWorktreesHandoff)

	mux.HandleFunc("/v1/aiops/bots", d.handleControlAIOpsBots)
	mux.HandleFunc("/v1/aiops/triage", d.handleControlAIOpsTriage)
}

func (d *Daemon) defaultScoreCandidates() []dispatch.NodeScoreInput {
	st := d.BuildStatus()
	localID := strings.TrimSpace(st.SelfNodeID)
	if localID == "" {
		localID = "local"
	}
	candidates := make([]dispatch.NodeScoreInput, 0, 1+len(st.Peers))
	candidates = append(candidates, dispatch.NodeScoreInput{
		NodeID:         localID,
		Label:          "Local Node",
		Tier:           "local",
		Online:         true,
		CPULoadRatio:   0.25,
		FreeMemBytes:   8 * 1024 * 1024 * 1024,
		TotalMemBytes:  16 * 1024 * 1024 * 1024,
		FreeDiskBytes:  50 * 1024 * 1024 * 1024,
		TotalDiskBytes: 256 * 1024 * 1024 * 1024,
		RTTMs:          0,
	})
	for _, p := range st.Peers {
		label := cmp.Or(strings.TrimSpace(p.Node.Name), p.Node.Hostname, p.Node.ID)
		var rttMillis float64
		if p.Route != nil && p.Route.RTTms >= 0 {
			rttMillis = float64(p.Route.RTTms)
		}
		candidates = append(candidates, dispatch.NodeScoreInput{
			NodeID:         p.Node.ID,
			Label:          label,
			Tier:           "mesh_netd",
			Online:         p.Node.Online && p.Route != nil,
			CPULoadRatio:   0.25,
			FreeMemBytes:   8 * 1024 * 1024 * 1024,
			TotalMemBytes:  16 * 1024 * 1024 * 1024,
			FreeDiskBytes:  50 * 1024 * 1024 * 1024,
			TotalDiskBytes: 256 * 1024 * 1024 * 1024,
			RTTMs:          rttMillis,
		})
	}
	return candidates
}

func (d *Daemon) handleControlNodesScore(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		requireGPU, err := parseOptionalBoolQuery(r.URL.Query().Get("gpu"))
		if err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		ranked := dispatch.RankNodes(d.defaultScoreCandidates(), requireGPU)
		writeControlJSON(w, http.StatusOK, dispatch.ScoreNodesResponse{
			RequireGPU: requireGPU,
			Ranked:     ranked,
		})

	case http.MethodPost:
		var req dispatch.ScoreNodesRequest
		if err := decodeAgentControlJSON(w, r, &req, true); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		if len(req.Candidates) > 256 {
			writeWorkspaceControlError(w, http.StatusBadRequest, errors.New("candidates exceeds 256 limit"))
			return
		}
		candidates := req.Candidates
		if candidates == nil {
			candidates = d.defaultScoreCandidates()
		}
		ranked := dispatch.RankNodes(candidates, req.RequireGPU)
		writeControlJSON(w, http.StatusOK, dispatch.ScoreNodesResponse{
			RequireGPU: req.RequireGPU,
			Ranked:     ranked,
		})

	default:
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func mapDispatchErrorStatus(err error) int {
	switch {
	case errors.Is(err, dispatch.ErrRunNotFound),
		errors.Is(err, dispatch.ErrNodeNotFound),
		errors.Is(err, dispatch.ErrGateNotFound):
		return http.StatusNotFound
	case errors.Is(err, dispatch.ErrRunExists),
		errors.Is(err, dispatch.ErrNodeExists),
		errors.Is(err, dispatch.ErrGateExists),
		errors.Is(err, dispatch.ErrGateAlreadyResolved),
		errors.Is(err, dispatch.ErrRunCanceled):
		return http.StatusConflict
	case errors.Is(err, dispatch.ErrGateExpired):
		return http.StatusGone
	case errors.Is(err, dispatch.ErrSymlinkForbidden):
		return http.StatusForbidden
	case errors.Is(err, dispatch.ErrStoreLimitReached):
		return http.StatusTooManyRequests
	case errors.Is(err, dispatch.ErrInvalidDAG),
		errors.Is(err, dispatch.ErrCycleDetected),
		errors.Is(err, dispatch.ErrInvalidPath),
		errors.Is(err, dispatch.ErrInvalidBranchRef),
		errors.Is(err, dispatch.ErrNotGitRepo):
		return http.StatusBadRequest
	default:
		return http.StatusInternalServerError
	}
}

func (d *Daemon) handleControlRuns(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	switch r.Method {
	case http.MethodGet:
		runs, err := rt.runs.ListRuns()
		if err != nil {
			writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
			return
		}
		filterRunID := strings.TrimSpace(r.URL.Query().Get("runId"))
		filterStatus := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("status")))
		if filterStatus == "cancelled" {
			filterStatus = string(dispatch.RunCanceled)
		}
		if filterRunID != "" || filterStatus != "" {
			filtered := make([]dispatch.DAGRunRecord, 0, len(runs))
			for _, run := range runs {
				if filterRunID != "" && run.ID != filterRunID {
					continue
				}
				if filterStatus != "" && string(run.Status) != filterStatus {
					continue
				}
				filtered = append(filtered, run)
			}
			runs = filtered
		}
		if runs == nil {
			runs = []dispatch.DAGRunRecord{}
		}
		writeControlJSON(w, http.StatusOK, map[string]any{"runs": runs})

	case http.MethodPost:
		var req dispatch.CreateRunRequest
		if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		run, err := rt.runs.CreateRun(req)
		if err != nil {
			writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
			return
		}
		writeControlJSON(w, http.StatusCreated, map[string]any{"run": run})
	}
}

type runCancelControlRequest struct {
	RunID string `json:"runId"`
}

func (d *Daemon) handleControlRunsCancel(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req runCancelControlRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	run, err := rt.runs.CancelRun(req.RunID)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{"run": run})
}

func (d *Daemon) handleControlRunsDispatch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req dispatch.DispatchNodeRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	run, node, err := rt.runs.DispatchNode(req)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{"run": run, "node": node})
}

func (d *Daemon) handleControlRunsDispatchDone(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req dispatch.CompleteNodeRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	run, node, err := rt.runs.CompleteNode(req)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{"run": run, "node": node})
}

func (d *Daemon) handleControlGatesAsk(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req dispatch.AskGateRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	gate, err := rt.runs.AskGate(req)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}
	writeControlJSON(w, http.StatusCreated, map[string]any{"gate": gate})
}

func (d *Daemon) handleControlGatesResolve(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req dispatch.ResolveGateRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	gate, err := rt.runs.ResolveGate(req)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{"gate": gate})
}

func (d *Daemon) handleControlWorktreesHandoff(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("worktree handoff is disabled in sandbox mode"))
		return
	}
	var req dispatch.HandoffRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	repoParam, err := validateControlParam(req.RepoRoot, "repoRoot", maxWorkspaceParamBytes, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	req.RepoRoot = ExpandPath(repoParam)
	if strings.TrimSpace(req.SourceNode) == "" {
		if sid := strings.TrimSpace(d.SelfNodeID()); sid != "" {
			req.SourceNode = sid
		} else {
			req.SourceNode = "local"
		}
	}

	pkg, err := dispatch.PrepareHandoff(r.Context(), req)
	if err != nil {
		writeWorkspaceControlError(w, mapDispatchErrorStatus(err), err)
		return
	}

	if req.SuspendLocal {
		if wsRT, werr := d.ensureWorkspaceControl(); werr == nil && wsRT != nil && wsRT.worktrees != nil {
			wsID := strings.TrimSpace(req.WorkspaceID)
			if wsID == "" {
				wsID = worktree.WorktreeID(req.RepoRoot)
			}
			_ = wsRT.worktrees.SetSleep(wsID, worktree.WithResumeRecord(worktree.ResumeRecord{
				WorktreeID:  wsID,
				Path:        req.RepoRoot,
				Branch:      pkg.TempBranch,
				LastSummary: pkg.SummaryRedacted,
				SleptAtMs:   pkg.CreatedAtUnixMs,
			}))
		}
	}

	writeControlJSON(w, http.StatusOK, map[string]any{"handoff": pkg})
}

type saveAIOpsBotRequest struct {
	Bot aiops.AIOpsBotConfig `json:"bot"`
}

func (d *Daemon) handleControlAIOpsBots(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	switch r.Method {
	case http.MethodGet:
		bots, incidents, err := rt.bots.List()
		if err != nil {
			code := http.StatusInternalServerError
			if errors.Is(err, aiops.ErrSymlinkForbidden) {
				code = http.StatusForbidden
			}
			writeWorkspaceControlError(w, code, err)
			return
		}
		if filterNodeID := strings.TrimSpace(r.URL.Query().Get("nodeId")); filterNodeID != "" {
			filtered := make([]aiops.AIOpsIncidentRecord, 0, len(incidents))
			for _, inc := range incidents {
				if inc.NodeID == filterNodeID {
					filtered = append(filtered, inc)
				}
			}
			incidents = filtered
		}
		writeControlJSON(w, http.StatusOK, map[string]any{
			"bots":      bots,
			"incidents": incidents,
		})

	case http.MethodPost:
		var req saveAIOpsBotRequest
		if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
			writeWorkspaceControlError(w, http.StatusBadRequest, err)
			return
		}
		if memCount, merr := rt.memory.MemoryEntriesCount(); merr == nil && req.Bot.MemoryEntriesCount == 0 {
			req.Bot.MemoryEntriesCount = memCount
		}
		saved, err := rt.bots.SaveBot(req.Bot)
		if err != nil {
			code := http.StatusBadRequest
			switch {
			case errors.Is(err, aiops.ErrSymlinkForbidden):
				code = http.StatusForbidden
			case errors.Is(err, aiops.ErrBotStoreLimitReached):
				code = http.StatusTooManyRequests
			}
			writeWorkspaceControlError(w, code, err)
			return
		}
		writeControlJSON(w, http.StatusCreated, map[string]any{"bot": saved})
	}
}

func (d *Daemon) handleControlAIOpsTriage(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeWorkspaceControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		writeWorkspaceControlError(w, http.StatusServiceUnavailable, err)
		return
	}
	var req aiops.TriageRequest
	if err := decodeAgentControlJSON(w, r, &req, false); err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	nodeID, err := validateControlParam(req.NodeID, "nodeId", maxWorkspaceIDBytes, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	metricKind, err := validateControlParam(req.MetricKind, "metricKind", 64, true)
	if err != nil {
		writeWorkspaceControlError(w, http.StatusBadRequest, err)
		return
	}
	req.NodeID = nodeID
	req.MetricKind = strings.ToLower(metricKind)

	// Zero-trust dual gate: this endpoint always executes RunTriage locally, so BOTH the explicit
	// request flag AND this daemon's local NodeSelfPolicy.AllowReadOnlyTriageAgent MUST be true
	// regardless of req.NodeID (prevents "LOCAL" or "remote-spoof" bypasses).
	if !req.AllowReadOnlyTriageAgent || !d.GetSelfPolicy().AllowReadOnlyTriageAgent {
		writeWorkspaceControlError(w, http.StatusForbidden, aiops.ErrTriagePolicyDisabled)
		return
	}
	if len(req.Commands) > 0 && !d.agentHookAllowed() {
		writeWorkspaceControlError(w, http.StatusForbidden, errors.New("AIOps subprocess execution is disabled in sandbox mode"))
		return
	}

	var cooldownOverride time.Duration
	var budgetOverride int
	if botID := strings.TrimSpace(req.BotID); botID != "" {
		bot, found, berr := rt.bots.GetBot(botID)
		if berr != nil {
			writeWorkspaceControlError(w, http.StatusInternalServerError, berr)
			return
		}
		if !found {
			writeWorkspaceControlError(w, http.StatusNotFound, errors.New("AIOps bot not found"))
			return
		}
		if !req.Manual && (!bot.Enabled || !bot.AutoTriggerEnabled) {
			writeWorkspaceControlError(w, http.StatusForbidden, errors.New("AIOps bot is disabled or auto-trigger is disabled"))
			return
		}
		cooldownOverride = time.Duration(bot.TriageCooldownSec) * time.Second
		budgetOverride = bot.DailyBudget
		if req.MaxToolRounds <= 0 || req.MaxToolRounds > bot.MaxToolRounds {
			req.MaxToolRounds = bot.MaxToolRounds
		}
		if req.MaxDurationSec <= 0 || req.MaxDurationSec > bot.MaxDurationSec {
			req.MaxDurationSec = bot.MaxDurationSec
		}
	}

	// Validate every command against the fail-closed whitelist BEFORE consuming cooldown or budget.
	maxRounds := req.MaxToolRounds
	if maxRounds <= 0 || maxRounds > aiops.MaxToolRoundsCap {
		maxRounds = aiops.MaxToolRoundsCap
	}
	if len(req.Commands) > maxRounds {
		writeWorkspaceControlError(w, http.StatusBadRequest, fmt.Errorf("%w: %d > %d", aiops.ErrToolRoundLimitExceeded, len(req.Commands), maxRounds))
		return
	}
	for _, rawCmd := range req.Commands {
		if _, verr := aiops.ValidateReadOnlyCommand(rawCmd); verr != nil {
			writeWorkspaceControlError(w, http.StatusForbidden, verr)
			return
		}
	}

	acq, err := rt.triggers.TryAcquire(req.NodeID, req.MetricKind, req.IncidentID, req.Manual, cooldownOverride, budgetOverride)
	if err != nil {
		if errors.Is(err, aiops.ErrDailyBudgetExceeded) || errors.Is(err, aiops.ErrConcurrentTriageActive) {
			writeWorkspaceControlError(w, http.StatusTooManyRequests, err)
			return
		}
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	if acq.Deduplicated {
		inc, aerr := rt.bots.AppendIncident(aiops.AIOpsIncidentRecord{
			BotID:           strings.TrimSpace(req.BotID),
			NodeID:          req.NodeID,
			MetricKind:      req.MetricKind,
			IncidentID:      strings.TrimSpace(req.IncidentID),
			IncidentKey:     acq.IncidentKey,
			Deduplicated:    true,
			Manual:          req.Manual,
			Status:          "deduplicated",
			SummaryRedacted: acq.Reason,
			CreatedAtUnixMs: time.Now().UTC().UnixMilli(),
		})
		if aerr != nil {
			writeWorkspaceControlError(w, http.StatusInternalServerError, aerr)
			return
		}
		writeControlJSON(w, http.StatusOK, map[string]any{
			"deduplicated": true,
			"incident":     inc,
		})
		return
	}
	defer acq.Release()

	card, err := aiops.RunTriage(r.Context(), req, rt.triageExec)
	if err != nil {
		code := http.StatusBadRequest
		if errors.Is(err, aiops.ErrTriagePolicyDisabled) || errors.Is(err, aiops.ErrCommandRejected) {
			code = http.StatusForbidden
		}
		writeWorkspaceControlError(w, code, err)
		return
	}
	cardCopy := card
	inc, err := rt.bots.AppendIncident(aiops.AIOpsIncidentRecord{
		BotID:           strings.TrimSpace(req.BotID),
		NodeID:          req.NodeID,
		MetricKind:      req.MetricKind,
		IncidentID:      card.IncidentID,
		IncidentKey:     acq.IncidentKey,
		Deduplicated:    false,
		Manual:          req.Manual,
		Status:          "completed",
		SummaryRedacted: card.SummaryRedacted,
		CreatedAtUnixMs: card.CreatedAtUnixMs,
		CardID:          card.ID,
		Card:            &cardCopy,
	})
	if err != nil {
		writeWorkspaceControlError(w, http.StatusInternalServerError, err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"deduplicated": false,
		"incident":     inc,
		"card":         card,
	})
}
