package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/dispatch"
	"sshmon/mesh/proto"
)

func resolveRunStorePath(flagPath string, deps cliDeps) (string, error) {
	if p := strings.TrimSpace(flagPath); p != "" {
		return p, nil
	}
	if p := strings.TrimSpace(deps.getenv(envRunStoreFile)); p != "" {
		return p, nil
	}
	base, err := deps.userConfigDir()
	if err != nil {
		return "", fmt.Errorf("resolve user config dir: %w", err)
	}
	return filepath.Join(base, proto.BrandSlug, "dag-runs.json"), nil
}

func splitCSVFlags(raw string) []string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	parts := strings.Split(trimmed, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if t := strings.TrimSpace(p); t != "" {
			out = append(out, t)
		}
	}
	return out
}

func readBoundedInputFile(filePath string, deps cliDeps, maxBytes int64) ([]byte, error) {
	var r io.Reader
	if filePath == "-" {
		r = deps.stdin
	} else {
		f, err := os.Open(filePath)
		if err != nil {
			return nil, err
		}
		defer f.Close()
		r = f
	}
	raw, err := io.ReadAll(io.LimitReader(r, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(raw)) > maxBytes {
		return nil, fmt.Errorf("input exceeds %d bytes limit", maxBytes)
	}
	return raw, nil
}

// --- node score [--gpu] [--candidates file.json] [--json] ---

func runNodeScore(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("node score", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var requireGPU bool
	var candidatesFile string
	fs.BoolVar(&requireGPU, "gpu", false, "reweight NodeDispatchScore to prioritize GPU headroom (0.50)")
	fs.StringVar(&candidatesFile, "candidates", "", "optional JSON file (or '-') with candidate NodeScoreInput array")
	if _, err := parseSubFlags("node score", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"candidates": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}

	var candidates []dispatch.NodeScoreInput
	if strings.TrimSpace(candidatesFile) != "" {
		raw, err := readBoundedInputFile(strings.TrimSpace(candidatesFile), deps, maxPlanFileBytes)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "read_failed", err.Error())
		}
		if err := json.Unmarshal(raw, &candidates); err != nil {
			var wrapped dispatch.ScoreNodesRequest
			if werr := json.Unmarshal(raw, &wrapped); werr != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_json", fmt.Sprintf("decode candidates JSON: %v", err))
			}
			candidates = wrapped.Candidates
			if wrapped.RequireGPU {
				requireGPU = true
			}
		}
	}

	var resp dispatch.ScoreNodesResponse
	if strings.TrimSpace(g.controlURL) != "" || strings.TrimSpace(g.controlSock) != "" {
		var (
			raw []byte
			err error
		)
		if candidates != nil {
			raw, _, err = doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/nodes/score", nil, dispatch.ScoreNodesRequest{
				RequireGPU: requireGPU,
				Candidates: candidates,
			})
		} else {
			q := url.Values{}
			if requireGPU {
				q.Set("gpu", "true")
			}
			raw, _, err = doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/nodes/score", q, nil)
		}
		if err != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", err.Error(), g.controlToken)
		}
		if err := json.Unmarshal(raw, &resp); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
	} else {
		if candidates == nil {
			const gib = int64(1024 * 1024 * 1024)
			candidates = []dispatch.NodeScoreInput{
				{
					NodeID:         "local",
					Label:          "This Mac / Local",
					Tier:           "local",
					Online:         true,
					CPULoadRatio:   0.25,
					FreeMemBytes:   8 * gib,
					TotalMemBytes:  16 * gib,
					FreeDiskBytes:  50 * gib,
					TotalDiskBytes: 256 * gib,
					RTTMs:          0,
				},
			}
		}
		resp = dispatch.ScoreNodesResponse{
			RequireGPU: requireGPU,
			Ranked:     dispatch.RankNodes(candidates, requireGPU),
		}
	}

	var b strings.Builder
	fmt.Fprintf(&b, "requireGpu=%t count=%d\n", resp.RequireGPU, len(resp.Ranked))
	for _, r := range resp.Ranked {
		fmt.Fprintf(&b, "  - %s\tscore=%.2f\teligible=%t\ttier=%s\treasons=%s\n",
			r.NodeID, r.Score, r.Eligible, r.Tier, strings.Join(r.RejectReasons, ","))
	}
	return writeSuccess(deps, g.jsonOut, resp, b.String())
}

