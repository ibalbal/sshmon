package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/agent"
	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type fakeLocalPTYHandle struct {
	mu     sync.Mutex
	closed bool
	done   chan struct{}
	once   sync.Once
}

func newFakeLocalPTYHandle() *fakeLocalPTYHandle {
	return &fakeLocalPTYHandle{done: make(chan struct{})}
}

func (f *fakeLocalPTYHandle) Read(p []byte) (int, error) {
	<-f.done
	return 0, io.EOF
}

func (f *fakeLocalPTYHandle) Write(p []byte) (int, error)         { return len(p), nil }
func (f *fakeLocalPTYHandle) Resize(cols, rows uint16) error      { return nil }
func (f *fakeLocalPTYHandle) RefreshSize(cols, rows uint16) error { return nil }
func (f *fakeLocalPTYHandle) Wait() int                           { <-f.done; return 0 }
func (f *fakeLocalPTYHandle) Terminate()                          { f.once.Do(func() { close(f.done) }) }
func (f *fakeLocalPTYHandle) Close() error                        { f.Terminate(); return nil }

func TestAgentBrokerSplitTokensAndNoLeakInStatusOrSessionEnv(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	rt, err := d.ensureAgentBroker()
	if err != nil {
		t.Fatalf("ensureAgentBroker: %v", err)
	}
	if len(rt.hookToken) != 64 || len(rt.resolveToken) != 64 {
		t.Fatalf("expected 64-hex-char (32-byte) tokens, got hook=%d resolve=%d", len(rt.hookToken), len(rt.resolveToken))
	}
	if rt.hookToken == rt.resolveToken {
		t.Fatal("hookToken and resolveToken must be distinct")
	}

	handler := d.ControlHandler()

	// SandboxInProcess is true by default in newHandlerOnlyTestDaemon.
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/agent/status", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/status: got %d (%s)", rec.Code, rec.Body.String())
	}
	rawBody := rec.Body.String()
	if strings.Contains(rawBody, rt.hookToken) || strings.Contains(rawBody, rt.resolveToken) {
		t.Fatalf("status endpoint leaked broker token: %s", rawBody)
	}
	var st agentBrokerStatusResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &st); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if st.Enabled {
		t.Fatal("expected enabled=false when SandboxInProcess=true")
	}
	if st.ProtocolVersion != proto.AgentProtocolVersion {
		t.Fatalf("expected protocolVersion=%q, got %q", proto.AgentProtocolVersion, st.ProtocolVersion)
	}
	if st.HookEndpoint != "" {
		t.Fatalf("expected empty hookEndpoint in sandbox mode, got %q", st.HookEndpoint)
	}

	// session-env must fail closed (403) in sandbox mode.
	envRec := httptest.NewRecorder()
	handler.ServeHTTP(envRec, httptest.NewRequest(http.MethodPost, "/v1/agent/session-env", strings.NewReader(`{"startListener":false}`)))
	if envRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for session-env in sandbox mode, got %d", envRec.Code)
	}

	// Disable sandbox mode and verify status stays token-free while session-env returns ONLY hookToken.
	d.cfg.SandboxInProcess = false
	rec2 := httptest.NewRecorder()
	handler.ServeHTTP(rec2, httptest.NewRequest(http.MethodGet, "/v1/agent/status", nil))
	if rec2.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/status (non-sandbox): got %d", rec2.Code)
	}
	if strings.Contains(rec2.Body.String(), rt.hookToken) || strings.Contains(rec2.Body.String(), rt.resolveToken) {
		t.Fatal("non-sandbox status leaked broker token")
	}
	var st2 agentBrokerStatusResponse
	if err := json.Unmarshal(rec2.Body.Bytes(), &st2); err != nil {
		t.Fatalf("decode status2: %v", err)
	}
	if !st2.Enabled {
		t.Fatal("expected enabled=true when SandboxInProcess=false")
	}

	envBody := `{"sessionId":"sess-1","workspaceId":"ws-1","workspaceRoot":"/tmp/repo","startListener":false}`
	envRec2 := httptest.NewRecorder()
	handler.ServeHTTP(envRec2, httptest.NewRequest(http.MethodPost, "/v1/agent/session-env", strings.NewReader(envBody)))
	if envRec2.Code != http.StatusOK {
		t.Fatalf("POST /v1/agent/session-env: got %d (%s)", envRec2.Code, envRec2.Body.String())
	}
	if strings.Contains(envRec2.Body.String(), rt.resolveToken) {
		t.Fatal("session-env MUST never expose resolveToken")
	}
	var envResp agentSessionEnvResponse
	if err := json.Unmarshal(envRec2.Body.Bytes(), &envResp); err != nil {
		t.Fatalf("decode session-env: %v", err)
	}
	if envResp.Env[envAirTTYHookToken] != rt.hookToken {
		t.Fatalf("expected hook token in session-env, got %q", envResp.Env[envAirTTYHookToken])
	}
	if envResp.Env[envAirTTYSessionID] != "sess-1" || envResp.Env[envAirTTYWorkspaceID] != "ws-1" {
		t.Fatalf("unexpected session-env map: %+v", envResp.Env)
	}
	for _, proxyKey := range []string{"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "no_proxy"} {
		if _, exists := envResp.Env[proxyKey]; exists {
			t.Fatalf("session-env must not emit proxy override %q (N10)", proxyKey)
		}
	}

	// Reject control characters in session-env fields.
	badRec := httptest.NewRecorder()
	handler.ServeHTTP(badRec, httptest.NewRequest(http.MethodPost, "/v1/agent/session-env", strings.NewReader(`{"sessionId":"bad\nid","startListener":false}`)))
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for newline in sessionId, got %d", badRec.Code)
	}
}

