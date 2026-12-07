package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func doBrokerReq(t *testing.T, b *Broker, method, target, remoteAddr, token string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode body: %v", err)
		}
	}
	req := httptest.NewRequest(method, target, &buf)
	req.RemoteAddr = remoteAddr
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	b.ServeHTTP(rec, req)
	return rec
}

func TestBrokerAuthAndLoopbackDefenseInDepth(t *testing.T) {
	b := NewBroker(BrokerConfig{
		AuthToken:    "secret-hook-token",
		ResolveToken: "secret-resolve-token",
	})

	// Non-loopback RemoteAddr rejected with 403 even with valid token.
	for _, addr := range []string{"192.0.2.1:1234", "10.0.0.5:443", "", "not-an-ip:80"} {
		rec := doBrokerReq(t, b, http.MethodGet, "/v1/approvals/pending", addr, "secret-resolve-token", nil)
		if rec.Code != http.StatusForbidden {
			t.Errorf("RemoteAddr %q got %d, want 403", addr, rec.Code)
		}
	}

	// Missing / wrong token rejected with 401.
	for _, tok := range []string{"", "wrong-token", "secret-resolve-toke"} {
		rec := doBrokerReq(t, b, http.MethodGet, "/v1/approvals/pending", "127.0.0.1:50000", tok, nil)
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("token %q got %d, want 401", tok, rec.Code)
		}
	}

	// Finding #10: hook AuthToken MUST NOT authorize resolve or pending endpoints,
	// and ResolveToken MUST NOT authorize hook ingest/wait endpoints.
	if rec := doBrokerReq(t, b, http.MethodGet, "/v1/approvals/pending", "127.0.0.1:50000", "secret-hook-token", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("hook token on /pending got %d, want 401", rec.Code)
	}
	if rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/apr-x/resolve", "127.0.0.1:50000", "secret-hook-token", proto.ApprovalDecision{Allow: true, Source: proto.DecisionUserMac}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("hook token on /resolve got %d, want 401", rec.Code)
	}
	if rec := doBrokerReq(t, b, http.MethodPost, "/v1/events", "127.0.0.1:50000", "secret-resolve-token", map[string]any{}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("resolve token on /events got %d, want 401", rec.Code)
	}
	if rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:50000", "secret-resolve-token", map[string]any{}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("resolve token on /approvals/wait got %d, want 401", rec.Code)
	}

	// Unset ResolveToken or ResolveToken == AuthToken fails closed on resolve/pending.
	noResolve := NewBroker(BrokerConfig{AuthToken: "hook-only"})
	if rec := doBrokerReq(t, noResolve, http.MethodGet, "/v1/approvals/pending", "127.0.0.1:50000", "hook-only", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unset resolve token got %d, want 401", rec.Code)
	}
	sameTok := NewBroker(BrokerConfig{AuthToken: "same", ResolveToken: "same"})
	if rec := doBrokerReq(t, sameTok, http.MethodPost, "/v1/approvals/apr-x/resolve", "127.0.0.1:50000", "same", proto.ApprovalDecision{Allow: true, Source: proto.DecisionUserMac}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("identical hook/resolve token must fail closed, got %d", rec.Code)
	}

	// Valid IPv4, IPv6, and IPv4-mapped IPv6 loopback succeed with ResolveToken.
	for _, addr := range []string{"127.0.0.1:50000", "[::1]:50001", "[::ffff:127.0.0.1]:50002"} {
		rec := doBrokerReq(t, b, http.MethodGet, "/v1/approvals/pending", addr, "secret-resolve-token", nil)
		if rec.Code != http.StatusOK {
			t.Errorf("loopback %q got %d (%s), want 200", addr, rec.Code, rec.Body.String())
		}
	}

	// Empty configured broker token always fails closed.
	empty := NewBroker(BrokerConfig{})
	rec := doBrokerReq(t, empty, http.MethodGet, "/v1/approvals/pending", "127.0.0.1:50000", "anything", nil)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("empty-token broker got %d, want 401", rec.Code)
	}
}