// --- run create|status|cancel ---

func runOrchestrationRun(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty run <create|status|cancel> [flags]")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "create":
		return runOrchestrationRunCreate(ctx, rest, g, deps)
	case "status":
		return runOrchestrationRunStatus(ctx, rest, g, deps)
	case "cancel":
		return runOrchestrationRunCancel(ctx, rest, g, deps)
	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown run subcommand %q (expected create|status|cancel)", sub))
	}
}

func runOrchestrationRunCreate(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("run create", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var (
		idFlag      string
		goalFlag    string
		strategyStr string
		fileFlag    string
		storeFlag   string
		requireGPU  bool
		maxRetries  int
		maxMinutes  int
	)
	fs.StringVar(&idFlag, "id", "", "optional run id")
	fs.StringVar(&goalFlag, "goal", "", "run goal summary")
	fs.StringVar(&strategyStr, "strategy", "", "orchestration strategy: autopilot|dag|race")
	fs.StringVar(&fileFlag, "file", "", "path to run.yaml or run.json (or '-' for stdin)")
	fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
	fs.BoolVar(&requireGPU, "gpu", false, "require GPU-capable target nodes")
	fs.IntVar(&maxRetries, "max-retries", 0, "max self-heal retries (0..5)")
	fs.IntVar(&maxMinutes, "max-minutes", 0, "max run duration in minutes (1..1440)")

	pos, err := parseSubFlags("run create", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"id": true, "goal": true, "strategy": true, "file": true, "store": true,
		"max-retries": true, "max-minutes": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}

	var req dispatch.CreateRunRequest
	if strings.TrimSpace(fileFlag) != "" {
		raw, rerr := readBoundedInputFile(strings.TrimSpace(fileFlag), deps, maxPlanFileBytes)
		if rerr != nil {
			return writeFailure(deps, g.jsonOut, exitError, "read_failed", rerr.Error())
		}
		parsed, perr := parseRunSpecDocument(raw)
		if perr != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_run_file", perr.Error())
		}
		req = parsed
	}
	if strings.TrimSpace(idFlag) != "" {
		req.ID = strings.TrimSpace(idFlag)
	}
	if strings.TrimSpace(goalFlag) != "" {
		req.Goal = strings.TrimSpace(goalFlag)
	} else if req.Goal == "" && len(pos) > 0 {
		req.Goal = strings.TrimSpace(strings.Join(pos, " "))
	}
	if strings.TrimSpace(strategyStr) != "" {
		req.Strategy = dispatch.DAGRunStrategy(strings.ToLower(strings.TrimSpace(strategyStr)))
	} else if req.Strategy == "" {
		req.Strategy = dispatch.StrategyDAG
	}
	if req.PreferredNode == "" {
		tn, terr := validateTargetNode(g.targetNode)
		if terr != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", terr.Error())
		}
		req.PreferredNode = tn
	}
	if requireGPU {
		req.RequireGPU = true
	}
	if maxRetries < 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", "--max-retries must be non-negative")
	}
	if maxMinutes < 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", "--max-minutes must be non-negative")
	}
	if maxRetries > 0 {
		req.MaxRetries = maxRetries
	}
	if maxMinutes > 0 {
		req.MaxRunMinutes = maxMinutes
	}
	if strings.TrimSpace(req.Goal) == "" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_goal", "usage: airtty run create --goal \"<text>\" [--strategy autopilot|dag|race] [--file run.yaml] [--json]")
	}

	if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/runs", nil, req); configured {
		if cerr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
		}
		var out struct {
			Run dispatch.DAGRunRecord `json:"run"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		human := fmt.Sprintf("created run=%s strategy=%s status=%s nodes=%d\n", out.Run.ID, out.Run.Strategy, out.Run.Status, len(out.Run.Nodes))
		return writeSuccess(deps, g.jsonOut, map[string]any{"run": out.Run}, human)
	}

	storePath, err := resolveRunStorePath(storeFlag, deps)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
	}
	store := dispatch.NewRunStore(storePath)
	runRec, err := store.CreateRun(req)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "run_create_failed", err.Error())
	}
	human := fmt.Sprintf("created run=%s strategy=%s status=%s nodes=%d\n", runRec.ID, runRec.Strategy, runRec.Status, len(runRec.Nodes))
	return writeSuccess(deps, g.jsonOut, map[string]any{"run": runRec}, human)
}

func runOrchestrationRunStatus(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("run status", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var runID, storeFlag string
	fs.StringVar(&runID, "run", "", "optional run id to inspect")
	fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
	pos, err := parseSubFlags("run status", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"run": true, "store": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if runID == "" && len(pos) > 0 {
		runID = strings.TrimSpace(pos[0])
	}

	var runs []dispatch.DAGRunRecord
	if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/runs", nil, nil); configured {
		if cerr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
		}
		var out struct {
			Runs []dispatch.DAGRunRecord `json:"runs"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		runs = out.Runs
	} else {
		storePath, err := resolveRunStorePath(storeFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
		}
		list, err := dispatch.NewRunStore(storePath).ListRuns()
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
		}
		runs = list
	}

	if runID != "" {
		for _, r := range runs {
			if r.ID == runID {
				human := fmt.Sprintf("run=%s strategy=%s status=%s nodes=%d gates=%d\n", r.ID, r.Strategy, r.Status, len(r.Nodes), len(r.Gates))
				return writeSuccess(deps, g.jsonOut, map[string]any{"run": r}, human)
			}
		}
		return writeFailure(deps, g.jsonOut, exitError, "run_not_found", fmt.Sprintf("run %q not found", runID))
	}
	if runs == nil {
		runs = []dispatch.DAGRunRecord{}
	}
	var b strings.Builder
	fmt.Fprintf(&b, "runs=%d\n", len(runs))
	for _, r := range runs {
		fmt.Fprintf(&b, "  - %s\t%s\t%s\tnodes=%d\tgates=%d\n", r.ID, r.Strategy, r.Status, len(r.Nodes), len(r.Gates))
	}
	return writeSuccess(deps, g.jsonOut, map[string]any{"runs": runs}, b.String())
}

