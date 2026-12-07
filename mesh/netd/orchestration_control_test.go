package netd

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/aiops"
	"sshmon/mesh/dispatch"
	"sshmon/mesh/proto"
)

func TestOrchestrationScoreRunsGatesHandoffAndAIOps(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.controlToken = "m4-ctrl-secret"
	d.controlRequireToken = true
	authHandler := d.controlTokenMiddleware(d.ControlHandler())

	// 1. Auth guard (401) & sandbox guard (403 on handoff + triage commands).
	if rec := doControlJSON(t, authHandler, "", http.MethodGet, "/v1/runs", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", rec.Code)
	}
	if rec := doControlJSON(t, authHandler, "m4-ctrl-secret", http.MethodPost, "/v1/worktrees/handoff", map[string]any{
		"repoRoot":   "/tmp",
		"targetNode": "dev-linux-01",
	}); rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 in sandbox mode for handoff, got %d: %s", rec.Code, rec.Body.String())
	}

	// 1b. Method 405 MUST be checked before ensureOrchestrationControl even when StateDir is empty.
	emptyD := &Daemon{}
	if rec := doControlJSON(t, emptyD.ControlHandler(), "", http.MethodDelete, "/v1/runs", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for DELETE /v1/runs with empty StateDir, got %d", rec.Code)
	}
	if rec := doControlJSON(t, emptyD.ControlHandler(), "", http.MethodDelete, "/v1/aiops/bots", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for DELETE /v1/aiops/bots with empty StateDir, got %d", rec.Code)
	}

	// Switch off sandbox for full orchestration control tests (still zero loopback TCP binds).
	d.cfg.SandboxInProcess = false
	handler := d.controlTokenMiddleware(d.ControlHandler())

	// 2. GET & POST /v1/nodes/score
	rec := doControlJSON(t, handler, "m4-ctrl-secret", http.MethodGet, "/v1/nodes/score?gpu=true", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/nodes/score failed: %d %s", rec.Code, rec.Body.String())
	}
	var scoreResp dispatch.ScoreNodesResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &scoreResp); err != nil || !scoreResp.RequireGPU || len(scoreResp.Ranked) == 0 {
		t.Fatalf("unexpected GET score resp: %+v err=%v", scoreResp, err)
	}

	const gib = int64(1024 * 1024 * 1024)
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/nodes/score", dispatch.ScoreNodesRequest{
		RequireGPU: true,
		Candidates: []dispatch.NodeScoreInput{
			{NodeID: "cpu-only", Label: "CPU", Tier: "mesh_netd", Online: true, CPULoadRatio: 0.1, FreeMemBytes: 16 * gib, TotalMemBytes: 32 * gib, FreeDiskBytes: 100 * gib, TotalDiskBytes: 200 * gib, HasGPU: false, RTTMs: 10},
			{NodeID: "gpu-box", Label: "GPU", Tier: "mesh_netd", Online: true, CPULoadRatio: 0.2, FreeMemBytes: 16 * gib, TotalMemBytes: 32 * gib, FreeDiskBytes: 100 * gib, TotalDiskBytes: 200 * gib, HasGPU: true, GPUHeadroom: 0.9, RTTMs: 25},
		},
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/nodes/score failed: %d %s", rec.Code, rec.Body.String())
	}
	scoreResp = dispatch.ScoreNodesResponse{}
	if err := json.Unmarshal(rec.Body.Bytes(), &scoreResp); err != nil {
		t.Fatal(err)
	}
	if len(scoreResp.Ranked) != 2 || scoreResp.Ranked[0].NodeID != "gpu-box" || !scoreResp.Ranked[0].Eligible || scoreResp.Ranked[1].Eligible {
		t.Fatalf("unexpected POST score ranking: %+v", scoreResp.Ranked)
	}

	// 3. Runs + Dispatch + Done + DecisionGate CAS (409 / 410) + Cancel.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/runs", dispatch.CreateRunRequest{
		ID:       "run-ctrl-1",
		Goal:     "Coordinate cross-machine M4 test",
		Strategy: dispatch.StrategyDAG,
		Nodes: []dispatch.DAGNodeSpec{
			{ID: "n1", Title: "Build", TargetNode: "local", WorkspaceID: "ws-1", Branch: "main"},
			{ID: "n2", Title: "Verify", TargetNode: "gpu-box", DependsOn: []string{"n1"}, WorkspaceID: "ws-2", ParentWorkspaceID: "ws-1", Branch: "feat/verify"},
		},
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /v1/runs expected 201, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodGet, "/v1/runs", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "run-ctrl-1") {
		t.Fatalf("GET /v1/runs failed: %d %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/runs/dispatch", dispatch.DispatchNodeRequest{
		RunID: "run-ctrl-1", NodeID: "n1", TargetNode: "local", AgentKind: "codex",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/runs/dispatch failed: %d %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/runs/dispatch/done", dispatch.CompleteNodeRequest{
		RunID: "run-ctrl-1", NodeID: "n1", Status: dispatch.NodePassed, Summary: "ok", FilesChanged: []string{"main.go"},
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/runs/dispatch/done failed: %d %s", rec.Code, rec.Body.String())
	}

	// Gate ask -> resolve (200) -> double resolve (409)
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/gates/ask", dispatch.AskGateRequest{
		ID: "gate-1", RunID: "run-ctrl-1", NodeID: "n2", Question: "Ship to GPU node?", Options: []string{"yes", "no"},
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /v1/gates/ask expected 201, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/gates/resolve", dispatch.ResolveGateRequest{
		GateID: "gate-1", Allow: true, SelectedOption: "yes", ActorDeviceID: "iphone-1",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/gates/resolve expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/gates/resolve", dispatch.ResolveGateRequest{
		GateID: "gate-1", Allow: false, SelectedOption: "no", ActorDeviceID: "iphone-1",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on already-resolved gate, got %d: %s", rec.Code, rec.Body.String())
	}

	// Expired gate -> 410 Gone
	rt, err := d.ensureOrchestrationControl()
	if err != nil {
		t.Fatal(err)
	}
	clk := time.Date(2026, 12, 7, 15, 0, 0, 0, time.UTC)
	rt.runs.SetClockForTest(func() time.Time { return clk })
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/gates/ask", dispatch.AskGateRequest{
		ID: "gate-exp", RunID: "run-ctrl-1", Question: "Short TTL?", TimeoutSec: 10,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("ask gate-exp failed: %d", rec.Code)
	}
	clk = clk.Add(15 * time.Second)
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/gates/resolve", dispatch.ResolveGateRequest{
		GateID: "gate-exp", Allow: true,
	})
	if rec.Code != http.StatusGone {
		t.Fatalf("expected 410 on expired gate, got %d: %s", rec.Code, rec.Body.String())
	}

	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/runs/cancel", map[string]string{"runId": "run-ctrl-1"})
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"canceled"`) {
		t.Fatalf("POST /v1/runs/cancel failed: %d %s", rec.Code, rec.Body.String())
	}

	// 4. POST /v1/worktrees/handoff with real temp git repo.
	repo := initWorkspaceControlTestRepo(t)
	if err := os.WriteFile(filepath.Join(repo, "main.go"), []byte("package main\n\nfunc main() { println(1) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/worktrees/handoff", dispatch.HandoffRequest{
		RepoRoot:     repo,
		WorkspaceID:  "ws-handoff",
		TargetNode:   "dev-linux-01",
		Summary:      "Handoff secret=sk-live-secret1234567890",
		EnvHintKeys:  []string{"GOFLAGS", "SECRET_TOKEN", "NODE_ENV"},
		SuspendLocal: true,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/worktrees/handoff failed: %d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), "sk-live-secret") || strings.Contains(rec.Body.String(), "SECRET_TOKEN") {
		t.Fatalf("handoff response leaked secret or blocked env key: %s", rec.Body.String())
	}

	// 5. AIOps bots & triage policy/whitelist/cooldown enforcement.
	rt.triageExec = func(_ context.Context, argv []string) (string, error) {
		return "mock-output for " + strings.Join(argv, " "), nil
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/bots", map[string]any{
		"bot": aiops.AIOpsBotConfig{
			ID:              "bot-1",
			Name:            "Memory Watch",
			Enabled:         true,
			TriggerKind:     aiops.TriggerAlert,
			OutboundChannel: aiops.ChannelSlack,
			MaxToolRounds:   99,
			MaxDurationSec:  999,
		},
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /v1/aiops/bots expected 201, got %d: %s", rec.Code, rec.Body.String())
	}
	var botResp struct {
		Bot aiops.AIOpsBotConfig `json:"bot"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &botResp); err != nil {
		t.Fatal(err)
	}
	if botResp.Bot.AutoTriggerEnabled || botResp.Bot.TriageCooldownSec != 1800 || botResp.Bot.DailyBudget != 10 || botResp.Bot.MaxToolRounds != 8 || botResp.Bot.MaxDurationSec != 90 {
		t.Fatalf("unexpected normalized bot defaults/caps: %+v", botResp.Bot)
	}

	// Local NodeSelfPolicy defaults AllowReadOnlyTriageAgent == false -> 403 unconditionally
	// for "local", "LOCAL", and spoofed remote node IDs because triage executes locally!
	for _, spoofID := range []string{"local", "LOCAL", "remote-spoof"} {
		rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
			NodeID:                   spoofID,
			MetricKind:               "memory",
			Commands:                 []string{"free -h"},
			AllowReadOnlyTriageAgent: true,
		})
		if rec.Code != http.StatusForbidden {
			t.Fatalf("expected 403 for nodeId=%q when local NodeSelfPolicy.AllowReadOnlyTriageAgent is false, got %d", spoofID, rec.Code)
		}
	}

	// Enable local NodeSelfPolicy.AllowReadOnlyTriageAgent.
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowReadOnlyTriageAgent: true}); err != nil {
		t.Fatal(err)
	}

	// Unknown botId -> 404 fail-closed.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		BotID:                    "bot-does-not-exist",
		NodeID:                   "local",
		MetricKind:               "memory",
		AllowReadOnlyTriageAgent: true,
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown botId, got %d: %s", rec.Code, rec.Body.String())
	}

	// Disabled bot with autoTriggerEnabled: true MUST still return 403 on auto-trigger.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/bots", map[string]any{
		"bot": aiops.AIOpsBotConfig{
			ID:                 "bot-disabled",
			Name:               "Disabled Bot",
			Enabled:            false,
			AutoTriggerEnabled: true,
			TriggerKind:        aiops.TriggerAlert,
			OutboundChannel:    aiops.ChannelGeneric,
		},
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("save disabled bot failed: %d", rec.Code)
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		BotID:                    "bot-disabled",
		NodeID:                   "local",
		MetricKind:               "memory",
		Manual:                   false,
		AllowReadOnlyTriageAgent: true,
	})
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for disabled bot auto-trigger, got %d: %s", rec.Code, rec.Body.String())
	}

	// Request with allowReadOnlyTriageAgent:false still rejected 403.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		NodeID:                   "local",
		MetricKind:               "memory",
		AllowReadOnlyTriageAgent: false,
	})
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 when request allowReadOnlyTriageAgent is false, got %d", rec.Code)
	}

	// Dangerous command rejected 403 BEFORE consuming cooldown.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		NodeID:                   "local",
		MetricKind:               "memory",
		IncidentID:               "inc-1",
		Commands:                 []string{"systemctl restart nginx"},
		AllowReadOnlyTriageAgent: true,
	})
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for write command, got %d: %s", rec.Code, rec.Body.String())
	}

	// Valid read-only triage runs (deduplicated: false), second call within 30m returns deduplicated: true.
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		NodeID:                   "local",
		MetricKind:               "memory",
		IncidentID:               "inc-1",
		Commands:                 []string{"free -h", "ps aux"},
		AllowReadOnlyTriageAgent: true,
	})
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"deduplicated":false`) {
		t.Fatalf("expected first triage 200 deduplicated=false, got %d: %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodPost, "/v1/aiops/triage", aiops.TriageRequest{
		NodeID:                   "local",
		MetricKind:               "memory",
		IncidentID:               "inc-1",
		Commands:                 []string{"free -h"},
		AllowReadOnlyTriageAgent: true,
	})
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"deduplicated":true`) {
		t.Fatalf("expected second triage 200 deduplicated=true, got %d: %s", rec.Code, rec.Body.String())
	}

	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodGet, "/v1/aiops/bots?nodeId=local", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "bot-1") || !strings.Contains(rec.Body.String(), "inc-1") {
		t.Fatalf("GET /v1/aiops/bots?nodeId=local failed: %d %s", rec.Code, rec.Body.String())
	}
	rec = doControlJSON(t, handler, "m4-ctrl-secret", http.MethodGet, "/v1/runs?status=cancelled&runId=run-ctrl-1", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "run-ctrl-1") {
		t.Fatalf("GET /v1/runs filtered failed: %d %s", rec.Code, rec.Body.String())
	}
}