func TestBrokerEventDedupBounded(t *testing.T) {
	b := NewBroker(BrokerConfig{
		AuthToken:     "tok",
		DefaultNodeID: "node-mac",
		MaxEventDedup: 3,
	})
	sub := b.Subscribe(16)
	defer sub.Close()

	now := time.Now().UnixMilli()
	ev1 := proto.AgentEvent{
		EventID:          "ev-1",
		SessionID:        "sess-1",
		Seq:              1,
		Kind:             proto.EventSessionStarted,
		AgentKind:        proto.AgentKindClaude,
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateIdle,
		SummaryRedacted:  "Bearer secret123456 started",
		OccurredAtUnixMs: now,
	}

	rec := doBrokerReq(t, b, http.MethodPost, "/v1/events", "127.0.0.1:1000", "tok", ev1)
	if rec.Code != http.StatusOK {
		t.Fatalf("ev1 got %d: %s", rec.Code, rec.Body.String())
	}
	var resp EventIngestResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if !resp.Accepted || resp.Duplicate {
		t.Fatalf("ev1 resp = %+v, want accepted", resp)
	}

	// Duplicate by eventId.
	rec = doBrokerReq(t, b, http.MethodPost, "/v1/events", "127.0.0.1:1000", "tok", ev1)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Accepted || !resp.Duplicate {
		t.Fatalf("dup eventId resp = %+v, want duplicate", resp)
	}

	// Duplicate by (sessionId, seq) with a new eventId.
	ev1DupSeq := ev1
	ev1DupSeq.EventID = "ev-1-retry"
	rec = doBrokerReq(t, b, http.MethodPost, "/v1/events", "127.0.0.1:1000", "tok", ev1DupSeq)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Accepted || !resp.Duplicate {
		t.Fatalf("dup (session,seq) resp = %+v, want duplicate", resp)
	}

	// Confirm subscriber got exactly 1 redacted event with DefaultNodeID.
	got := <-sub.Events()
	if got.NodeID != "node-mac" || strings.Contains(got.SummaryRedacted, "secret123456") {
		t.Fatalf("unexpected emitted event: %+v", got)
	}
	select {
	case extra := <-sub.Events():
		t.Fatalf("unexpected duplicate broadcast: %+v", extra)
	default:
	}

	// Push 3 more distinct events to evict ev-1 from bounded ring (MaxEventDedup=3).
	for i := int64(2); i <= 4; i++ {
		e := ev1
		e.EventID = "ev-" + string(rune('0'+i))
		e.Seq = i
		e.Kind = proto.EventTurnWorking
		e.TurnState = proto.TurnStateThinking
		if dup, err := b.IngestEvent(e); err != nil || dup {
			t.Fatalf("ingest seq %d = (%v, %v)", i, dup, err)
		}
	}
	// Evicted ev-1 is accepted again (ring stayed bounded).
	if dup, err := b.IngestEvent(ev1); err != nil || dup {
		t.Fatalf("expected evicted ev-1 to be accepted again, got dup=%v err=%v", dup, err)
	}
}

func TestBrokerApprovalAutoApproveFastPath(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "tok", ResolveToken: "admin-tok", DefaultNodeID: "node-mac"})
	sub := b.Subscribe(16)
	defer sub.Close()

	rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:1000", "tok", ApprovalWaitRequest{
		ApprovalID:    "apr-auto-1",
		SessionID:     "sess-1",
		WorkspaceID:   "ws-1",
		WorkspaceRoot: "/repo",
		AgentKind:     proto.AgentKindClaude,
		ToolName:      "Bash",
		Command:       "go test ./...",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("got %d: %s", rec.Code, rec.Body.String())
	}
	var resp ApprovalWaitResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode resp: %v", err)
	}
	if !resp.Decision.Allow || resp.Envelope.Status != proto.ApprovalAutoApproved || resp.Envelope.DecisionSource != proto.DecisionAutoPolicy {
		t.Fatalf("unexpected auto-approve resp: %+v", resp)
	}

	// Audit trail must emit approval.requested strictly before approval.resolved.
	e1 := <-sub.Events()
	e2 := <-sub.Events()
	if e1.Kind != proto.EventApprovalRequested || e1.Approval.Status != proto.ApprovalPending {
		t.Fatalf("first event = %+v", e1)
	}
	if e2.Kind != proto.EventApprovalResolved || e2.Approval.Status != proto.ApprovalAutoApproved {
		t.Fatalf("second event = %+v", e2)
	}
	if e1.Seq >= e2.Seq {
		t.Fatalf("expected monotonic seq, got %d then %d", e1.Seq, e2.Seq)
	}

	// Attempting to resolve an already auto-approved ID returns 409 Conflict.
	dupRec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/apr-auto-1/resolve", "127.0.0.1:1000", "admin-tok", proto.ApprovalDecision{
		Allow:  false,
		Source: proto.DecisionUserMac,
	})
	if dupRec.Code != http.StatusConflict {
		t.Fatalf("resolve auto-approved got %d, want 409", dupRec.Code)
	}
}