func runOrchestrationRunCancel(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("run cancel", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var runID, storeFlag string
	fs.StringVar(&runID, "run", "", "run id to cancel")
	fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
	pos, err := parseSubFlags("run cancel", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"run": true, "store": true,
	})
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if runID == "" && len(pos) > 0 {
		runID = strings.TrimSpace(pos[0])
	}
	if runID == "" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_run", "usage: airtty run cancel --run <id> [--json]")
	}

	if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/runs/cancel", nil, map[string]string{"runId": runID}); configured {
		if cerr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
		}
		var out struct {
			Run dispatch.DAGRunRecord `json:"run"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"run": out.Run}, fmt.Sprintf("canceled run=%s status=%s\n", out.Run.ID, out.Run.Status))
	}

	storePath, err := resolveRunStorePath(storeFlag, deps)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
	}
	rec, err := dispatch.NewRunStore(storePath).CancelRun(runID)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "run_cancel_failed", err.Error())
	}
	return writeSuccess(deps, g.jsonOut, map[string]any{"run": rec}, fmt.Sprintf("canceled run=%s status=%s\n", rec.ID, rec.Status))
}

// --- dispatch create|list|done ---

func runOrchestrationDispatch(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty dispatch <create|list|done> --run <id> [flags]")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "create":
		fs := flag.NewFlagSet("dispatch create", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var (
			runID, nodeID, title, agentKind, depsCSV, prompt, wsID, parentWS, branch, storeFlag string
			requireGPU                                                                          bool
		)
		fs.StringVar(&runID, "run", "", "run id")
		fs.StringVar(&nodeID, "node", "", "optional node id")
		fs.StringVar(&title, "title", "", "optional node title")
		fs.StringVar(&agentKind, "agent", "", "optional agent kind")
		fs.StringVar(&depsCSV, "depends-on", "", "comma-separated upstream node ids")
		fs.StringVar(&prompt, "prompt", "", "task prompt (redacted on storage)")
		fs.StringVar(&wsID, "ws", "", "workspace id")
		fs.StringVar(&parentWS, "parent-ws", "", "parent workspace id for lineage")
		fs.StringVar(&branch, "branch", "", "git branch name")
		fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
		fs.BoolVar(&requireGPU, "gpu", false, "node requires GPU")
		if _, err := parseSubFlags("dispatch create", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"run": true, "node": true, "title": true, "agent": true, "depends-on": true, "prompt": true,
			"ws": true, "parent-ws": true, "branch": true, "store": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if strings.TrimSpace(runID) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_run", "--run <id> is required")
		}
		targetNode, err := validateTargetNode(g.targetNode)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
		}
		req := dispatch.DispatchNodeRequest{
			RunID:             strings.TrimSpace(runID),
			NodeID:            strings.TrimSpace(nodeID),
			Title:             title,
			TargetNode:        targetNode,
			AgentKind:         strings.TrimSpace(agentKind),
			DependsOn:         splitCSVFlags(depsCSV),
			Prompt:            prompt,
			WorkspaceID:       strings.TrimSpace(wsID),
			ParentWorkspaceID: strings.TrimSpace(parentWS),
			Branch:            strings.TrimSpace(branch),
			RequireGPU:        requireGPU,
		}
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/runs/dispatch", nil, req); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			var out struct {
				Run  dispatch.DAGRunRecord  `json:"run"`
				Node dispatch.DAGNodeRecord `json:"node"`
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
			return writeSuccess(deps, g.jsonOut, map[string]any{"run": out.Run, "node": out.Node},
				fmt.Sprintf("dispatched run=%s node=%s target=%s status=%s\n", out.Run.ID, out.Node.ID, out.Node.TargetNode, out.Node.Status))
		}
		storePath, err := resolveRunStorePath(storeFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
		}
		runRec, nodeRec, err := dispatch.NewRunStore(storePath).DispatchNode(req)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "dispatch_failed", err.Error())
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"run": runRec, "node": nodeRec},
			fmt.Sprintf("dispatched run=%s node=%s target=%s status=%s\n", runRec.ID, nodeRec.ID, nodeRec.TargetNode, nodeRec.Status))

	case "list":
		fs := flag.NewFlagSet("dispatch list", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var runID, storeFlag string
		fs.StringVar(&runID, "run", "", "run id")
		fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
		if _, err := parseSubFlags("dispatch list", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"run": true, "store": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if strings.TrimSpace(runID) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_run", "--run <id> is required")
		}
		var runRec dispatch.DAGRunRecord
		found := false
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/runs", nil, nil); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			var out struct {
				Runs []dispatch.DAGRunRecord `json:"runs"`
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
			for _, r := range out.Runs {
				if r.ID == strings.TrimSpace(runID) {
					runRec = r
					found = true
					break
				}
			}
		} else {
			storePath, err := resolveRunStorePath(storeFlag, deps)
			if err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
			}
			r, err := dispatch.NewRunStore(storePath).GetRun(strings.TrimSpace(runID))
			if err == nil {
				runRec = r
				found = true
			} else if !errors.Is(err, dispatch.ErrRunNotFound) {
				return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
			}
		}
		if !found {
			return writeFailure(deps, g.jsonOut, exitError, "run_not_found", fmt.Sprintf("run %q not found", runID))
		}
		var b strings.Builder
		fmt.Fprintf(&b, "run=%s status=%s nodes=%d\n", runRec.ID, runRec.Status, len(runRec.Nodes))
		for _, n := range runRec.Nodes {
			fmt.Fprintf(&b, "  - %s\t%s\ton=%s\tdeps=%s\n", n.ID, n.Status, n.TargetNode, strings.Join(n.DependsOn, ","))
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{
			"runId":  runRec.ID,
			"status": runRec.Status,
			"count":  len(runRec.Nodes),
			"nodes":  runRec.Nodes,
		}, b.String())

	case "done":
		fs := flag.NewFlagSet("dispatch done", flag.ContinueOnError)
		bindCommonFlags(fs, &g)
		var runID, nodeID, statusStr, summary, diffStat, filesCSV, errText, storeFlag string
		fs.StringVar(&runID, "run", "", "run id")
		fs.StringVar(&nodeID, "node", "", "node id")
		fs.StringVar(&statusStr, "status", "passed", "node terminal status: passed|failed|needs_attention")
		fs.StringVar(&summary, "summary", "", "completion summary (redacted)")
		fs.StringVar(&diffStat, "diff-stat", "", "optional diff stat line")
		fs.StringVar(&filesCSV, "files", "", "comma-separated changed file paths")
		fs.StringVar(&errText, "error", "", "optional error text (redacted)")
		fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")
		if _, err := parseSubFlags("dispatch done", rest, fs, map[string]bool{
			"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
			"run": true, "node": true, "status": true, "summary": true, "diff-stat": true,
			"files": true, "error": true, "store": true,
		}); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
		}
		if strings.TrimSpace(runID) == "" || strings.TrimSpace(nodeID) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_args", "--run <id> and --node <id> are required")
		}
		req := dispatch.CompleteNodeRequest{
			RunID:        strings.TrimSpace(runID),
			NodeID:       strings.TrimSpace(nodeID),
			Status:       dispatch.DAGNodeStatus(strings.ToLower(strings.TrimSpace(statusStr))),
			Summary:      summary,
			DiffStat:     diffStat,
			FilesChanged: splitCSVFlags(filesCSV),
			Error:        errText,
		}
		if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/runs/dispatch/done", nil, req); configured {
			if cerr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
			}
			var out struct {
				Run  dispatch.DAGRunRecord  `json:"run"`
				Node dispatch.DAGNodeRecord `json:"node"`
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
			}
			return writeSuccess(deps, g.jsonOut, map[string]any{"run": out.Run, "node": out.Node},
				fmt.Sprintf("completed run=%s node=%s status=%s runStatus=%s\n", out.Run.ID, out.Node.ID, out.Node.Status, out.Run.Status))
		}
		storePath, err := resolveRunStorePath(storeFlag, deps)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
		}
		runRec, nodeRec, err := dispatch.NewRunStore(storePath).CompleteNode(req)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "dispatch_done_failed", err.Error())
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"run": runRec, "node": nodeRec},
			fmt.Sprintf("completed run=%s node=%s status=%s runStatus=%s\n", runRec.ID, nodeRec.ID, nodeRec.Status, runRec.Status))

	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown dispatch subcommand %q (expected create|list|done)", sub))
	}
}

// --- ask --run <id> --gate "<q>" [--timeout 30m] [--json] ---

func runOrchestrationAsk(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("ask", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var gateID, runID, nodeID, question, ctxText, optionsCSV, timeoutStr, storeFlag string
	fs.StringVar(&gateID, "id", "", "optional gate id")
	fs.StringVar(&runID, "run", "", "run id")
	fs.StringVar(&nodeID, "node", "", "optional node id blocked by this gate")
	fs.StringVar(&question, "gate", "", "decision gate question")
	fs.StringVar(&ctxText, "context", "", "optional context preview (redacted)")
	fs.StringVar(&optionsCSV, "options", "", "comma-separated decision options")
	fs.StringVar(&timeoutStr, "timeout", "30m", "gate timeout duration (e.g. 30m, 10s, or integer seconds)")
	fs.StringVar(&storeFlag, "store", "", "local DAG run store path (offline fallback)")

	if _, err := parseSubFlags("ask", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"id": true, "run": true, "node": true, "gate": true, "context": true, "options": true, "timeout": true, "store": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	if strings.TrimSpace(runID) == "" || strings.TrimSpace(question) == "" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_args", "usage: airtty ask --run <id> --gate \"<question>\" [--timeout 30m] [--json]")
	}
	timeoutSec, err := parseTimeoutSeconds(timeoutStr)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_timeout", err.Error())
	}

	req := dispatch.AskGateRequest{
		ID:              strings.TrimSpace(gateID),
		RunID:           strings.TrimSpace(runID),
		NodeID:          strings.TrimSpace(nodeID),
		Question:        question,
		ContextRedacted: ctxText,
		Options:         splitCSVFlags(optionsCSV),
		TimeoutSec:      timeoutSec,
	}
	if raw, configured, cerr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/gates/ask", nil, req); configured {
		if cerr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
		}
		var out struct {
			Gate dispatch.DecisionGateRecord `json:"gate"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"gate": out.Gate},
			fmt.Sprintf("gate=%s run=%s status=%s timeoutSec=%d\n", out.Gate.ID, out.Gate.RunID, out.Gate.Status, out.Gate.TimeoutSec))
	}
	storePath, err := resolveRunStorePath(storeFlag, deps)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "store_error", err.Error())
	}
	gate, err := dispatch.NewRunStore(storePath).AskGate(req)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "gate_ask_failed", err.Error())
	}
	return writeSuccess(deps, g.jsonOut, map[string]any{"gate": gate},
		fmt.Sprintf("gate=%s run=%s status=%s timeoutSec=%d\n", gate.ID, gate.RunID, gate.Status, gate.TimeoutSec))
}

