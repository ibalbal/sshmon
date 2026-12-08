package netd

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

func TestResumeControlDefaultsAndSessionPoliciesHTTP(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.StateDir = t.TempDir()
	t.Cleanup(d.closeAgentBroker)
	h := d.ControlHandler()

	// Wrong methods return 405 Method Not Allowed.
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodDelete, "/v1/agent/autonomy/defaults"},
		{http.MethodPost, "/v1/agent/autonomy/sessions/sess-1"},
		{http.MethodDelete, "/v1/agent/resume/tasks"},
		{http.MethodGet, "/v1/agent/resume/tasks/rsm-1/trigger"},
	} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(tc.method, tc.path, nil))
		if rec.Code != http.StatusMethodNotAllowed {
			t.Fatalf("%s %s: expected 405, got %d (%s)", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}

	// GET defaults returns locked user defaults (balanced + same_engine_resume).
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/agent/autonomy/defaults", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET defaults: %d (%s)", rec.Code, rec.Body.String())
	}
	var def agent.GlobalAutonomyDefaults
	if err := json.Unmarshal(rec.Body.Bytes(), &def); err != nil {
		t.Fatalf("decode defaults: %v", err)
	}
	if def.ApprovalMode != agent.ApprovalModeBalanced || def.QuotaStrategy != agent.QuotaStrategySameEngineResume {
		t.Fatalf("expected balanced + same_engine_resume, got %+v", def)
	}

	// PUT invalid preset ("yolo") rejected fail-closed with 400.
	bad := httptest.NewRecorder()
	h.ServeHTTP(bad, httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/defaults", strings.NewReader(`{"approvalMode":"yolo"}`)))
	if bad.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for approvalMode=yolo, got %d (%s)", bad.Code, bad.Body.String())
	}

	// PUT valid defaults with explicit 0 maxAutoRetries clamped to 1.
	putBody := `{"approvalMode":"autonomous","quotaStrategy":"failover_chain","defaultEngine":"codex","fallbackOrder":["codex","gemini","claude"],"maxAutoRetries":0,"fallbackBackoffSec":999999}`
	putRec := httptest.NewRecorder()
	h.ServeHTTP(putRec, httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/defaults", strings.NewReader(putBody)))
	if putRec.Code != http.StatusOK {
		t.Fatalf("PUT defaults: %d (%s)", putRec.Code, putRec.Body.String())
	}
	var updated agent.GlobalAutonomyDefaults
	if err := json.Unmarshal(putRec.Body.Bytes(), &updated); err != nil {
		t.Fatalf("decode updated defaults: %v", err)
	}
	if updated.ApprovalMode != agent.ApprovalModeAutonomous || updated.MaxAutoRetries != 1 || updated.FallbackBackoffSec != 86400 {
		t.Fatalf("unexpected updated defaults: %+v", updated)
	}

	// GET session policy before override: override omitted, inherits global defaults.
	sGet := httptest.NewRecorder()
	h.ServeHTTP(sGet, httptest.NewRequest(http.MethodGet, "/v1/agent/autonomy/sessions/sess-alpha", nil))
	if sGet.Code != http.StatusOK {
		t.Fatalf("GET session policy: %d (%s)", sGet.Code, sGet.Body.String())
	}
	var sResp autonomySessionPolicyResponse
	if err := json.Unmarshal(sGet.Body.Bytes(), &sResp); err != nil {
		t.Fatalf("decode session policy: %v", err)
	}
	if sResp.Override != nil || !sResp.Effective.InheritsApproval || sResp.Effective.ApprovalMode != agent.ApprovalModeAutonomous {
		t.Fatalf("unexpected inherited session response: %+v", sResp)
	}

	// PUT session policy with mismatched body sessionId rejected with 400.
	mismatch := httptest.NewRecorder()
	h.ServeHTTP(mismatch, httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/sessions/sess-alpha", strings.NewReader(`{"sessionId":"sess-other","approvalMode":"strict"}`)))
	if mismatch.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on mismatched sessionId, got %d", mismatch.Code)
	}

	// Path traversal / encoded slash rejected with 400.
	for _, rawPath := range []string{
		"/v1/agent/autonomy/sessions/..%2Fsecret",
		"/v1/agent/autonomy/sessions/foo%2Fbar",
		"/v1/agent/autonomy/sessions/foo%5Cbar",
		"/v1/agent/autonomy/sessions/bad%00id",
	} {
		tRec := httptest.NewRecorder()
		h.ServeHTTP(tRec, httptest.NewRequest(http.MethodGet, rawPath, nil))
		if tRec.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for unsafe path %q, got %d", rawPath, tRec.Code)
		}
	}

	// PUT valid session override -> returns both override and effective policy.
	sPut := httptest.NewRecorder()
	h.ServeHTTP(sPut, httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/sessions/sess-alpha", strings.NewReader(`{"approvalMode":"strict","quotaStrategy":"manual"}`)))
	if sPut.Code != http.StatusOK {
		t.Fatalf("PUT session policy: %d (%s)", sPut.Code, sPut.Body.String())
	}
	var sPutResp autonomySessionPolicyResponse
	if err := json.Unmarshal(sPut.Body.Bytes(), &sPutResp); err != nil {
		t.Fatalf("decode sPutResp: %v", err)
	}
	if sPutResp.Override == nil || sPutResp.Effective.ApprovalMode != agent.ApprovalModeStrict ||
		sPutResp.Effective.QuotaStrategy != agent.QuotaStrategyManual || sPutResp.Effective.InheritsApproval {
		t.Fatalf("unexpected PUT session response: %+v", sPutResp)
	}

	// DELETE clears override and restores inherited global defaults.
	sDel := httptest.NewRecorder()
	h.ServeHTTP(sDel, httptest.NewRequest(http.MethodDelete, "/v1/agent/autonomy/sessions/sess-alpha", nil))
	if sDel.Code != http.StatusOK {
		t.Fatalf("DELETE session policy: %d (%s)", sDel.Code, sDel.Body.String())
	}
	var sDelResp autonomySessionDeleteResponse
	if err := json.Unmarshal(sDel.Body.Bytes(), &sDelResp); err != nil {
		t.Fatalf("decode sDelResp: %v", err)
	}
	if !sDelResp.Deleted || !sDelResp.Effective.InheritsApproval || sDelResp.Effective.ApprovalMode != agent.ApprovalModeAutonomous {
		t.Fatalf("unexpected DELETE session response: %+v", sDelResp)
	}
}