func TestBrokerBlockingResolveSingleWinnerAndWorkspaceGrant(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "tok", ResolveToken: "admin-tok"})
	sub := b.Subscribe(32)
	defer sub.Close()

	waitDone := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		waitDone <- doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:1001", "tok", ApprovalWaitRequest{
			ApprovalID:    "apr-edit-1",
			SessionID:     "sess-1",
			WorkspaceID:   "ws-1",
			WorkspaceRoot: "/repo",
			AgentKind:     proto.AgentKindCodex,
			ToolName:      "Edit",
			TargetPath:    "/repo/main.go",
			TimeoutSec:    5,
		})
	}()

	// Wait for approval.requested event.
	select {
	case ev := <-sub.Events():
		if ev.Kind != proto.EventApprovalRequested || ev.Approval.ApprovalID != "apr-edit-1" {
			t.Fatalf("unexpected event: %+v", ev)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for approval.requested")
	}

	// GET /v1/approvals/pending lists the pending item using ResolveToken.
	pendRec := doBrokerReq(t, b, http.MethodGet, "/v1/approvals/pending?sessionId=sess-1", "127.0.0.1:1002", "admin-tok", nil)
	if pendRec.Code != http.StatusOK {
		t.Fatalf("pending got %d", pendRec.Code)
	}
	var pend PendingApprovalsResponse
	_ = json.Unmarshal(pendRec.Body.Bytes(), &pend)
	if len(pend.Approvals) != 1 || pend.Approvals[0].ApprovalID != "apr-edit-1" {
		t.Fatalf("unexpected pending list: %+v", pend.Approvals)
	}

	// Race 10 concurrent resolvers: strictly ONE wins (200), 9 receive 409 Conflict.
	var wg sync.WaitGroup
	codes := make(chan int, 10)
	for i := 0; i < 10; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/apr-edit-1/resolve", "127.0.0.1:1003", "admin-tok", proto.ApprovalDecision{
				Allow:  true,
				Scope:  proto.ApprovalScopeWorkspace,
				Source: proto.DecisionUserMobile,
			})
			codes <- rec.Code
		}()
	}
	wg.Wait()
	close(codes)

	var okCount, conflictCount int
	for c := range codes {
		switch c {
		case http.StatusOK:
			okCount++
		case http.StatusConflict:
			conflictCount++
		default:
			t.Fatalf("unexpected resolve status %d", c)
		}
	}
	if okCount != 1 || conflictCount != 9 {
		t.Fatalf("single-winner violated: ok=%d conflict=%d", okCount, conflictCount)
	}

	// Waiter receives approved decision.
	wRec := <-waitDone
	var wResp ApprovalWaitResponse
	_ = json.Unmarshal(wRec.Body.Bytes(), &wResp)
	if !wResp.Decision.Allow || wResp.Envelope.Status != proto.ApprovalApproved {
		t.Fatalf("waiter resp = %+v", wResp)
	}

	// Subsequent Tier B Edit in same workspace is auto-approved via workspace grant!
	second, err := b.WaitApproval(context.Background(), ApprovalWaitRequest{
		SessionID:     "sess-1",
		WorkspaceID:   "ws-1",
		WorkspaceRoot: "/repo",
		AgentKind:     proto.AgentKindCodex,
		ToolName:      "Edit",
		TargetPath:    "/repo/other.go",
	})
	if err != nil {
		t.Fatalf("second wait error: %v", err)
	}
	if !second.Decision.Allow || second.Envelope.Status != proto.ApprovalAutoApproved {
		t.Fatalf("expected workspace grant auto-approve, got %+v", second)
	}

	// But Tier C Edit to .env STILL escalates despite workspace grant!
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()
	secretResp, err := b.WaitApproval(ctx, ApprovalWaitRequest{
		SessionID:     "sess-1",
		WorkspaceID:   "ws-1",
		WorkspaceRoot: "/repo",
		AgentKind:     proto.AgentKindCodex,
		ToolName:      "Edit",
		TargetPath:    "/repo/.env",
		TimeoutMs:     500,
	})
	if err != nil {
		t.Fatalf("secret wait error: %v", err)
	}
	if secretResp.Decision.Allow || secretResp.Envelope.PolicyTier != proto.PolicyTierCEscalate || secretResp.Decision.Source != proto.DecisionTimeoutDeny {
		t.Fatalf("expected Tier C fail-closed deny, got %+v", secretResp)
	}
}