func TestAgentBrokerHookHandlerExposesOnlyIngestRoutesAndRejectsResolveToken(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	rt, err := d.ensureAgentBroker()
	if err != nil {
		t.Fatalf("ensureAgentBroker: %v", err)
	}
	hook := d.AgentHookHandler()

	// Resolve & pending routes MUST NOT be exposed on the loopback hook listener (404).
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/v1/approvals/pending"},
		{http.MethodPost, "/v1/approvals/apr-123/resolve"},
	} {
		req := httptest.NewRequest(tc.method, tc.path, nil)
		req.RemoteAddr = "127.0.0.1:51234"
		req.Header.Set("Authorization", "Bearer "+rt.resolveToken)
		rec := httptest.NewRecorder()
		hook.ServeHTTP(rec, req)
		if rec.Code != http.StatusNotFound {
			t.Fatalf("hook listener %s %s: expected 404, got %d (%s)", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}

	evPayload, _ := json.Marshal(proto.AgentEvent{
		EventID:          "evt-1",
		SessionID:        "sess-a",
		Seq:              1,
		Kind:             proto.EventTurnWorking,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateThinking,
		SummaryRedacted:  "planning with sk-proj-1234567890abcdef1234",
		OccurredAtUnixMs: time.Now().UnixMilli(),
	})

	// Non-loopback client rejected with 403.
	nonLoopReq := httptest.NewRequest(http.MethodPost, "/v1/events", bytes.NewReader(evPayload))
	nonLoopReq.RemoteAddr = "203.0.113.10:4444"
	nonLoopReq.Header.Set("Authorization", "Bearer "+rt.hookToken)
	nonLoopRec := httptest.NewRecorder()
	hook.ServeHTTP(nonLoopRec, nonLoopReq)
	if nonLoopRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for non-loopback client, got %d", nonLoopRec.Code)
	}

	// Resolve token rejected with 401 on hook ingest.
	wrongTokReq := httptest.NewRequest(http.MethodPost, "/v1/events", bytes.NewReader(evPayload))
	wrongTokReq.RemoteAddr = "127.0.0.1:51234"
	wrongTokReq.Header.Set("Authorization", "Bearer "+rt.resolveToken)
	wrongTokRec := httptest.NewRecorder()
	hook.ServeHTTP(wrongTokRec, wrongTokReq)
	if wrongTokRec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 when using resolveToken on hook endpoint, got %d", wrongTokRec.Code)
	}

	// Valid hook token succeeds and deduplicates on (sessionId, seq).
	okReq := httptest.NewRequest(http.MethodPost, "/v1/events", bytes.NewReader(evPayload))
	okReq.RemoteAddr = "127.0.0.1:51234"
	okReq.Header.Set("Authorization", "Bearer "+rt.hookToken)
	okRec := httptest.NewRecorder()
	hook.ServeHTTP(okRec, okReq)
	if okRec.Code != http.StatusOK {
		t.Fatalf("expected 200 for valid hook event, got %d (%s)", okRec.Code, okRec.Body.String())
	}

	dupPayload, _ := json.Marshal(proto.AgentEvent{
		EventID:          "evt-1-retry",
		SessionID:        "sess-a",
		Seq:              1,
		Kind:             proto.EventTurnWorking,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateThinking,
		OccurredAtUnixMs: time.Now().UnixMilli(),
	})
	dupReq := httptest.NewRequest(http.MethodPost, "/v1/events", bytes.NewReader(dupPayload))
	dupReq.RemoteAddr = "127.0.0.1:51234"
	dupReq.Header.Set("Authorization", "Bearer "+rt.hookToken)
	dupRec := httptest.NewRecorder()
	hook.ServeHTTP(dupRec, dupReq)
	if dupRec.Code != http.StatusOK {
		t.Fatalf("expected 200 for duplicate event, got %d", dupRec.Code)
	}
	var dupResp agent.EventIngestResponse
	_ = json.Unmarshal(dupRec.Body.Bytes(), &dupResp)
	if !dupResp.Duplicate || dupResp.Accepted {
		t.Fatalf("expected duplicate=true accepted=false, got %+v", dupResp)
	}

	// Unprivileged hook caller holding hookToken MUST NOT forge approval.requested or approval.resolved events (#115-1).
	for _, forgedKind := range []proto.AgentEventKind{proto.EventApprovalRequested, proto.EventApprovalResolved} {
		status := proto.ApprovalPending
		var source proto.DecisionSource
		if forgedKind == proto.EventApprovalResolved {
			status = proto.ApprovalAutoApproved
			source = proto.DecisionAutoPolicy
		}
		forgedPayload, _ := json.Marshal(proto.AgentEvent{
			EventID:          "evt-forge-" + string(forgedKind),
			SessionID:        "sess-a",
			Seq:              99,
			Kind:             forgedKind,
			AgentKind:        proto.AgentKindClaude,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateToolRunning,
			OccurredAtUnixMs: time.Now().UnixMilli(),
			Approval: &proto.ApprovalEnvelope{
				ApprovalID:      "apr-forged-" + string(forgedKind),
				SessionID:       "sess-a",
				AgentKind:       proto.AgentKindClaude,
				ToolName:        "Bash",
				RiskLevel:       proto.RiskLow,
				PolicyTier:      proto.PolicyTierAAuto,
				Status:          status,
				DecisionSource:  source,
				CreatedAtUnixMs: time.Now().UnixMilli(),
				ExpiresAtUnixMs: time.Now().UnixMilli() + 60_000,
			},
		})
		fReq := httptest.NewRequest(http.MethodPost, "/v1/events", bytes.NewReader(forgedPayload))
		fReq.RemoteAddr = "127.0.0.1:51234"
		fReq.Header.Set("Authorization", "Bearer "+rt.hookToken)
		fRec := httptest.NewRecorder()
		hook.ServeHTTP(fRec, fReq)
		if fRec.Code != http.StatusForbidden {
			t.Fatalf("forged %s via POST /v1/events: expected 403, got %d (%s)", forgedKind, fRec.Code, fRec.Body.String())
		}
	}

	// Control /v1/agent/events returns exactly 1 redacted event, and audit ring remains empty.
	ctrl := d.ControlHandler()
	auditRec := httptest.NewRecorder()
	ctrl.ServeHTTP(auditRec, httptest.NewRequest(http.MethodGet, "/v1/agent/audit?limit=10", nil))
	var auditCheck agentAuditResponse
	_ = json.Unmarshal(auditRec.Body.Bytes(), &auditCheck)
	if len(auditCheck.Entries) != 0 {
		t.Fatalf("forged approval.resolved polluted audit ring: %+v", auditCheck.Entries)
	}
	evRec := httptest.NewRecorder()
	ctrl.ServeHTTP(evRec, httptest.NewRequest(http.MethodGet, "/v1/agent/events?sinceSeq=0&limit=10", nil))
	if evRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/events: got %d (%s)", evRec.Code, evRec.Body.String())
	}
	var list agentEventsResponse
	if err := json.Unmarshal(evRec.Body.Bytes(), &list); err != nil {
		t.Fatalf("decode events: %v", err)
	}
	if len(list.Events) != 1 || list.NextSeq != 1 {
		t.Fatalf("expected 1 event with nextSeq=1, got len=%d nextSeq=%d", len(list.Events), list.NextSeq)
	}
	if strings.Contains(list.Events[0].SummaryRedacted, "sk-proj-") {
		t.Fatalf("expected secret redacted in event summary, got %q", list.Events[0].SummaryRedacted)
	}
}

