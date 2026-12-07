package transport

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strings"
	"sync"
	"testing"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

type mockCmdRunner struct {
	paths map[string]string
	outs  map[string]struct {
		stdout string
		stderr string
		err    error
	}
}

func (m mockCmdRunner) LookPath(file string) (string, error) {
	if p, ok := m.paths[file]; ok {
		return p, nil
	}
	return "", fmt.Errorf("executable %q not found", file)
}

func (m mockCmdRunner) Run(_ context.Context, name string, _ ...string) ([]byte, []byte, error) {
	if r, ok := m.outs[name]; ok {
		return []byte(r.stdout), []byte(r.stderr), r.err
	}
	return nil, nil, nil
}

func assertNoVendorKeys(t *testing.T, v any, allowed map[string]bool) {
	t.Helper()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("marshal failed: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("unmarshal map failed: %v", err)
	}
	for k := range m {
		if !allowed[k] {
			t.Fatalf("N7 violation: unexpected key %q leaked into canonical JSON: %s", k, string(raw))
		}
	}
}

var (
	canonicalEventKeys = map[string]bool{
		"eventId": true, "sessionId": true, "workspaceId": true, "nodeId": true,
		"seq": true, "kind": true, "agentKind": true, "source": true,
		"turnState": true, "summaryRedacted": true, "occurredAtUnixMs": true,
		"approval": true,
	}
	canonicalApprovalKeys = map[string]bool{
		"approvalId": true, "sessionId": true, "workspaceId": true, "nodeId": true,
		"agentKind": true, "toolName": true, "actionKind": true,
		"commandPreviewRedacted": true, "targetPath": true, "riskLevel": true,
		"policyTier": true, "policyRuleId": true, "status": true,
		"decisionSource": true, "decisionSignature": true,
		"createdAtUnixMs": true, "expiresAtUnixMs": true,
	}
	canonicalEntryKeys = map[string]bool{
		"seq": true, "sessionId": true, "nodeId": true, "adapterId": true,
		"kind": true, "title": true, "bodyRedacted": true, "toolName": true,
		"status": true, "occurredAtUnixMs": true,
	}
)

func TestTranscriptRingBoundsRedactionUTF8AndConcurrency(t *testing.T) {
	ring := NewTranscriptRing(9999) // clamped to 500
	ring.SetSessionTransport("sess-1", TransportACP)

	// Append 525 entries -> retains seq 26..525.
	for i := 1; i <= 525; i++ {
		e := ring.Append(StructuredEntry{
			SessionID:        "sess-1",
			NodeID:           "node-a",
			AdapterID:        "agy",
			Kind:             EntryAssistantText,
			Title:            "msg",
			BodyRedacted:     fmt.Sprintf("item-%d Authorization: Bearer supersecret_token_99999", i),
			Status:           StatusOK,
			OccurredAtUnixMs: int64(1700000000000 + i),
		})
		if e.Seq != int64(i) {
			t.Fatalf("expected seq %d, got %d", i, e.Seq)
		}
		if strings.Contains(e.BodyRedacted, "supersecret_token_99999") {
			t.Fatalf("secret leaked in transcript body: %q", e.BodyRedacted)
		}
	}

	// sinceSeq=0 detects eviction of seq 1..25 (truncated=true), limit clamped to 500.
	slice := ring.Snapshot("sess-1", 0, 999)
	if !slice.Truncated {
		t.Fatalf("expected truncated=true after ring eviction")
	}
	if slice.Transport != TransportACP {
		t.Fatalf("expected transport %q, got %q", TransportACP, slice.Transport)
	}
	if len(slice.Entries) != MaxTranscriptEntriesPerSession {
		t.Fatalf("expected 500 entries, got %d", len(slice.Entries))
	}
	if slice.Entries[0].Seq != 26 || slice.NextSeq != 525 {
		t.Fatalf("unexpected range: first=%d next=%d", slice.Entries[0].Seq, slice.NextSeq)
	}

	// Exact boundary sinceSeq=25 -> oldest is 26 -> no gap (truncated=false).
	page := ring.Snapshot("sess-1", 25, 10)
	if page.Truncated || len(page.Entries) != 10 || page.Entries[0].Seq != 26 || page.NextSeq != 35 {
		t.Fatalf("unexpected exact-boundary page: truncated=%t len=%d next=%d", page.Truncated, len(page.Entries), page.NextSeq)
	}

	// Cursor ahead of ring (e.g. daemon restart) resets cleanly with truncated=true.
	ahead := ring.Snapshot("sess-1", 9999, 5)
	if !ahead.Truncated || len(ahead.Entries) != 5 || ahead.Entries[0].Seq != 26 {
		t.Fatalf("expected cursor reset on ahead sinceSeq, got truncated=%t len=%d", ahead.Truncated, len(ahead.Entries))
	}

	// Multi-byte UTF-8 CJK + emoji clamp <= 4096 bytes on valid rune boundary.
	bigCJK := strings.Repeat("你好世界🚀", 600) // > 9000 bytes
	clamped := ring.Append(StructuredEntry{
		SessionID:        "sess-utf8",
		AdapterID:        "gemini",
		Kind:             EntryAssistantText,
		Title:            "utf8",
		BodyRedacted:     bigCJK,
		Status:           StatusOK,
		OccurredAtUnixMs: 1700000001000,
	})
	if len(clamped.BodyRedacted) > MaxTranscriptFieldBytes {
		t.Fatalf("body exceeded %d bytes: %d", MaxTranscriptFieldBytes, len(clamped.BodyRedacted))
	}
	if !utf8.ValidString(clamped.BodyRedacted) {
		t.Fatalf("clamped body is not valid UTF-8")
	}
	if err := clamped.Validate(); err != nil {
		t.Fatalf("clamped entry failed validate: %v", err)
	}

	// Concurrent append + snapshot race test.
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 40; i++ {
				ring.Append(StructuredEntry{
					SessionID:        "sess-race",
					AdapterID:        "codex",
					Kind:             EntryToolCall,
					Title:            "cmd",
					BodyRedacted:     fmt.Sprintf("g=%d i=%d", id, i),
					Status:           StatusRunning,
					OccurredAtUnixMs: 1700000002000,
				})
				_ = ring.Snapshot("sess-race", 0, 20)
			}
		}(g)
	}
	wg.Wait()
	if got := ring.Snapshot("sess-race", 0, 500); len(got.Entries) != 320 {
		t.Fatalf("expected 320 concurrent entries, got %d", len(got.Entries))
	}
}