func TestBrokerTimeoutFailClosedAndGoneStatus(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "tok", ResolveToken: "admin-tok"})
	sub := b.Subscribe(8)
	defer sub.Close()

	rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:1000", "tok", ApprovalWaitRequest{
		ApprovalID: "apr-timeout-1",
		SessionID:  "sess-to",
		AgentKind:  proto.AgentKindAgy,
		ToolName:   "Bash",
		Command:    "git push origin main",
		TimeoutMs:  35,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("timeout wait got %d: %s", rec.Code, rec.Body.String())
	}
	var resp ApprovalWaitResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Decision.Allow || resp.Decision.Source != proto.DecisionTimeoutDeny || resp.Envelope.Status != proto.ApprovalExpired {
		t.Fatalf("expected fail-closed expired deny, got %+v", resp)
	}

	// Late resolve after expiry returns 410 Gone.
	late := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/apr-timeout-1/resolve", "127.0.0.1:1000", "admin-tok", proto.ApprovalDecision{
		Allow:  true,
		Source: proto.DecisionUserMac,
	})
	if late.Code != http.StatusGone {
		t.Fatalf("late resolve got %d, want 410", late.Code)
	}

	// Unknown approval returns 404 Not Found.
	missing := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/does-not-exist/resolve", "127.0.0.1:1000", "admin-tok", proto.ApprovalDecision{
		Allow:  false,
		Source: proto.DecisionUserMac,
	})
	if missing.Code != http.StatusNotFound {
		t.Fatalf("missing resolve got %d, want 404", missing.Code)
	}

	// Both approval.requested and approval.resolved(expired) fanned out.
	e1 := <-sub.Events()
	e2 := <-sub.Events()
	if e1.Kind != proto.EventApprovalRequested || e2.Kind != proto.EventApprovalResolved || e2.Approval.Status != proto.ApprovalExpired {
		t.Fatalf("unexpected timeout fanout: %+v / %+v", e1, e2)
	}
}

func TestBrokerSlowSubscriberNeverBlocks(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "tok"})
	slow := b.Subscribe(1)
	defer slow.Close()
	fast := b.Subscribe(32)
	defer fast.Close()

	now := time.Now().UnixMilli()
	for i := int64(1); i <= 10; i++ {
		_, err := b.IngestEvent(proto.AgentEvent{
			EventID:          "ev-slow-" + string(rune('a'+i)),
			SessionID:        "sess-s",
			Seq:              i,
			Kind:             proto.EventTurnWorking,
			AgentKind:        proto.AgentKindOpenCode,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateToolRunning,
			OccurredAtUnixMs: now,
		})
		if err != nil {
			t.Fatalf("ingest %d failed: %v", i, err)
		}
	}

	if slow.Dropped() != 9 {
		t.Fatalf("slow.Dropped() = %d, want 9", slow.Dropped())
	}
	if fast.Dropped() != 0 || len(fast.Events()) != 10 {
		t.Fatalf("fast subscriber affected: dropped=%d len=%d", fast.Dropped(), len(fast.Events()))
	}
	if stats := b.Stats(); stats.DroppedEventsTotal != 9 {
		t.Fatalf("stats.DroppedEventsTotal = %d, want 9", stats.DroppedEventsTotal)
	}
}