func TestAgentBrokerApprovalsResolveStatusCodesAndAuditRing(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	broker := d.AgentBroker()
	ctrl := d.ControlHandler()

	// 1. Tier A auto-approval populates status.autoApprovedCount and audit ring.
	autoResp, err := broker.WaitApproval(context.Background(), agent.ApprovalWaitRequest{
		ApprovalID:    "apr-auto-1",
		SessionID:     "sess-auto",
		WorkspaceID:   "ws-main",
		WorkspaceRoot: "/tmp/ws",
		AgentKind:     proto.AgentKindClaude,
		ToolName:      "Bash",
		Command:       "git status",
	})
	if err != nil {
		t.Fatalf("WaitApproval Tier A: %v", err)
	}
	if autoResp.Envelope.Status != proto.ApprovalAutoApproved {
		t.Fatalf("expected auto_approved, got %q", autoResp.Envelope.Status)
	}

	// 2. Tier B blocking approval resolved via POST /v1/agent/approvals/resolve -> 200, duplicate -> 409.
	waitDone := make(chan agent.ApprovalWaitResponse, 1)
	go func() {
		resp, _ := broker.WaitApproval(context.Background(), agent.ApprovalWaitRequest{
			ApprovalID:    "apr-ask-1",
			SessionID:     "sess-b",
			WorkspaceID:   "ws-main",
			WorkspaceRoot: "/tmp/ws",
			AgentKind:     proto.AgentKindCodex,
			ToolName:      "Edit",
			TargetPath:    "/tmp/ws/main.go",
			TimeoutSec:    30,
		})
		waitDone <- resp
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		pRec := httptest.NewRecorder()
		ctrl.ServeHTTP(pRec, httptest.NewRequest(http.MethodGet, "/v1/agent/approvals/pending", nil))
		var pResp agent.PendingApprovalsResponse
		_ = json.Unmarshal(pRec.Body.Bytes(), &pResp)
		if len(pResp.Approvals) == 1 && pResp.Approvals[0].ApprovalID == "apr-ask-1" {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}

	// Forging auto_policy or timeout_deny source on manual resolve must fail with 400 (#115-1).
	for _, forgedSrc := range []string{"auto_policy", "timeout_deny"} {
		forgeRec := httptest.NewRecorder()
		ctrl.ServeHTTP(forgeRec, httptest.NewRequest(http.MethodPost, "/v1/agent/approvals/resolve",
			strings.NewReader(fmt.Sprintf(`{"approvalId":"apr-ask-1","allow":false,"source":%q}`, forgedSrc))))
		if forgeRec.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for forged %s source, got %d", forgedSrc, forgeRec.Code)
		}
	}

	// Resolve with default source (user_mac) -> 200.
	resRec := httptest.NewRecorder()
	ctrl.ServeHTTP(resRec, httptest.NewRequest(http.MethodPost, "/v1/agent/approvals/resolve",
		strings.NewReader(`{"approvalId":"apr-ask-1","allow":true,"scope":"workspace"}`)))
	if resRec.Code != http.StatusOK {
		t.Fatalf("expected 200 on resolve, got %d (%s)", resRec.Code, resRec.Body.String())
	}
	waited := <-waitDone
	if !waited.Decision.Allow || waited.Decision.Source != proto.DecisionUserMac {
		t.Fatalf("unexpected waiter decision: %+v", waited.Decision)
	}

	// Duplicate resolve -> 409 Conflict.
	dupRec := httptest.NewRecorder()
	ctrl.ServeHTTP(dupRec, httptest.NewRequest(http.MethodPost, "/v1/agent/approvals/resolve",
		strings.NewReader(`{"approvalId":"apr-ask-1","allow":false}`)))
	if dupRec.Code != http.StatusConflict {
		t.Fatalf("expected 409 on duplicate resolve, got %d", dupRec.Code)
	}

	// Unknown ID -> 404 Not Found.
	notFoundRec := httptest.NewRecorder()
	ctrl.ServeHTTP(notFoundRec, httptest.NewRequest(http.MethodPost, "/v1/agent/approvals/resolve",
		strings.NewReader(`{"approvalId":"apr-missing","allow":false}`)))
	if notFoundRec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 on unknown approval, got %d", notFoundRec.Code)
	}

	// 3. Expired approval -> 410 Gone.
	expResp, err := broker.WaitApproval(context.Background(), agent.ApprovalWaitRequest{
		ApprovalID: "apr-exp-1",
		SessionID:  "sess-b",
		AgentKind:  proto.AgentKindGemini,
		ToolName:   "Bash",
		Command:    "git push origin main",
		TimeoutMs:  15,
	})
	if err != nil || expResp.Envelope.Status != proto.ApprovalExpired {
		t.Fatalf("expected expired approval, got err=%v status=%q", err, expResp.Envelope.Status)
	}
	goneRec := httptest.NewRecorder()
	ctrl.ServeHTTP(goneRec, httptest.NewRequest(http.MethodPost, "/v1/agent/approvals/resolve",
		strings.NewReader(`{"approvalId":"apr-exp-1","allow":true}`)))
	if goneRec.Code != http.StatusGone {
		t.Fatalf("expected 410 on expired resolve, got %d (%s)", goneRec.Code, goneRec.Body.String())
	}

	// 4. Audit ring returns newest-first and reports authoritative autoApprovedCount=1.
	auditRec := httptest.NewRecorder()
	ctrl.ServeHTTP(auditRec, httptest.NewRequest(http.MethodGet, "/v1/agent/audit?limit=10", nil))
	if auditRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/audit: got %d (%s)", auditRec.Code, auditRec.Body.String())
	}
	var auditResp agentAuditResponse
	if err := json.Unmarshal(auditRec.Body.Bytes(), &auditResp); err != nil {
		t.Fatalf("decode audit: %v", err)
	}
	if auditResp.AutoApprovedCount != 1 || len(auditResp.Entries) != 3 {
		t.Fatalf("expected autoApprovedCount=1 and 3 entries, got %+v", auditResp)
	}
	if auditResp.Entries[0].ApprovalID != "apr-exp-1" || auditResp.Entries[2].ApprovalID != "apr-auto-1" {
		t.Fatalf("expected newest-first order, got %q .. %q", auditResp.Entries[0].ApprovalID, auditResp.Entries[2].ApprovalID)
	}

	// Filter audit by status=auto_approved.
	autoOnlyRec := httptest.NewRecorder()
	ctrl.ServeHTTP(autoOnlyRec, httptest.NewRequest(http.MethodGet, "/v1/agent/audit?status=auto_approved", nil))
	var autoOnly agentAuditResponse
	_ = json.Unmarshal(autoOnlyRec.Body.Bytes(), &autoOnly)
	if len(autoOnly.Entries) != 1 || autoOnly.Entries[0].ApprovalID != "apr-auto-1" {
		t.Fatalf("expected only apr-auto-1, got %+v", autoOnly.Entries)
	}

	// Reject non-terminal audit filter.
	badAudit := httptest.NewRecorder()
	ctrl.ServeHTTP(badAudit, httptest.NewRequest(http.MethodGet, "/v1/agent/audit?status=pending", nil))
	if badAudit.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for status=pending, got %d", badAudit.Code)
	}
}

func TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.controlRequireToken = true
	d.controlToken = "ctrl-secret-token"
	protected := d.controlTokenMiddleware(d.ControlHandler())

	// All agent control routes must enforce existing control token auth.
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/v1/agent/status"},
		{http.MethodPost, "/v1/agent/session-env"},
		{http.MethodGet, "/v1/agent/approvals/pending"},
		{http.MethodPost, "/v1/agent/approvals/resolve"},
		{http.MethodGet, "/v1/agent/events"},
		{http.MethodGet, "/v1/agent/audit"},
		{http.MethodPost, "/v1/agent/local-pty"},
		{http.MethodGet, "/v1/conn/pty-sessions"},
	} {
		rec := httptest.NewRecorder()
		protected.ServeHTTP(rec, httptest.NewRequest(tc.method, tc.path, nil))
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("%s %s without token: expected 401, got %d", tc.method, tc.path, rec.Code)
		}
	}

	broker := d.AgentBroker()
	nowMs := time.Now().UnixMilli()
	total := agentEventRingCapacity + 20
	for i := 1; i <= total; i++ {
		if _, err := broker.IngestEvent(proto.AgentEvent{
			EventID:          fmt.Sprintf("ev-%d", i),
			SessionID:        "sess-ring",
			Seq:              int64(i),
			Kind:             proto.EventTurnWorking,
			AgentKind:        proto.AgentKindOpenCode,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateToolRunning,
			OccurredAtUnixMs: nowMs + int64(i),
		}); err != nil {
			t.Fatalf("ingest %d: %v", i, err)
		}
	}

	req := httptest.NewRequest(http.MethodGet, "/v1/agent/events?sinceSeq=1&limit=5", nil)
	req.Header.Set(controlTokenHeader, d.controlToken)
	rec := httptest.NewRecorder()
	protected.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/events: got %d", rec.Code)
	}
	var resp agentEventsResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if !resp.Truncated {
		t.Fatal("expected truncated=true after ring wrap-around")
	}
	if len(resp.Events) != 5 || resp.Events[0].Seq != 21 || resp.NextSeq != 25 {
		t.Fatalf("unexpected ring slice: len=%d firstSeq=%d nextSeq=%d", len(resp.Events), resp.Events[0].Seq, resp.NextSeq)
	}

	badReq := httptest.NewRequest(http.MethodGet, "/v1/agent/events?sinceSeq=-5", nil)
	badReq.Header.Set(controlTokenHeader, d.controlToken)
	badRec := httptest.NewRecorder()
	protected.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for negative sinceSeq, got %d", badRec.Code)
	}

	// Stale client cursor larger than nextStreamSeq (after daemon restart) must reset with truncated=true (#115-8).
	staleReq := httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/agent/events?sinceSeq=%d&limit=3", total+500), nil)
	staleReq.Header.Set(controlTokenHeader, d.controlToken)
	staleRec := httptest.NewRecorder()
	protected.ServeHTTP(staleRec, staleReq)
	if staleRec.Code != http.StatusOK {
		t.Fatalf("stale sinceSeq: expected 200, got %d", staleRec.Code)
	}
	var staleResp agentEventsResponse
	_ = json.Unmarshal(staleRec.Body.Bytes(), &staleResp)
	if !staleResp.Truncated || len(staleResp.Events) != 3 || staleResp.Events[0].Seq != 21 || staleResp.NextSeq != 23 {
		t.Fatalf("expected truncated reset on stale cursor, got truncated=%v len=%d nextSeq=%d", staleResp.Truncated, len(staleResp.Events), staleResp.NextSeq)
	}
}