func parseTimeoutSeconds(raw string) (int64, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return dispatch.DefaultGateTimeoutSec, nil
	}
	if secs, err := strconv.ParseInt(s, 10, 64); err == nil {
		if secs <= 0 || secs > dispatch.MaxGateTimeoutSec {
			return 0, fmt.Errorf("timeout must be between 1s and %ds", dispatch.MaxGateTimeoutSec)
		}
		return secs, nil
	}
	d, err := time.ParseDuration(s)
	if err != nil || d < time.Second || int64(d/time.Second) > dispatch.MaxGateTimeoutSec {
		return 0, fmt.Errorf("invalid --timeout %q (expected 1s..24h)", raw)
	}
	return int64(d / time.Second), nil
}

// --- ws handoff --on <node> [--repo <path>] [--json] ---

func runWorkspaceHandoff(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("ws handoff", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var repoFlag, wsID, branch, summary, envHintsCSV string
	var suspendLocal bool
	fs.StringVar(&repoFlag, "repo", "", "repository root (defaults to cwd)")
	fs.StringVar(&wsID, "ws", strings.TrimSpace(deps.getenv(envWorkspaceID)), "optional workspace id")
	fs.StringVar(&branch, "branch", "", "optional temp branch name (defaults to airtty/handoff-<id>)")
	fs.StringVar(&summary, "summary", "", "handoff summary (automatically secret-redacted)")
	fs.StringVar(&envHintsCSV, "env-hints", "", "comma-separated allowlisted non-secret env var key names")
	fs.BoolVar(&suspendLocal, "suspend", false, "mark local workspace suspended after handoff")

	if _, err := parseSubFlags("ws handoff", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"repo": true, "ws": true, "branch": true, "summary": true, "env-hints": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil || targetNode == "local" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_target_node", "usage: airtty ws handoff --on <remote-node> [--repo <path>] [--json]")
	}
	repoRoot, err := resolveRepoRoot(repoFlag, deps)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
	}

	req := dispatch.HandoffRequest{
		RepoRoot:     repoRoot,
		WorkspaceID:  strings.TrimSpace(wsID),
		TargetNode:   targetNode,
		Branch:       strings.TrimSpace(branch),
		Summary:      summary,
		EnvHintKeys:  splitCSVFlags(envHintsCSV),
		SuspendLocal: suspendLocal,
	}
	const maxHandoffControlRespSize int64 = 6 * 1024 * 1024
	if raw, configured, cerr := doControlJSONRequestWithLimit(ctx, g, deps, http.MethodPost, "/v1/worktrees/handoff", nil, req, maxHandoffControlRespSize); configured {
		if cerr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", cerr.Error(), g.controlToken)
		}
		var out struct {
			Handoff dispatch.HandoffPackage `json:"handoff"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "invalid_response", err.Error())
		}
		return writeSuccess(deps, g.jsonOut, map[string]any{"handoff": out.Handoff},
			fmt.Sprintf("handoff=%s target=%s branch=%s patchBytes=%d truncated=%t\n",
				out.Handoff.ID, out.Handoff.TargetNode, out.Handoff.TempBranch, out.Handoff.PatchBytes, out.Handoff.PatchTruncated))
	}

	pkg, err := dispatch.PrepareHandoff(ctx, req)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "handoff_failed", err.Error())
	}
	return writeSuccess(deps, g.jsonOut, map[string]any{"handoff": pkg},
		fmt.Sprintf("handoff=%s target=%s branch=%s patchBytes=%d truncated=%t\n",
			pkg.ID, pkg.TargetNode, pkg.TempBranch, pkg.PatchBytes, pkg.PatchTruncated))
}

// parseRunSpecDocument decodes either JSON or a strict pure-stdlib subset of run.yaml
// (top-level scalar keys + `nodes:` sequence of node objects with inline `[a, b]` or block `dependsOn:`).
func parseRunSpecDocument(raw []byte) (dispatch.CreateRunRequest, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return dispatch.CreateRunRequest{}, errors.New("run spec file is empty")
	}
	if trimmed[0] == '{' {
		var req dispatch.CreateRunRequest
		dec := json.NewDecoder(bytes.NewReader(trimmed))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil {
			return dispatch.CreateRunRequest{}, fmt.Errorf("decode run JSON: %w", err)
		}
		var trailing any
		if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
			return dispatch.CreateRunRequest{}, errors.New("unexpected trailing data after run JSON document")
		}
		return req, nil
	}

	var req dispatch.CreateRunRequest
	inNodes := false
	inDependsOn := false
	nodeIndent := -1
	var cur *dispatch.DAGNodeSpec
	flush := func() {
		if cur != nil {
			req.Nodes = append(req.Nodes, *cur)
			cur = nil
		}
	}

	lines := strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n")
	for lineNo, rawLine := range lines {
		line := stripYAMLComment(rawLine)
		if strings.TrimSpace(line) == "" {
			continue
		}
		wsLen := len(line) - len(strings.TrimLeft(line, " \t"))
		if strings.ContainsRune(line[:wsLen], '\t') {
			return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: tabs are not allowed in run.yaml indentation", lineNo+1)
		}
		indent := wsLen
		content := strings.TrimSpace(line)

		if indent == 0 {
			flush()
			inNodes = false
			inDependsOn = false
			k, v, ok := splitYAMLKV(content)
			if !ok {
				return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: expected key: value", lineNo+1)
			}
			switch k {
			case "id":
				req.ID = unquoteYAMLScalar(v)
			case "goal":
				req.Goal = unquoteYAMLScalar(v)
			case "strategy":
				req.Strategy = dispatch.DAGRunStrategy(strings.ToLower(unquoteYAMLScalar(v)))
			case "preferredNode", "preferred_node":
				req.PreferredNode = unquoteYAMLScalar(v)
			case "requireGpu", "require_gpu":
				b, err := strconv.ParseBool(unquoteYAMLScalar(v))
				if err != nil {
					return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: invalid boolean for %s", lineNo+1, k)
				}
				req.RequireGPU = b
			case "maxRetries", "max_retries":
				n, err := strconv.Atoi(unquoteYAMLScalar(v))
				if err != nil {
					return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: invalid integer for %s", lineNo+1, k)
				}
				req.MaxRetries = n
			case "maxRunMinutes", "max_run_minutes":
				n, err := strconv.Atoi(unquoteYAMLScalar(v))
				if err != nil {
					return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: invalid integer for %s", lineNo+1, k)
				}
				req.MaxRunMinutes = n
			case "nodes":
				if v != "" && v != "[]" {
					return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: nodes must be a YAML sequence", lineNo+1)
				}
				inNodes = true
			default:
				return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: unknown top-level key %q", lineNo+1, k)
			}
			continue
		}

		if !inNodes {
			return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: unexpected indented line", lineNo+1)
		}
		if strings.HasPrefix(content, "- ") || content == "-" {
			if inDependsOn && cur != nil && nodeIndent >= 0 && indent > nodeIndent {
				dep := unquoteYAMLScalar(strings.TrimSpace(strings.TrimPrefix(content, "-")))
				if dep != "" {
					cur.DependsOn = append(cur.DependsOn, dep)
				}
				continue
			}
			flush()
			inDependsOn = false
			nodeIndent = indent
			cur = &dispatch.DAGNodeSpec{}
			rest := strings.TrimSpace(strings.TrimPrefix(content, "-"))
			if rest != "" {
				k, v, ok := splitYAMLKV(rest)
				if !ok {
					return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: expected node key: value", lineNo+1)
				}
				isDepBlock, err := assignNodeYAMLField(cur, k, v, lineNo+1)
				if err != nil {
					return dispatch.CreateRunRequest{}, err
				}
				inDependsOn = isDepBlock
			}
			continue
		}
		if cur == nil {
			return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: node property before '- ' item", lineNo+1)
		}
		inDependsOn = false
		k, v, ok := splitYAMLKV(content)
		if !ok {
			return dispatch.CreateRunRequest{}, fmt.Errorf("line %d: expected node key: value", lineNo+1)
		}
		isDepBlock, err := assignNodeYAMLField(cur, k, v, lineNo+1)
		if err != nil {
			return dispatch.CreateRunRequest{}, err
		}
		inDependsOn = isDepBlock
	}
	flush()
	return req, nil
}

func assignNodeYAMLField(node *dispatch.DAGNodeSpec, k, v string, lineNo int) (bool, error) {
	switch k {
	case "id":
		node.ID = unquoteYAMLScalar(v)
	case "title":
		node.Title = unquoteYAMLScalar(v)
	case "prompt":
		node.Prompt = unquoteYAMLScalar(v)
	case "targetNode", "target_node", "on":
		node.TargetNode = unquoteYAMLScalar(v)
	case "agentKind", "agent_kind", "agent":
		node.AgentKind = unquoteYAMLScalar(v)
	case "workspaceId", "workspace_id":
		node.WorkspaceID = unquoteYAMLScalar(v)
	case "parentWorkspaceId", "parent_workspace_id":
		node.ParentWorkspaceID = unquoteYAMLScalar(v)
	case "branch":
		node.Branch = unquoteYAMLScalar(v)
	case "requireGpu", "require_gpu":
		b, err := strconv.ParseBool(unquoteYAMLScalar(v))
		if err != nil {
			return false, fmt.Errorf("line %d: invalid boolean for %s", lineNo, k)
		}
		node.RequireGPU = b
	case "dependsOn", "depends_on":
		if v == "" {
			return true, nil
		}
		if strings.HasPrefix(v, "[") && strings.HasSuffix(v, "]") {
			inner := strings.TrimSpace(v[1 : len(v)-1])
			if inner == "" {
				node.DependsOn = nil
				return false, nil
			}
			for _, item := range strings.Split(inner, ",") {
				if clean := unquoteYAMLScalar(strings.TrimSpace(item)); clean != "" {
					node.DependsOn = append(node.DependsOn, clean)
				}
			}
			return false, nil
		}
		node.DependsOn = splitCSVFlags(unquoteYAMLScalar(v))
	default:
		return false, fmt.Errorf("line %d: unknown node key %q", lineNo, k)
	}
	return false, nil
}

func splitYAMLKV(s string) (string, string, bool) {
	idx := strings.IndexByte(s, ':')
	if idx <= 0 {
		return "", "", false
	}
	k := strings.TrimSpace(s[:idx])
	v := strings.TrimSpace(s[idx+1:])
	if k == "" {
		return "", "", false
	}
	return k, v, true
}

func unquoteYAMLScalar(v string) string {
	s := strings.TrimSpace(v)
	if len(s) >= 2 {
		if (s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'') {
			return s[1 : len(s)-1]
		}
	}
	return s
}

func stripYAMLComment(line string) string {
	var quote rune
	for i, r := range line {
		if quote != 0 {
			if r == quote {
				quote = 0
			}
			continue
		}
		if r == '\'' || r == '"' {
			quote = r
			continue
		}
		if r == '#' && (i == 0 || line[i-1] == ' ' || line[i-1] == '\t') {
			return line[:i]
		}
	}
	return line
}