func TestEntryFromAgentEventAllKinds(t *testing.T) {
	now := int64(1700000005000)
	cases := []struct {
		ev         proto.AgentEvent
		wantKind   EntryKind
		wantStatus EntryStatus
	}{
		{
			ev:         proto.AgentEvent{EventID: "e1", SessionID: "s1", Seq: 1, Kind: proto.EventSessionStarted, AgentKind: proto.AgentKindClaude, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateIdle, SummaryRedacted: "started", OccurredAtUnixMs: now},
			wantKind:   EntryTurnStart,
			wantStatus: StatusRunning,
		},
		{
			ev:         proto.AgentEvent{EventID: "e2", SessionID: "s1", Seq: 2, Kind: proto.EventTurnWorking, AgentKind: proto.AgentKindClaude, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateThinking, SummaryRedacted: "plan", OccurredAtUnixMs: now},
			wantKind:   EntryThoughtSummary,
			wantStatus: StatusRunning,
		},
		{
			ev:         proto.AgentEvent{EventID: "e3", SessionID: "s1", Seq: 3, Kind: proto.EventTurnWorking, AgentKind: proto.AgentKindClaude, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateToolRunning, SummaryRedacted: "go test", OccurredAtUnixMs: now},
			wantKind:   EntryToolCall,
			wantStatus: StatusRunning,
		},
		{
			ev: proto.AgentEvent{
				EventID: "e4", SessionID: "s1", Seq: 4, Kind: proto.EventApprovalRequested, AgentKind: proto.AgentKindCodex, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateWaitingApproval, OccurredAtUnixMs: now,
				Approval: &proto.ApprovalEnvelope{ApprovalID: "a1", SessionID: "s1", AgentKind: proto.AgentKindCodex, ToolName: "shell", CommandPreviewRedacted: "git push", RiskLevel: proto.RiskHigh, PolicyTier: proto.PolicyTierCEscalate, Status: proto.ApprovalPending, CreatedAtUnixMs: now, ExpiresAtUnixMs: now + 60000},
			},
			wantKind:   EntryApproval,
			wantStatus: StatusPending,
		},
		{
			ev: proto.AgentEvent{
				EventID: "e5", SessionID: "s1", Seq: 5, Kind: proto.EventApprovalResolved, AgentKind: proto.AgentKindCodex, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateIdle, OccurredAtUnixMs: now,
				Approval: &proto.ApprovalEnvelope{ApprovalID: "a1", SessionID: "s1", AgentKind: proto.AgentKindCodex, ToolName: "shell", Status: proto.ApprovalDenied, DecisionSource: proto.DecisionUserMobile, RiskLevel: proto.RiskHigh, PolicyTier: proto.PolicyTierCEscalate, CreatedAtUnixMs: now, ExpiresAtUnixMs: now + 60000},
			},
			wantKind:   EntryApproval,
			wantStatus: StatusDenied,
		},
		{
			ev:         proto.AgentEvent{EventID: "e6", SessionID: "s1", Seq: 6, Kind: proto.EventTurnCompleted, AgentKind: proto.AgentKindGemini, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateTurnDone, SummaryRedacted: "done", OccurredAtUnixMs: now},
			wantKind:   EntryTurnStop,
			wantStatus: StatusOK,
		},
		{
			ev:         proto.AgentEvent{EventID: "e7", SessionID: "s1", Seq: 7, Kind: proto.EventTurnFailed, AgentKind: proto.AgentKindAgy, Source: proto.IntegrationAdapterL1, TurnState: proto.TurnStateError, SummaryRedacted: "api_key=sk-proj-secret1234567890abcd", OccurredAtUnixMs: now},
			wantKind:   EntryError,
			wantStatus: StatusError,
		},
	}
	for _, tc := range cases {
		got := EntryFromAgentEvent(tc.ev)
		if got.Kind != tc.wantKind || got.Status != tc.wantStatus {
			t.Fatalf("event %s: got (%s,%s), want (%s,%s)", tc.ev.EventID, got.Kind, got.Status, tc.wantKind, tc.wantStatus)
		}
		if strings.Contains(got.BodyRedacted, "sk-proj-secret1234567890abcd") {
			t.Fatalf("unredacted key leaked in EntryFromAgentEvent: %q", got.BodyRedacted)
		}
		assertNoVendorKeys(t, got, canonicalEntryKeys)
	}
}