func TestResumeControlTasksLifecycleAndBrokerEventsHTTP(t *testing.T) {
	stateDir := t.TempDir()
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.StateDir = stateDir
	t.Cleanup(d.closeAgentBroker)

	now := time.UnixMilli(1_765_000_000_000)
	if _, err := d.setResumeSchedulerForTest(agent.ResumeSchedulerConfig{
		DisableTicker: true,
		NowFunc:       func() time.Time { return now },
		JitterFunc:    func(string) int64 { return 15_000 },
	}); err != nil {
		t.Fatalf("setResumeSchedulerForTest: %v", err)
	}
	if _, err := d.ensureAgentBroker(); err != nil {
		t.Fatalf("ensureAgentBroker: %v", err)
	}
	h := d.ControlHandler()

	// POST /v1/agent/resume/tasks queues same-engine resume task by default.
	createBody := `{"sessionId":"sess-1","nodeId":"mac-1","engine":"claude","taskGoal":"Fix auth leak sk-proj-1234567890abcdef1234","currentStep":"run go test","workspaceDir":"/Users/dev/repo","reason":"five_hour_limit","resetAtUnixMs":1765001800000}`
	cRec := httptest.NewRecorder()
	h.ServeHTTP(cRec, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks", strings.NewReader(createBody)))
	if cRec.Code != http.StatusCreated {
		t.Fatalf("POST task: expected 201, got %d (%s)", cRec.Code, cRec.Body.String())
	}
	var created resumeTaskActionResponse
	if err := json.Unmarshal(cRec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode created: %v", err)
	}
	if created.Dispatched || created.Task.Status != agent.ResumeStatusQueued || created.Task.ResumeAtUnixMs != 1_765_001_815_000 {
		t.Fatalf("unexpected created task: %+v", created)
	}

	// GET filtered task list.
	lRec := httptest.NewRecorder()
	h.ServeHTTP(lRec, httptest.NewRequest(http.MethodGet, "/v1/agent/resume/tasks?sessionId=sess-1&status=queued&activeOnly=true", nil))
	if lRec.Code != http.StatusOK {
		t.Fatalf("GET tasks: %d (%s)", lRec.Code, lRec.Body.String())
	}
	var listed resumeTasksListResponse
	if err := json.Unmarshal(lRec.Body.Bytes(), &listed); err != nil {
		t.Fatalf("decode listed: %v", err)
	}
	if len(listed.Tasks) != 1 || listed.Tasks[0].ID != created.Task.ID {
		t.Fatalf("unexpected task list: %+v", listed.Tasks)
	}

	// POST /trigger immediately dispatches and publishes broker turn.working event (with secret redacted!).
	trRec := httptest.NewRecorder()
	h.ServeHTTP(trRec, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks/"+created.Task.ID+"/trigger", nil))
	if trRec.Code != http.StatusOK {
		t.Fatalf("POST trigger: %d (%s)", trRec.Code, trRec.Body.String())
	}
	var triggered resumeTaskActionResponse
	if err := json.Unmarshal(trRec.Body.Bytes(), &triggered); err != nil {
		t.Fatalf("decode triggered: %v", err)
	}
	if !triggered.Dispatched || triggered.DispatchEvent == nil || triggered.Task.Status != agent.ResumeStatusDispatched {
		t.Fatalf("unexpected trigger response: %+v", triggered)
	}

	// POST /switch-engine switches dispatched task to codex.
	swRec := httptest.NewRecorder()
	h.ServeHTTP(swRec, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks/"+created.Task.ID+"/switch-engine", strings.NewReader(`{"targetEngine":"codex"}`)))
	if swRec.Code != http.StatusOK {
		t.Fatalf("POST switch-engine: %d (%s)", swRec.Code, swRec.Body.String())
	}
	var switched resumeTaskActionResponse
	if err := json.Unmarshal(swRec.Body.Bytes(), &switched); err != nil {
		t.Fatalf("decode switched: %v", err)
	}
	if switched.Task.Engine != "codex" || switched.Task.FailoverFromEngine != "claude" {
		t.Fatalf("unexpected switch-engine task: %+v", switched.Task)
	}

	// POST /complete records summary & emits broker turn.completed event.
	compBody := `{"changedFiles":["mesh/netd/resume_control.go"],"testsPassed":true,"summary":"Verified all handlers"}`
	cpRec := httptest.NewRecorder()
	h.ServeHTTP(cpRec, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks/"+created.Task.ID+"/complete", strings.NewReader(compBody)))
	if cpRec.Code != http.StatusOK {
		t.Fatalf("POST complete: %d (%s)", cpRec.Code, cpRec.Body.String())
	}

	// POST /cancel on already completed task -> 409 Conflict.
	canConflict := httptest.NewRecorder()
	h.ServeHTTP(canConflict, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks/"+created.Task.ID+"/cancel", nil))
	if canConflict.Code != http.StatusConflict {
		t.Fatalf("expected 409 cancelling completed task, got %d", canConflict.Code)
	}

	// Unknown task -> 404 Not Found.
	nfRec := httptest.NewRecorder()
	h.ServeHTTP(nfRec, httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks/rsm-missing/cancel", nil))
	if nfRec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown task, got %d", nfRec.Code)
	}

	// Verify structured broker events landed on GET /v1/agent/events with API key redacted.
	evRec := httptest.NewRecorder()
	h.ServeHTTP(evRec, httptest.NewRequest(http.MethodGet, "/v1/agent/events?limit=20", nil))
	if evRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/events: %d (%s)", evRec.Code, evRec.Body.String())
	}
	if strings.Contains(evRec.Body.String(), "sk-proj-1234567890abcdef1234") {
		t.Fatalf("broker event leaked raw secret key: %s", evRec.Body.String())
	}
	var evResp agentEventsResponse
	if err := json.Unmarshal(evRec.Body.Bytes(), &evResp); err != nil {
		t.Fatalf("decode events: %v", err)
	}
	var sawWorking, sawCompleted bool
	for _, ev := range evResp.Events {
		if ev.Kind == proto.EventTurnWorking && strings.Contains(ev.SummaryRedacted, "[resume.dispatched") {
			sawWorking = true
		}
		if ev.Kind == proto.EventTurnCompleted && strings.Contains(ev.SummaryRedacted, "[resume.completed") {
			sawCompleted = true
		}
	}
	if !sawWorking || !sawCompleted {
		t.Fatalf("expected dispatch + completion broker events, got %+v", evResp.Events)
	}

	// Fresh daemon reading same StateDir recovers persisted completed task.
	d2 := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d2.cfg.StateDir = stateDir
	t.Cleanup(d2.closeAgentBroker)
	rRec := httptest.NewRecorder()
	d2.ControlHandler().ServeHTTP(rRec, httptest.NewRequest(http.MethodGet, "/v1/agent/resume/tasks", nil))
	if rRec.Code != http.StatusOK {
		t.Fatalf("GET tasks after reload: %d", rRec.Code)
	}
	var reloaded resumeTasksListResponse
	if err := json.Unmarshal(rRec.Body.Bytes(), &reloaded); err != nil {
		t.Fatalf("decode reloaded tasks: %v", err)
	}
	if len(reloaded.Tasks) != 1 || reloaded.Tasks[0].Status != agent.ResumeStatusCompleted {
		t.Fatalf("unexpected reloaded tasks: %+v", reloaded.Tasks)
	}
}

func TestResumeControlBodyCapAndControlTokenAuth(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.controlRequireToken = true
	d.controlToken = "secret-control-token-for-test"
	t.Cleanup(d.closeAgentBroker)
	h := d.controlTokenMiddleware(d.ControlHandler())

	// Missing control token -> 401.
	unauth := httptest.NewRecorder()
	h.ServeHTTP(unauth, httptest.NewRequest(http.MethodGet, "/v1/agent/autonomy/defaults", nil))
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without control token, got %d", unauth.Code)
	}

	// Oversized JSON body (> 64 KiB) -> 413 Request Entity Too Large.
	big := bytes.Repeat([]byte("x"), maxResumeControlBodyBytes+256)
	payload := append([]byte(`{"sessionId":"s1","engine":"claude","taskGoal":"`), big...)
	payload = append(payload, []byte(`"}`)...)
	req := httptest.NewRequest(http.MethodPost, "/v1/agent/resume/tasks", bytes.NewReader(payload))
	req.Header.Set(controlTokenHeader, d.controlToken)
	bigRec := httptest.NewRecorder()
	h.ServeHTTP(bigRec, req)
	if bigRec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >64 KiB body, got %d (%s)", bigRec.Code, bigRec.Body.String())
	}

	// Trailing JSON garbage -> 400.
	trailReq := httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/defaults", strings.NewReader(`{"approvalMode":"balanced"}{"extra":1}`))
	trailReq.Header.Set(controlTokenHeader, d.controlToken)
	trailRec := httptest.NewRecorder()
	h.ServeHTTP(trailRec, trailReq)
	if trailRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for trailing JSON, got %d", trailRec.Code)
	}
}

func TestResumeControlFiveEngineMappingAndHTTP(t *testing.T) {
	wantKinds := map[string]proto.AgentKind{
		"claude":   proto.AgentKindClaude,
		"codex":    proto.AgentKindCodex,
		"gemini":   proto.AgentKindGemini,
		"agy":      proto.AgentKindAgy,
		"opencode": proto.AgentKindOpenCode,
		"other":    proto.AgentKindOther,
	}
	for eng, want := range wantKinds {
		if got := engineToAgentKind(eng); got != want {
			t.Errorf("engineToAgentKind(%q) = %q, want %q", eng, got, want)
		}
	}

	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.cfg.StateDir = t.TempDir()
	t.Cleanup(d.closeAgentBroker)
	h := d.ControlHandler()

	body := `{"approvalMode":"balanced","quotaStrategy":"failover_chain","defaultEngine":"agy","fallbackOrder":["agy","opencode","claude","codex","gemini"]}`
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPut, "/v1/agent/autonomy/defaults", strings.NewReader(body)))
	if rec.Code != http.StatusOK {
		t.Fatalf("PUT 5-engine defaults failed: %d (%s)", rec.Code, rec.Body.String())
	}
	var saved agent.GlobalAutonomyDefaults
	if err := json.Unmarshal(rec.Body.Bytes(), &saved); err != nil {
		t.Fatal(err)
	}
	if saved.DefaultEngine != agent.EngineAgy || strings.Join(saved.FallbackOrder, ",") != "agy,opencode,claude,codex,gemini" {
		t.Fatalf("unexpected saved 5-engine defaults: %+v", saved)
	}
}