func TestAgentBrokerLocalPTYLaunchAndOwnerManagement(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.session.User = &proto.UserInfo{ID: "owner-42", Username: "alice"}

	var capturedSpecs []ptyhost.LaunchSpec
	var specMu sync.Mutex
	mgr := ptyhost.NewHost(ptyhost.WithStarter(func(cols, rows uint16, spec ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		specMu.Lock()
		capturedSpecs = append(capturedSpecs, spec)
		specMu.Unlock()
		return newFakeLocalPTYHandle(), nil
	}))
	d.ptyManager = mgr
	if err := d.startConnectionService(); err != nil {
		t.Fatal(err)
	}
	ctrl := d.ControlHandler()

	// Only POST remains under the agent prefix, with sandbox enforcement.
	blockedGet := httptest.NewRecorder()
	ctrl.ServeHTTP(blockedGet, httptest.NewRequest(http.MethodGet, "/v1/agent/local-pty", nil))
	if blockedGet.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for removed GET local-pty, got %d", blockedGet.Code)
	}
	blockedRec := httptest.NewRecorder()
	ctrl.ServeHTTP(blockedRec, httptest.NewRequest(http.MethodPost, "/v1/agent/local-pty", strings.NewReader(`{"sessionId":"local-1"}`)))
	if blockedRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 in sandbox mode, got %d", blockedRec.Code)
	}

	d.cfg.SandboxInProcess = false
	rt, _ := d.ensureAgentBroker()
	t.Cleanup(d.closeAgentBroker)

	// Create local PTY owned by owner-42 with hook env injected; spoofed AIRTTY_HOOK_ENDPOINT is stripped when listener isn't running.
	cwd := t.TempDir()
	body := fmt.Sprintf(`{"sessionId":"local-1","cwd":%q,"cols":120,"rows":40,"env":{"AIRTTY_HOOK_ENDPOINT":"http://203.0.113.99:9999"},"labels":{"agentKind":"claude"},"injectHookEnv":true}`, cwd)
	createRec := httptest.NewRecorder()
	ctrl.ServeHTTP(createRec, httptest.NewRequest(http.MethodPost, "/v1/agent/local-pty", strings.NewReader(body)))
	if createRec.Code != http.StatusCreated {
		t.Fatalf("POST /v1/agent/local-pty: got %d (%s)", createRec.Code, createRec.Body.String())
	}
	var created agentLocalPTYCreateResponse
	if err := json.Unmarshal(createRec.Body.Bytes(), &created); err != nil || created.Session == nil {
		t.Fatalf("decode created local-pty: %v (%s)", err, createRec.Body.String())
	}
	if created.Session.SessionID != "local-1" {
		t.Fatalf("expected sessionId=local-1, got %q", created.Session.SessionID)
	}

	specMu.Lock()
	gotEnv := capturedSpecs[0].Env
	specMu.Unlock()
	if gotEnv[envAirTTYHookToken] != rt.hookToken {
		t.Fatalf("expected injected hook token, got %q", gotEnv[envAirTTYHookToken])
	}
	if _, spoofed := gotEnv[envAirTTYHookEndpoint]; spoofed {
		t.Fatalf("expected spoofed AIRTTY_HOOK_ENDPOINT stripped when listener inactive, got %q", gotEnv[envAirTTYHookEndpoint])
	}
	for k, v := range gotEnv {
		if v == rt.resolveToken {
			t.Fatalf("local PTY env key %q leaked resolveToken", k)
		}
	}

	// Duplicate ID -> 409.
	dupRec := httptest.NewRecorder()
	ctrl.ServeHTTP(dupRec, httptest.NewRequest(http.MethodPost, "/v1/agent/local-pty", strings.NewReader(body)))
	if dupRec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for duplicate local-pty, got %d", dupRec.Code)
	}

	// The owner can now see and end sessions opened through a share.
	guestPub, _, _ := ed25519.GenerateKey(nil)
	if _, _, err := mgr.GetOrCreate("guest-1", ptyhost.Caller{
		Pub:     guestPub,
		UserID:  "guest-99",
		GrantID: "grant-1",
		ShareID: "share-1",
		IsGuest: true,
	}, ptyhost.CreateOptions{Cols: 80, Rows: 24, AttachMode: proto.PTYAttachCreate}); err != nil {
		t.Fatalf("seed guest session: %v", err)
	}

	var listed conn.PTYSessionList
	connControlJSON(t, ctrl, http.MethodGet, "pty-sessions", nil, http.StatusOK, &listed)
	if len(listed.Sessions) != 2 {
		t.Fatalf("expected local and shared sessions, got %+v", listed.Sessions)
	}
	legacy := httptest.NewRecorder()
	ctrl.ServeHTTP(legacy, httptest.NewRequest(http.MethodDelete, "/v1/agent/local-pty/guest-1", nil))
	if legacy.Code != http.StatusNotFound {
		t.Fatalf("legacy DELETE still available: %d", legacy.Code)
	}
	for _, id := range []string{"guest-1", "local-1"} {
		connControlJSON(t, ctrl, http.MethodDelete, "pty-sessions/"+id, nil, http.StatusNoContent, nil)
		connControlJSON(t, ctrl, http.MethodDelete, "pty-sessions/"+id, nil, http.StatusNotFound, nil)
	}
}