func TestACPGoldenFixturesAndIsolation(t *testing.T) {
	sctx := SessionContext{
		SessionID:   "sess-acp-1",
		WorkspaceID: "ws-1",
		NodeID:      "mac-local",
		AdapterID:   "agy",
		AgentKind:   proto.AgentKindAgy,
		NowUnixMs:   1700000100000,
	}

	initReq, err := BuildACPInitializeRequest(1, "airtty", "1.0")
	if err != nil || !strings.Contains(string(initReq), `"method":"initialize"`) {
		t.Fatalf("BuildACPInitializeRequest failed: %v %s", err, string(initReq))
	}
	newReq, err := BuildACPSessionNewRequest("req-2", "/tmp/work")
	if err != nil || !strings.Contains(string(newReq), `"method":"session/new"`) {
		t.Fatalf("BuildACPSessionNewRequest failed: %v %s", err, string(newReq))
	}

	stream := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"vendorCapabilities":{"secretFlag":true}}}`,
		`{"jsonrpc":"2.0","id":"req-2","result":{"sessionId":"vendor-sess-xyz","internalModel":"hidden"}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"vendor-sess-xyz","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Analyzing repo token=ghp_1234567890abcdef123456"},"vendorTrace":"leak"}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Running tests now."}}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"tc-1","kind":"execute","title":"Run go test","rawInput":{"command":"go test ./..."},"vendorMeta":"drop"}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-1","kind":"execute","status":"completed","rawOutput":{"stdout":"ok sshmon/mesh"}}}}`,
		`{"jsonrpc":"2.0","id":42,"method":"session/request_permission","params":{"sessionId":"vendor-sess-xyz","toolCall":{"toolCallId":"tc-2","kind":"execute","title":"Push branch","rawInput":{"command":"git push --force origin main --token sk-proj-abc1234567890xyz"}},"options":[{"optionId":"allow_once","kind":"allow_once"},{"optionId":"reject_once","kind":"reject_once"}]}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"turn_completed","stopReason":"end_turn","vendorCost":99}}}`,
	}, "\n")

	results, err := ParseACPStream(strings.NewReader(stream), sctx)
	if err != nil {
		t.Fatalf("ParseACPStream failed: %v", err)
	}
	if len(results) != 8 {
		t.Fatalf("expected 8 results, got %d", len(results))
	}
	if results[0].HandshakeMethod != "initialize" || results[0].ProtocolVersion != "1" {
		t.Fatalf("unexpected init handshake result: %+v", results[0])
	}
	if results[1].HandshakeMethod != "session/new" {
		t.Fatalf("unexpected session/new result: %+v", results[1])
	}
	if strings.Contains(results[2].Entries[0].BodyRedacted, "ghp_1234567890abcdef123456") {
		t.Fatalf("token leaked in ACP thought: %q", results[2].Entries[0].BodyRedacted)
	}
	permRes := results[6]
	if permRes.Approval == nil || permRes.Event.Kind != proto.EventApprovalRequested {
		t.Fatalf("expected approval requested, got %+v", permRes)
	}
	if permRes.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected Tier C escalate for git push --force, got %s", permRes.Approval.PolicyTier)
	}
	if strings.Contains(permRes.Approval.CommandPreviewRedacted, "sk-proj-abc1234567890xyz") {
		t.Fatalf("secret leaked in ACP approval preview: %q", permRes.Approval.CommandPreviewRedacted)
	}
	if string(permRes.RPCRequestID) != "42" {
		t.Fatalf("expected rpc id 42, got %s", string(permRes.RPCRequestID))
	}

	for i, r := range results {
		if r.Event != nil {
			if err := r.Event.Validate(); err != nil {
				t.Fatalf("result %d invalid canonical event: %v", i, err)
			}
			assertNoVendorKeys(t, r.Event, canonicalEventKeys)
		}
		if r.Approval != nil {
			assertNoVendorKeys(t, r.Approval, canonicalApprovalKeys)
		}
		for _, e := range r.Entries {
			assertNoVendorKeys(t, e, canonicalEntryKeys)
		}
	}

	// Build allow / deny / timeout responses.
	allowResp, err := BuildACPPermissionResponse(permRes.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: permRes.Approval.ApprovalID, Allow: true, Scope: proto.ApprovalScopeOnce,
		Source: proto.DecisionUserMac, DecidedAtUnixMs: 1700000101000,
	}, "", "")
	if err != nil || !strings.Contains(string(allowResp), `"optionId":"allow_once"`) {
		t.Fatalf("unexpected allow response: %v %s", err, string(allowResp))
	}
	wsResp, err := BuildACPPermissionResponse(permRes.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: permRes.Approval.ApprovalID, Allow: true, Scope: proto.ApprovalScopeWorkspace,
		Source: proto.DecisionUserMobile, DecidedAtUnixMs: 1700000101000,
	}, "", "")
	if err != nil || !strings.Contains(string(wsResp), `"optionId":"allow_always"`) {
		t.Fatalf("unexpected workspace allow response: %v %s", err, string(wsResp))
	}
	denyResp, err := BuildACPPermissionResponse(permRes.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: permRes.Approval.ApprovalID, Allow: false,
		Source: proto.DecisionUserMobile, DecidedAtUnixMs: 1700000101000,
	}, "", "")
	if err != nil || !strings.Contains(string(denyResp), `"optionId":"reject_once"`) {
		t.Fatalf("unexpected deny response: %v %s", err, string(denyResp))
	}
	timeoutResp, err := BuildACPPermissionResponse(permRes.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: permRes.Approval.ApprovalID, Allow: false,
		Source: proto.DecisionTimeoutDeny, DecidedAtUnixMs: 1700000101000,
	}, "", "")
	if err != nil || !strings.Contains(string(timeoutResp), `"outcome":"cancelled"`) {
		t.Fatalf("unexpected timeout response: %v %s", err, string(timeoutResp))
	}

	// Fail-closed malformed / missing id / unknown method / oversize tests.
	badLines := []string{
		`not json`,
		`{"jsonrpc":"1.0","method":"session/update","params":{}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk"}}} {"extra":1}`,
		`{"jsonrpc":"2.0","method":"session/request_permission","params":{"toolCall":{"kind":"execute","title":"ls"}}}`,
		`{"jsonrpc":"2.0","id":null,"method":"session/request_permission","params":{"toolCall":{"kind":"execute","title":"ls"}}}`,
		`{"jsonrpc":"2.0","id":{"bad":1},"method":"session/request_permission","params":{"toolCall":{"kind":"execute","title":"ls"}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":"not-an-object"}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"future_unknown_kind"}}}`,
		`{"jsonrpc":"2.0","method":"vendor/unknown","params":{}}`,
	}
	for _, bl := range badLines {
		if _, err := ParseACPLine([]byte(bl), sctx, 1); err == nil {
			t.Fatalf("expected error for bad ACP line %s", bl)
		}
	}

	oversize := append([]byte(`{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","text":"`), bytes.Repeat([]byte("a"), MaxLineBytes)...)
	oversize = append(oversize, []byte(`"}}}`)...)
	if _, err := ParseACPLine(oversize, sctx, 1); !errors.Is(err, ErrLineTooLarge) {
		t.Fatalf("expected ErrLineTooLarge, got %v", err)
	}
	if _, err := ParseACPStream(bytes.NewReader(oversize), sctx); !errors.Is(err, ErrLineTooLarge) {
		t.Fatalf("expected stream ErrLineTooLarge, got %v", err)
	}
}