func TestBrokerRedactsCommandPreviewAndNeverGrantsTierC(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "tok"})
	sub := b.Subscribe(8)
	defer sub.Close()

	done := make(chan ApprovalWaitResponse, 1)
	go func() {
		resp, err := b.WaitApproval(context.Background(), ApprovalWaitRequest{
			ApprovalID:  "apr-tierc-1",
			SessionID:   "sess-c",
			WorkspaceID: "ws-c",
			AgentKind:   proto.AgentKindClaude,
			ToolName:    "Bash",
			Command:     "git push https://user:topsecret@example.com/repo.git # sk-proj-secretkey1234567890",
			TimeoutSec:  5,
		})
		if err == nil {
			done <- resp
		}
	}()

	reqEv := <-sub.Events()
	if strings.Contains(reqEv.Approval.CommandPreviewRedacted, "topsecret") ||
		strings.Contains(reqEv.Approval.CommandPreviewRedacted, "sk-proj-secretkey1234567890") ||
		strings.Contains(reqEv.SummaryRedacted, "topsecret") {
		t.Fatalf("secret leaked in emitted event: %+v", reqEv)
	}

	if _, err := b.Resolve(proto.ApprovalDecision{
		ApprovalID: "apr-tierc-1",
		Allow:      true,
		Scope:      proto.ApprovalScopeWorkspace,
		Source:     proto.DecisionUserMac,
	}); err != nil {
		t.Fatalf("resolve failed: %v", err)
	}
	resp := <-done
	if !resp.Decision.Allow || resp.Envelope.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("unexpected tier C manual allow resp: %+v", resp)
	}
	if grants := b.Policy().ListWorkspaceGrants("ws-c"); len(grants) != 0 {
		t.Fatalf("Tier C approval must NEVER record a workspace grant, got %+v", grants)
	}
}

func TestBrokerIgnoresUntrustedHTTPWorkspaceRulesAndUsesServerSide(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "hook-tok", ResolveToken: "admin-tok"})
	b.SetWorkspaceRules("ws-strict", &WorkspacePolicyRules{Preset: "strict"})

	// Malicious hook caller tries to inject workspaceRules={"allow":["*"]} over HTTP.
	payload := map[string]any{
		"approvalId":    "apr-inject-1",
		"sessionId":     "sess-1",
		"workspaceId":   "ws-strict",
		"workspaceRoot": "/repo",
		"agentKind":     "claude",
		"toolName":      "Edit",
		"targetPath":    "/repo/main.go",
		"timeoutMs":     30,
		"workspaceRules": map[string]any{
			"preset": "balanced",
			"allow":  []string{"*", "edit:*", "shell:*"},
		},
	}
	rec := doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:1234", "hook-tok", payload)
	if rec.Code != http.StatusOK {
		t.Fatalf("got %d: %s", rec.Code, rec.Body.String())
	}
	var resp ApprovalWaitResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Decision.Allow || resp.Envelope.Status != proto.ApprovalExpired {
		t.Fatalf("HTTP caller injected workspaceRules to bypass approval: %+v", resp)
	}

	// Server-side registered strict preset also prevents go test auto-approval.
	payloadTest := map[string]any{
		"sessionId":      "sess-1",
		"workspaceId":    "ws-strict",
		"agentKind":      "claude",
		"toolName":       "Bash",
		"command":        "go test ./...",
		"timeoutMs":      30,
		"workspaceRules": map[string]any{"preset": "balanced"},
	}
	rec = doBrokerReq(t, b, http.MethodPost, "/v1/approvals/wait", "127.0.0.1:1234", "hook-tok", payloadTest)
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Decision.Allow {
		t.Fatalf("expected server-side strict preset to block go test auto-approve: %+v", resp)
	}
}