func TestAgentBrokerRuntimeCloseCancelsBaseContextAndDrainsWaiterPromptly(t *testing.T) {
	rt, err := newAgentBrokerRuntime("node-test")
	if err != nil {
		t.Fatalf("newAgentBrokerRuntime: %v", err)
	}
	// Simulate an active hookSrv BaseContext without binding TCP (sandbox-safe).
	hookCtx, hookCancel := context.WithCancel(context.Background())
	serveDone := make(chan struct{})
	rt.hookMu.Lock()
	rt.hookCancel = hookCancel
	rt.hookServeDone = serveDone
	rt.hookMu.Unlock()
	go func() {
		<-hookCtx.Done()
		close(serveDone)
	}()

	waitRes := make(chan agent.ApprovalWaitResponse, 1)
	go func() {
		resp, _ := rt.broker.WaitApproval(hookCtx, agent.ApprovalWaitRequest{
			ApprovalID: "apr-close-1",
			SessionID:  "sess-close",
			AgentKind:  proto.AgentKindClaude,
			ToolName:   "Bash",
			Command:    "git push origin main",
			TimeoutSec: 300,
		})
		waitRes <- resp
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if len(rt.broker.PendingApprovals("sess-close", "")) == 1 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}

	start := time.Now()
	rt.close()
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("rt.close() took too long (%v); expected immediate BaseContext cancel", elapsed)
	}
	select {
	case resp := <-waitRes:
		if resp.Decision.Allow || resp.Envelope.Status != proto.ApprovalExpired || resp.Decision.Source != proto.DecisionTimeoutDeny {
			t.Fatalf("expected fail-closed timeout_deny on close, got %+v", resp)
		}
	case <-time.After(time.Second):
		t.Fatal("WaitApproval did not unblock promptly after rt.close()")
	}
}

func TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst(t *testing.T) {
	prev := runtime.GOMAXPROCS(1)
	defer runtime.GOMAXPROCS(prev)

	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	broker := d.AgentBroker()
	ctrl := d.ControlHandler()

	const burstEvents = agentEventRingCapacity * 4
	const autoApprovals = 32
	nowMs := time.Now().UnixMilli()

	// Burst events on a single P to reproduce the burst condition that previously
	// overflowed the async subscriber channel and dropped newest entries.
	for i := 1; i <= burstEvents; i++ {
		if _, err := broker.IngestEvent(proto.AgentEvent{
			EventID:          fmt.Sprintf("burst-ev-%d", i),
			SessionID:        "sess-burst",
			Seq:              int64(i),
			Kind:             proto.EventTurnWorking,
			AgentKind:        proto.AgentKindClaude,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateToolRunning,
			OccurredAtUnixMs: nowMs + int64(i),
		}); err != nil {
			t.Fatalf("ingest burst %d: %v", i, err)
		}
	}

	// Follow immediately with Tier A auto-approvals (each emits approval.requested
	// + approval.resolved) to verify audit entries are never dropped under burst.
	for i := 1; i <= autoApprovals; i++ {
		resp, err := broker.WaitApproval(context.Background(), agent.ApprovalWaitRequest{
			ApprovalID:    fmt.Sprintf("apr-burst-%d", i),
			SessionID:     "sess-burst-audit",
			WorkspaceID:   "ws-burst",
			WorkspaceRoot: "/tmp/ws",
			AgentKind:     proto.AgentKindClaude,
			ToolName:      "Bash",
			Command:       "git status",
		})
		if err != nil || resp.Envelope.Status != proto.ApprovalAutoApproved {
			t.Fatalf("auto approval %d: err=%v status=%q", i, err, resp.Envelope.Status)
		}
	}

	totalEmitted := int64(burstEvents + autoApprovals*2)
	wantOldestStreamSeq := totalEmitted - int64(agentEventRingCapacity) + 1

	evRec := httptest.NewRecorder()
	ctrl.ServeHTTP(evRec, httptest.NewRequest(http.MethodGet,
		fmt.Sprintf("/v1/agent/events?sinceSeq=1&limit=%d", agentEventRingCapacity), nil))
	if evRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/events: got %d (%s)", evRec.Code, evRec.Body.String())
	}
	var evResp agentEventsResponse
	if err := json.Unmarshal(evRec.Body.Bytes(), &evResp); err != nil {
		t.Fatalf("decode events: %v", err)
	}
	if !evResp.Truncated {
		t.Fatal("expected truncated=true after single-core burst wrap-around")
	}
	if len(evResp.Events) != agentEventRingCapacity {
		t.Fatalf("expected %d events in full ring, got %d", agentEventRingCapacity, len(evResp.Events))
	}
	if evResp.NextSeq != totalEmitted {
		t.Fatalf("expected nextSeq=%d (zero drops), got %d", totalEmitted, evResp.NextSeq)
	}
	wantOldestID := fmt.Sprintf("burst-ev-%d", wantOldestStreamSeq)
	if evResp.Events[0].EventID != wantOldestID {
		t.Fatalf("oldest retained eventId = %q, want %q", evResp.Events[0].EventID, wantOldestID)
	}
	lastEv := evResp.Events[len(evResp.Events)-1]
	if lastEv.Kind != proto.EventApprovalResolved || lastEv.Approval == nil || lastEv.Approval.ApprovalID != fmt.Sprintf("apr-burst-%d", autoApprovals) {
		t.Fatalf("newest retained event = %+v, want last approval.resolved", lastEv)
	}

	auditRec := httptest.NewRecorder()
	ctrl.ServeHTTP(auditRec, httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/agent/audit?limit=%d", autoApprovals+10), nil))
	if auditRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/audit: got %d (%s)", auditRec.Code, auditRec.Body.String())
	}
	var auditResp agentAuditResponse
	if err := json.Unmarshal(auditRec.Body.Bytes(), &auditResp); err != nil {
		t.Fatalf("decode audit: %v", err)
	}
	if auditResp.AutoApprovedCount != autoApprovals || auditResp.TotalRecorded != autoApprovals || len(auditResp.Entries) != autoApprovals {
		t.Fatalf("audit mismatch: autoApproved=%d totalRecorded=%d len=%d (want %d)",
			auditResp.AutoApprovedCount, auditResp.TotalRecorded, len(auditResp.Entries), autoApprovals)
	}
	if auditResp.Entries[0].ApprovalID != fmt.Sprintf("apr-burst-%d", autoApprovals) ||
		auditResp.Entries[autoApprovals-1].ApprovalID != "apr-burst-1" {
		t.Fatalf("unexpected audit order: newest=%q oldest=%q",
			auditResp.Entries[0].ApprovalID, auditResp.Entries[autoApprovals-1].ApprovalID)
	}

	// Verify response schemas expose only the active contract fields.
	var evRaw map[string]any
	if err := json.Unmarshal(evRec.Body.Bytes(), &evRaw); err != nil {
		t.Fatalf("decode raw events json: %v", err)
	}
	if len(evRaw) != 3 {
		t.Fatalf("unexpected /v1/agent/events JSON fields: %v", evRaw)
	}
	stRec := httptest.NewRecorder()
	ctrl.ServeHTTP(stRec, httptest.NewRequest(http.MethodGet, "/v1/agent/status", nil))
	if stRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/status: got %d", stRec.Code)
	}
	var stRaw map[string]any
	if err := json.Unmarshal(stRec.Body.Bytes(), &stRaw); err != nil {
		t.Fatalf("decode raw status json: %v", err)
	}
	if len(stRaw) != 9 {
		t.Fatalf("unexpected /v1/agent/status JSON fields: %v", stRaw)
	}
}