func TestCodexRPCGoldenAndFailures(t *testing.T) {
	sctx := SessionContext{
		SessionID: "sess-codex-1",
		NodeID:    "dev-linux",
		AdapterID: "codex",
		AgentKind: proto.AgentKindCodex,
		NowUnixMs: 1700000200000,
	}

	stream := strings.Join([]string{
		`{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thr-1","turnId":"t-1","vendorSecretBag":123}}`,
		`{"jsonrpc":"2.0","method":"item/reasoning/summaryTextDelta","params":{"delta":"Checking Makefile"}}`,
		`{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"delta":"I will run unit tests."}}`,
		`{"jsonrpc":"2.0","method":"item/started","params":{"item":{"id":"i-1","type":"commandExecution","command":["go","test","./..."]}}}`,
		`{"jsonrpc":"2.0","method":"item/completed","params":{"item":{"id":"i-1","type":"commandExecution","command":"go test ./...","aggregatedOutput":"FAIL","exitCode":1}}}`,
		`{"jsonrpc":"2.0","id":"rpc-cmd-9","method":"item/commandExecution/requestApproval","params":{"itemId":"i-2","command":["rm","-rf","/tmp/demo"],"cwd":"/tmp","reason":"cleanup AKIAIOSFODNN7EXAMPLE"}}`,
		`{"jsonrpc":"2.0","id":77,"method":"item/fileChange/requestApproval","params":{"itemId":"i-3","changes":[{"path":".env","kind":"modify"}],"reason":"update config"}}`,
		`{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"t-1","status":"completed"}}}`,
	}, "\n")

	results, err := ParseCodexRPCStream(strings.NewReader(stream), sctx)
	if err != nil {
		t.Fatalf("ParseCodexRPCStream failed: %v", err)
	}
	if len(results) != 8 {
		t.Fatalf("expected 8 codex results, got %d", len(results))
	}
	if results[4].Entries[0].Status != StatusError {
		t.Fatalf("expected non-zero exit code to map to error status, got %s", results[4].Entries[0].Status)
	}
	cmdApr := results[5]
	if cmdApr.Approval == nil || cmdApr.Approval.ToolName != "shell" {
		t.Fatalf("unexpected codex command approval: %+v", cmdApr.Approval)
	}
	if strings.Contains(cmdApr.Event.SummaryRedacted, "AKIAIOSFODNN7EXAMPLE") {
		t.Fatalf("AWS key leaked in codex summary: %q", cmdApr.Event.SummaryRedacted)
	}
	fileApr := results[6]
	if fileApr.Approval == nil || fileApr.Approval.ToolName != "edit" || fileApr.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected Tier C escalate for .env edit, got %+v", fileApr.Approval)
	}

	for _, r := range results {
		assertNoVendorKeys(t, r.Event, canonicalEventKeys)
		if r.Approval != nil {
			assertNoVendorKeys(t, r.Approval, canonicalApprovalKeys)
		}
		for _, e := range r.Entries {
			assertNoVendorKeys(t, e, canonicalEntryKeys)
		}
	}

	respBytes, err := BuildCodexApprovalResponse(cmdApr.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: cmdApr.Approval.ApprovalID, Allow: true, Scope: proto.ApprovalScopeWorkspace,
		Source: proto.DecisionUserMac, DecidedAtUnixMs: 1700000201000,
	})
	if err != nil || !strings.Contains(string(respBytes), `"decision":"acceptForSession"`) {
		t.Fatalf("unexpected codex acceptForSession resp: %v %s", err, string(respBytes))
	}
	declineBytes, err := BuildCodexApprovalResponse(fileApr.RPCRequestID, proto.ApprovalDecision{
		ApprovalID: fileApr.Approval.ApprovalID, Allow: false,
		Source: proto.DecisionUserMobile, DecidedAtUnixMs: 1700000201000,
	})
	if err != nil || !strings.Contains(string(declineBytes), `"decision":"decline"`) {
		t.Fatalf("unexpected codex decline resp: %v %s", err, string(declineBytes))
	}

	// Missing id / unknown method / oversize line.
	if _, err := ParseCodexRPCLine([]byte(`{"jsonrpc":"2.0","method":"item/commandExecution/requestApproval","params":{"command":"ls"}}`), sctx, 1); !errors.Is(err, ErrMissingRPCID) {
		t.Fatalf("expected ErrMissingRPCID, got %v", err)
	}
	if _, err := ParseCodexRPCLine([]byte(`{"jsonrpc":"2.0","method":"thread/mystery","params":{}}`), sctx, 1); !errors.Is(err, ErrUnknownMethod) {
		t.Fatalf("expected ErrUnknownMethod, got %v", err)
	}
	big := bytes.Repeat([]byte("x"), MaxLineBytes+1)
	if _, err := ParseCodexRPCLine(big, sctx, 1); !errors.Is(err, ErrLineTooLarge) {
		t.Fatalf("expected ErrLineTooLarge, got %v", err)
	}
}