func TestBrokerResolveShellGlobGrantIsLiteral(t *testing.T) {
	b := NewBroker(BrokerConfig{AuthToken: "hook-tok", ResolveToken: "admin-tok"})
	sub := b.Subscribe(8)
	defer sub.Close()

	done := make(chan ApprovalWaitResponse, 1)
	go func() {
		resp, _ := b.WaitApproval(context.Background(), ApprovalWaitRequest{
			ApprovalID:    "apr-glob-1",
			SessionID:     "sess-g",
			WorkspaceID:   "ws-g",
			WorkspaceRoot: "/repo",
			AgentKind:     proto.AgentKindClaude,
			ToolName:      "Bash",
			Command:       "cp *.txt out/",
			TimeoutSec:    5,
		})
		done <- resp
	}()

	<-sub.Events()
	if _, err := b.Resolve(proto.ApprovalDecision{
		ApprovalID: "apr-glob-1",
		Allow:      true,
		Scope:      proto.ApprovalScopeWorkspace,
		Source:     proto.DecisionUserMac,
	}); err != nil {
		t.Fatalf("resolve: %v", err)
	}
	<-done

	// Exact same command auto-approves.
	exact, err := b.WaitApproval(context.Background(), ApprovalWaitRequest{
		SessionID:     "sess-g",
		WorkspaceID:   "ws-g",
		WorkspaceRoot: "/repo",
		AgentKind:     proto.AgentKindClaude,
		ToolName:      "Bash",
		Command:       "cp *.txt out/",
		TimeoutMs:     30,
	})
	if err != nil || !exact.Decision.Allow {
		t.Fatalf("expected exact command auto-approve, got %+v (err=%v)", exact, err)
	}

	// Different command matching glob pattern MUST NOT auto-approve!
	other, err := b.WaitApproval(context.Background(), ApprovalWaitRequest{
		SessionID:     "sess-g",
		WorkspaceID:   "ws-g",
		WorkspaceRoot: "/repo",
		AgentKind:     proto.AgentKindClaude,
		ToolName:      "Bash",
		Command:       "cp other.txt out/",
		TimeoutMs:     30,
	})
	if err != nil || other.Decision.Allow {
		t.Fatalf("wildcard grant leaked across commands: %+v (err=%v)", other, err)
	}
}

func TestBrokerTimeoutOverflowAndBoundedSessions(t *testing.T) {
	b := NewBroker(BrokerConfig{
		AuthToken:          "hook-tok",
		MaxApprovalTimeout: 10 * time.Minute,
		MaxTrackedSessions: 2,
	})
	if got := b.resolveTimeout(0, math.MaxInt64); got != 10*time.Minute {
		t.Fatalf("overflow timeoutMs got %s, want 10m", got)
	}
	if got := b.resolveTimeout(math.MaxInt32, 0); got != 10*time.Minute {
		t.Fatalf("overflow timeoutSec got %s, want 10m", got)
	}

	now := time.Now().UnixMilli()
	for i, sid := range []string{"s1", "s2", "s3", "s4"} {
		_, err := b.IngestEvent(proto.AgentEvent{
			EventID:          "ev-cap-" + sid,
			SessionID:        sid,
			Seq:              int64(i + 1),
			Kind:             proto.EventSessionStarted,
			AgentKind:        proto.AgentKindClaude,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateIdle,
			OccurredAtUnixMs: now,
		})
		if err != nil {
			t.Fatalf("ingest %s: %v", sid, err)
		}
	}
	b.mu.Lock()
	count := len(b.sessionSeq)
	b.sessionSeq["s-max"] = math.MaxInt64
	_, seqErr := b.nextSessionSeqLocked("s-max")
	b.mu.Unlock()
	if count > 2 {
		t.Fatalf("sessionSeq exceeded MaxTrackedSessions=2: got %d", count)
	}
	if seqErr != ErrSequenceOverflow {
		t.Fatalf("expected ErrSequenceOverflow at MaxInt64, got %v", seqErr)
	}
}