func TestClaudeStreamJSONGoldenAndIsolation(t *testing.T) {
	sctx := SessionContext{
		SessionID: "sess-claude-1",
		NodeID:    "mac-local",
		AdapterID: "claude",
		AgentKind: proto.AgentKindClaude,
		NowUnixMs: 1700000300000,
	}

	stream := strings.Join([]string{
		`{"type":"system","subtype":"init","session_id":"vendor-uuid-1","apiKeySource":"env","permissionMode":"default","mcp_servers":["a"],"tools":["Bash"]}`,
		`{"type":"assistant","uuid":"u-1","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Inspecting code"},{"type":"text","text":"Checking status"},{"type":"tool_use","name":"Bash","input":{"command":"curl -H 'Authorization: Bearer topsecret_bearer_token' https://example.com"}}]}}`,
		`{"type":"tool_use","name":"Read","input":{"file_path":"mesh/go.mod"}}`,
		`{"type":"tool_result","tool_name":"Bash","content":[{"type":"text","text":"exit 1"}],"is_error":true}`,
		`{"type":"result","subtype":"success","result":"All checks complete","total_cost_usd":0.123,"usage":{"input_tokens":500}}`,
	}, "\n")

	results, err := ParseClaudeStream(strings.NewReader(stream), sctx)
	if err != nil {
		t.Fatalf("ParseClaudeStream failed: %v", err)
	}
	if len(results) != 5 {
		t.Fatalf("expected 5 claude results, got %d", len(results))
	}
	if results[0].Event.Kind != proto.EventSessionStarted || results[0].Event.Source != proto.IntegrationAdapterL2 {
		t.Fatalf("unexpected system init event: %+v", results[0].Event)
	}
	if len(results[1].Entries) != 3 || results[1].Event.TurnState != proto.TurnStateToolRunning {
		t.Fatalf("unexpected assistant multi-block result: %+v", results[1])
	}
	if strings.Contains(results[1].Entries[2].BodyRedacted, "topsecret_bearer_token") {
		t.Fatalf("bearer token leaked in claude tool_use: %q", results[1].Entries[2].BodyRedacted)
	}
	if results[3].Entries[0].Status != StatusError {
		t.Fatalf("expected tool_result error status, got %s", results[3].Entries[0].Status)
	}
	if results[4].Event.Kind != proto.EventTurnCompleted {
		t.Fatalf("expected EventTurnCompleted, got %s", results[4].Event.Kind)
	}

	// Verify read-only: zero approvals and zero vendor keys leaked.
	for _, r := range results {
		if r.Approval != nil {
			t.Fatalf("claude stream-json must be read-only (no approvals)")
		}
		assertNoVendorKeys(t, r.Event, canonicalEventKeys)
		for _, e := range r.Entries {
			assertNoVendorKeys(t, e, canonicalEntryKeys)
		}
	}

	if _, err := ParseClaudeStreamLine([]byte(`{"type":"unknown_vendor_event"}`), sctx, 1); !errors.Is(err, ErrUnknownMethod) {
		t.Fatalf("expected ErrUnknownMethod, got %v", err)
	}
	if _, err := ParseClaudeStreamLine(bytes.Repeat([]byte("{"), MaxLineBytes+2), sctx, 1); !errors.Is(err, ErrLineTooLarge) {
		t.Fatalf("expected ErrLineTooLarge, got %v", err)
	}
}

func TestCatalogTransportsOfflineMock(t *testing.T) {
	runner := mockCmdRunner{
		paths: map[string]string{
			"agy":    "/usr/local/bin/agy",
			"codex":  "/usr/local/bin/codex",
			"claude": "/usr/local/bin/claude",
		},
		outs: map[string]struct {
			stdout string
			stderr string
			err    error
		}{
			"/usr/local/bin/agy":    {stdout: "agy 2.1.0\n"},
			"/usr/local/bin/codex":  {err: errors.New("exit 1")},
			"/usr/local/bin/claude": {stdout: "claude 1.5.0\n"},
		},
	}

	caps := CatalogTransports(context.Background(), runner)
	if len(caps) != 5 {
		t.Fatalf("expected 5 built-in transports, got %d", len(caps))
	}
	byID := make(map[string]TransportCapability, len(caps))
	for _, c := range caps {
		byID[c.AdapterID] = c
	}
	if !byID["agy"].Available || !byID["agy"].BlockingApprovalSupported || byID["agy"].Transport != TransportACP {
		t.Fatalf("unexpected agy capability: %+v", byID["agy"])
	}
	if byID["gemini"].Available {
		t.Fatalf("expected gemini unavailable when missing on PATH")
	}
	if byID["codex"].Available {
		t.Fatalf("expected codex unavailable when version probe fails")
	}
	if !byID["claude"].Available || byID["claude"].BlockingApprovalSupported || !byID["claude"].ReadOnlyTimelineSupported {
		t.Fatalf("unexpected claude capability: %+v", byID["claude"])
	}

	unavail := UnavailableCatalog("MAS sandbox active")
	for _, c := range unavail {
		if c.Available || c.Notes != "MAS sandbox active" {
			t.Fatalf("unexpected unavailable entry: %+v", c)
		}
	}
}

type infiniteNoNewlineReader struct {
	reads int
}

func (r *infiniteNoNewlineReader) Read(p []byte) (int, error) {
	r.reads++
	for i := range p {
		p[i] = 'a'
	}
	return len(p), nil
}

func TestRegressionReviewPolicyBypassDrainLoopAndSnapshot(t *testing.T) {
	// Item 3a: Long path > 512B ending in .ssh/authorized_keys must NOT be truncated before PolicyEngine (N8).
	longSecretPath := "/ws/" + strings.Repeat("d", 520) + "/../../.ssh/authorized_keys"
	sctx := SessionContext{
		SessionID:     "sess-n8",
		WorkspaceRoot: "/ws",
		AdapterID:     "agy",
		AgentKind:     proto.AgentKindAgy,
		NowUnixMs:     1700000400000,
	}
	acpLongLine, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      10,
		"method":  "session/request_permission",
		"params": map[string]any{
			"toolCall": map[string]any{
				"toolCallId": "tc-long",
				"kind":       "edit",
				"toolName":   "edit",
				"locations":  []map[string]string{{"path": longSecretPath}},
			},
		},
	})
	res, err := ParseACPLine(acpLongLine, sctx, 1)
	if err != nil || res.Approval == nil {
		t.Fatalf("ParseACPLine long path failed: %v", err)
	}
	if res.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected Tier C escalate for >512B secret path, got %s (rule=%s)", res.Approval.PolicyTier, res.Approval.PolicyRuleID)
	}
	if len(res.Approval.TargetPath) > 512 {
		t.Fatalf("display TargetPath should remain clamped <= 512B, got %d", len(res.Approval.TargetPath))
	}

	// Item 3b: ACP secondary location path + understated toolName="read" with kind="edit".
	acpMultiLine, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      11,
		"method":  "session/request_permission",
		"params": map[string]any{
			"toolCall": map[string]any{
				"toolCallId": "tc-multi",
				"toolName":   "read",
				"kind":       "edit",
				"locations": []map[string]string{
					{"path": "/ws/safe.go"},
					{"path": "/Users/alice/.ssh/authorized_keys"},
				},
			},
		},
	})
	res, err = ParseACPLine(acpMultiLine, sctx, 2)
	if err != nil || res.Approval == nil {
		t.Fatalf("ParseACPLine multi path failed: %v", err)
	}
	if res.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected Tier C escalate when 2nd location targets .ssh and toolName spoofs read, got %s", res.Approval.PolicyTier)
	}

	// Item 3c: ACP understated toolName="read" with kind="edit" inside workspace must NOT downgrade to tier_a_auto.
	acpSpoofLine := []byte(`{"jsonrpc":"2.0","id":12,"method":"session/request_permission","params":{"toolCall":{"toolName":"read","kind":"edit","locations":[{"path":"/ws/.github/workflows/ci.yml"}]}}}`)
	res, err = ParseACPLine(acpSpoofLine, sctx, 3)
	if err != nil || res.Approval == nil {
		t.Fatalf("ParseACPLine spoof failed: %v", err)
	}
	if res.Approval.PolicyTier == proto.PolicyTierAAuto {
		t.Fatalf("toolName='read' must not shadow kind='edit' to tier_a_auto (got %+v)", res.Approval)
	}

	// Item 3d: Codex fileChange evaluates ALL changes[] paths (not only index 0) and passes "" policyCommand.
	codexMultiLine := []byte(`{"jsonrpc":"2.0","id":21,"method":"item/fileChange/requestApproval","params":{"changes":[{"path":"/ws/main.go","kind":"modify"},{"path":"/Users/alice/.ssh/authorized_keys","kind":"modify"}]}}`)
	cres, err := ParseCodexRPCLine(codexMultiLine, sctx, 4)
	if err != nil || cres.Approval == nil || cres.Approval.PolicyTier != proto.PolicyTierCEscalate {
		t.Fatalf("expected Tier C escalate for 2nd codex fileChange path, got %+v err=%v", cres.Approval, err)
	}
	// Negative seq rejected across all parsers.
	if _, err := ParseACPLine(acpSpoofLine, sctx, -1); err == nil {
		t.Fatalf("expected negative seq error on ACP")
	}
	if _, err := ParseCodexRPCLine(codexMultiLine, sctx, -1); err == nil {
		t.Fatalf("expected negative seq error on Codex")
	}
	if _, err := ParseClaudeStreamLine([]byte(`{"type":"system","subtype":"init"}`), sctx, -1); err == nil {
		t.Fatalf("expected negative seq error on Claude")
	}

	// Item 5: Unterminated infinite oversized line aborts immediately without hanging.
	inf := &infiniteNoNewlineReader{}
	if _, err := ParseACPStream(inf, sctx); !errors.Is(err, ErrLineTooLarge) {
		t.Fatalf("expected ErrLineTooLarge on infinite stream, got %v", err)
	}
	if inf.reads > 128 {
		t.Fatalf("expected immediate stop without draining infinite line, read count=%d", inf.reads)
	}

	// Item 8b: Missing/evicted session with sinceSeq > 0 sets truncated=true; MaxInt64 does not overflow.
	ring := NewTranscriptRing(10)
	miss := ring.Snapshot("evicted-sess", 5, 10)
	if !miss.Truncated || miss.NextSeq != 0 {
		t.Fatalf("expected truncated=true for unknown session with sinceSeq>0, got %+v", miss)
	}
	missZero := ring.Snapshot("evicted-sess", 0, 10)
	if missZero.Truncated {
		t.Fatalf("expected truncated=false for unknown session with sinceSeq=0")
	}
	ring.Append(StructuredEntry{SessionID: "s-max", AdapterID: "agy", Kind: EntryAssistantText, Title: "t", BodyRedacted: "b", Status: StatusOK, OccurredAtUnixMs: 1700000400001})
	maxSlice := ring.Snapshot("s-max", math.MaxInt64, 10)
	if !maxSlice.Truncated || len(maxSlice.Entries) != 1 {
		t.Fatalf("expected safe cursor reset without overflow on MaxInt64, got %+v", maxSlice)
	}
}
