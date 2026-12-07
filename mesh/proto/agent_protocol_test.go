package proto

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestEvaluateCompat(t *testing.T) {
	cases := []struct {
		local  string
		remote string
		want   CompatResult
	}{
		{"1.0", "1.0", Compatible},
		{"1.0.0", "1.0.4", Compatible},
		{"1.2", "1.2", Compatible},
		{"1.0", "1.1", Degraded},
		{"1.3", "1.0", Degraded},
		{"1.0", "2.0", UpgradeRequired},
		{"2.0", "1.9", UpgradeRequired},
		{"", "1.0", UpgradeRequired},
		{"1.0", "", UpgradeRequired},
		{"v1.0", "1.0", UpgradeRequired},
		{"1", "1.0", UpgradeRequired},
		{"1.0.0.1", "1.0", UpgradeRequired},
		{"1.-1", "1.0", UpgradeRequired},
		{"1.a", "1.0", UpgradeRequired},
	}
	for _, tc := range cases {
		got := EvaluateCompat(tc.local, tc.remote)
		if got != tc.want {
			t.Errorf("EvaluateCompat(%q, %q) = %q, want %q", tc.local, tc.remote, got, tc.want)
		}
		if !got.Valid() {
			t.Errorf("CompatResult %q reported invalid", got)
		}
	}
}

func TestEvaluateHandshake(t *testing.T) {
	local := DefaultProtocolHandshake("macos", "1.0.0", "approvals", "events")
	if err := local.Validate(); err != nil {
		t.Fatalf("DefaultProtocolHandshake invalid: %v", err)
	}
	if local.ProtocolVersion != AgentProtocolVersion || local.MinProtocolVersion != ClientMinProtocolVersion {
		t.Fatalf("unexpected default versions: %+v", local)
	}

	remoteSame := ProtocolHandshake{ProtocolVersion: "1.0", MinProtocolVersion: "1.0"}
	if got := EvaluateHandshake(local, remoteSame); got != Compatible {
		t.Fatalf("got %q, want %q", got, Compatible)
	}

	remoteNewerMinor := ProtocolHandshake{ProtocolVersion: "1.2", MinProtocolVersion: "1.0"}
	if got := EvaluateHandshake(local, remoteNewerMinor); got != Degraded {
		t.Fatalf("got %q, want %q", got, Degraded)
	}

	remoteRequiresNewer := ProtocolHandshake{ProtocolVersion: "1.2", MinProtocolVersion: "1.1"}
	if got := EvaluateHandshake(local, remoteRequiresNewer); got != UpgradeRequired {
		t.Fatalf("got %q, want %q", got, UpgradeRequired)
	}

	invalidMin := ProtocolHandshake{ProtocolVersion: "1.0", MinProtocolVersion: "1.2"}
	if err := invalidMin.Validate(); err == nil {
		t.Fatal("expected error when minProtocolVersion > protocolVersion")
	}
	if got := EvaluateHandshake(local, invalidMin); got != UpgradeRequired {
		t.Fatalf("invalid remote handshake got %q, want %q", got, UpgradeRequired)
	}
}

func TestCanonicalEventKindsAndEnums(t *testing.T) {
	kinds := CanonicalAgentEventKinds()
	if len(kinds) != 6 {
		t.Fatalf("expected strictly 6 canonical event kinds, got %d: %v", len(kinds), kinds)
	}
	seen := map[AgentEventKind]bool{}
	for _, k := range kinds {
		if !k.Valid() {
			t.Errorf("kind %q should be valid", k)
		}
		if seen[k] {
			t.Errorf("duplicate kind %q", k)
		}
		seen[k] = true
	}
	if AgentEventKind("permission.custom").Valid() {
		t.Error("non-canonical event kind should be invalid")
	}

	// Verify slice returned is defensive copy.
	kinds[0] = "mutated"
	if CanonicalAgentEventKinds()[0] != EventSessionStarted {
		t.Error("CanonicalAgentEventKinds returned shared slice")
	}

	for _, ak := range []AgentKind{AgentKindNone, AgentKindClaude, AgentKindCodex, AgentKindGemini, AgentKindAgy, AgentKindOpenCode, AgentKindOther} {
		if !ak.Valid() {
			t.Errorf("AgentKind %q invalid", ak)
		}
	}
	if AgentKind("unknown").Valid() {
		t.Error("unknown AgentKind should be invalid")
	}

	for _, tier := range []IntegrationTier{IntegrationAdapterL1, IntegrationAdapterL2, IntegrationProbeL3} {
		if !tier.Valid() {
			t.Errorf("IntegrationTier %q invalid", tier)
		}
	}
	if IntegrationTier("raw").Valid() {
		t.Error("invalid IntegrationTier accepted")
	}

	for _, ts := range []TurnState{TurnStateNone, TurnStateIdle, TurnStateThinking, TurnStateToolRunning, TurnStateWaitingApproval, TurnStateWaitingInput, TurnStateTurnDone, TurnStateError} {
		if !ts.Valid() {
			t.Errorf("TurnState %q invalid", ts)
		}
	}
	if TurnState("busy").Valid() {
		t.Error("invalid TurnState accepted")
	}

	if RiskLow.Rank() >= RiskMedium.Rank() || RiskMedium.Rank() >= RiskHigh.Rank() || RiskHigh.Rank() >= RiskCritical.Rank() {
		t.Error("risk level ranks are not strictly increasing")
	}
	if RiskLevel("bogus").Rank() != 0 {
		t.Error("invalid risk level rank should be 0")
	}

	if ApprovalPending.IsTerminal() {
		t.Error("pending must not be terminal")
	}
	for _, st := range []ApprovalStatus{ApprovalAutoApproved, ApprovalApproved, ApprovalDenied, ApprovalExpired, ApprovalSuperseded} {
		if !st.Valid() || !st.IsTerminal() {
			t.Errorf("status %q must be valid and terminal", st)
		}
	}

	for _, src := range []DecisionSource{DecisionAutoPolicy, DecisionUserMac, DecisionUserMobile, DecisionTimeoutDeny} {
		if !src.Valid() {
			t.Errorf("DecisionSource %q invalid", src)
		}
	}
	for _, pt := range []PolicyTier{PolicyTierAAuto, PolicyTierBAsk, PolicyTierCEscalate} {
		if !pt.Valid() {
			t.Errorf("PolicyTier %q invalid", pt)
		}
	}
	for _, sc := range []ApprovalScope{ApprovalScopeOnce, ApprovalScopeWorkspace} {
		if !sc.Valid() {
			t.Errorf("ApprovalScope %q invalid", sc)
		}
	}
}

func TestAgentEventAndApprovalValidation(t *testing.T) {
	now := int64(1760000000000)
	env := &ApprovalEnvelope{
		ApprovalID:             "apr-1",
		SessionID:              "sess-1",
		WorkspaceID:            "ws-1",
		NodeID:                 "node-local",
		AgentKind:              AgentKindClaude,
		ToolName:               "Bash",
		ActionKind:             "shell",
		CommandPreviewRedacted: "go test ./...",
		TargetPath:             "/repo",
		RiskLevel:              RiskLow,
		PolicyTier:             PolicyTierAAuto,
		PolicyRuleID:           "builtin.tier_a.test",
		Status:                 ApprovalPending,
		CreatedAtUnixMs:        now,
		ExpiresAtUnixMs:        now + DefaultApprovalTTLMs,
	}
	if err := env.Validate(); err != nil {
		t.Fatalf("valid envelope failed: %v", err)
	}

	ev := AgentEvent{
		EventID:          "ev-1",
		SessionID:        "sess-1",
		WorkspaceID:      "ws-1",
		NodeID:           "node-local",
		Seq:              1,
		Kind:             EventApprovalRequested,
		AgentKind:        AgentKindClaude,
		Source:           IntegrationAdapterL1,
		TurnState:        TurnStateWaitingApproval,
		SummaryRedacted:  "Run go test",
		OccurredAtUnixMs: now,
		Approval:         env,
	}
	if err := ev.Validate(); err != nil {
		t.Fatalf("valid approval.requested event failed: %v", err)
	}

	// JSON round-trip.
	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal failed: %v", err)
	}
	var decoded AgentEvent
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal failed: %v", err)
	}
	if err := decoded.Validate(); err != nil {
		t.Fatalf("round-tripped event invalid: %v", err)
	}
	if decoded.Approval == nil || decoded.Approval.ApprovalID != "apr-1" {
		t.Fatalf("round-trip lost approval: %+v", decoded)
	}

	// Missing approval on approval.requested.
	bad := ev
	bad.Approval = nil
	if err := bad.Validate(); err == nil {
		t.Error("expected error for missing approval on approval.requested")
	}

	// Approval attached to non-approval event.
	bad = ev
	bad.Kind = EventTurnWorking
	if err := bad.Validate(); err == nil {
		t.Error("expected error when approval is attached to turn.working")
	}

	// approval.resolved with pending status.
	bad = ev
	bad.Kind = EventApprovalResolved
	if err := bad.Validate(); err == nil {
		t.Error("expected error for approval.resolved with pending status")
	}

	// Session mismatch.
	mismatchEnv := *env
	mismatchEnv.SessionID = "sess-other"
	bad = ev
	bad.Approval = &mismatchEnv
	if err := bad.Validate(); err == nil {
		t.Error("expected error for approval.sessionId mismatch")
	}

	// Pending with DecisionSource set.
	badEnv := *env
	badEnv.DecisionSource = DecisionUserMac
	if err := badEnv.Validate(); err == nil {
		t.Error("expected error for pending envelope with decisionSource")
	}

	// Terminal without DecisionSource.
	badEnv = *env
	badEnv.Status = ApprovalApproved
	if err := badEnv.Validate(); err == nil {
		t.Error("expected error for approved envelope without decisionSource")
	}

	// Valid terminal resolved event.
	resolvedEnv := *env
	resolvedEnv.Status = ApprovalAutoApproved
	resolvedEnv.DecisionSource = DecisionAutoPolicy
	resolvedEv := ev
	resolvedEv.EventID = "ev-2"
	resolvedEv.Seq = 2
	resolvedEv.Kind = EventApprovalResolved
	resolvedEv.TurnState = TurnStateToolRunning
	resolvedEv.Approval = &resolvedEnv
	if err := resolvedEv.Validate(); err != nil {
		t.Fatalf("valid approval.resolved event failed: %v", err)
	}

	// AgentKindNone forbidden on approval envelope.
	badEnv = *env
	badEnv.AgentKind = AgentKindNone
	if err := badEnv.Validate(); err == nil {
		t.Error("expected error for AgentKindNone in approval envelope")
	}

	// ExpiresAt < CreatedAt.
	badEnv = *env
	badEnv.ExpiresAtUnixMs = badEnv.CreatedAtUnixMs - 1
	if err := badEnv.Validate(); err == nil {
		t.Error("expected error when expiresAtUnixMs < createdAtUnixMs")
	}

	// Invalid UTF-8.
	badEvUTF8 := AgentEvent{
		EventID:          "ev-3",
		SessionID:        "sess-1",
		Seq:              3,
		Kind:             EventTurnCompleted,
		AgentKind:        AgentKindCodex,
		Source:           IntegrationAdapterL2,
		TurnState:        TurnStateTurnDone,
		SummaryRedacted:  string([]byte{0xff, 0xfe}),
		OccurredAtUnixMs: now,
	}
	if err := badEvUTF8.Validate(); err == nil {
		t.Error("expected error for invalid UTF-8 summaryRedacted")
	}
}

func TestApprovalDecisionValidation(t *testing.T) {
	now := int64(1760000000000)
	d := ApprovalDecision{
		ApprovalID:      "apr-1",
		Allow:           true,
		Source:          DecisionUserMobile,
		DecidedAtUnixMs: now,
	}
	if err := d.Validate(); err != nil {
		t.Fatalf("valid decision failed: %v", err)
	}
	if d.EffectiveScope() != ApprovalScopeOnce {
		t.Fatalf("expected default scope once, got %q", d.EffectiveScope())
	}

	timeoutAllow := d
	timeoutAllow.Source = DecisionTimeoutDeny
	if err := timeoutAllow.Validate(); err == nil {
		t.Fatal("expected error for timeout_deny with Allow=true")
	}

	badScope := d
	badScope.Scope = ApprovalScope("global")
	if err := badScope.Validate(); err == nil {
		t.Fatal("expected error for invalid scope")
	}
}

func TestRedactPreview(t *testing.T) {
	cases := []struct {
		name     string
		input    string
		maxRunes int
		mustNot  []string
		mustHave []string
	}{
		{
			name:     "bearer and basic headers",
			input:    "curl -H 'Authorization: Bearer topSecretToken123456' -H 'Proxy-Authorization: Basic dXNlcjpwYXNz' https://api.example.com",
			mustNot:  []string{"topSecretToken123456", "dXNlcjpwYXNz"},
			mustHave: []string{"Bearer [REDACTED]", "Basic [REDACTED]", "https://api.example.com"},
		},
		{
			name:     "api key prefixes",
			input:    "OPENAI=sk-proj-abcdef1234567890 GH=ghp_1234567890abcdef123456 AWS=AKIAIOSFODNN7EXAMPLE",
			mustNot:  []string{"sk-proj-abcdef1234567890", "ghp_1234567890abcdef123456", "AKIAIOSFODNN7EXAMPLE"},
			mustHave: []string{"[REDACTED]"},
		},
		{
			name:     "password and secret key-value",
			input:    `env password="my s3cr3t pass" api_key=abc123token token:'xyz987' run`,
			mustNot:  []string{"my s3cr3t pass", "abc123token", "xyz987"},
			mustHave: []string{"password=[REDACTED]", "api_key=[REDACTED]", "token:[REDACTED]"},
		},
		{
			name:     "prefixed env secret keys",
			input:    `AIRTTY_HOOK_TOKEN=hookTok99 GITHUB_TOKEN=ghTok88 DB_PASSWORD="p@ss word" AWS_SECRET_ACCESS_KEY=myAwsSecretValue123 X-API-KEY: hdrVal`,
			mustNot:  []string{"hookTok99", "ghTok88", "p@ss word", "myAwsSecretValue123", "hdrVal"},
			mustHave: []string{"AIRTTY_HOOK_TOKEN=[REDACTED]", "GITHUB_TOKEN=[REDACTED]", "DB_PASSWORD=[REDACTED]", "AWS_SECRET_ACCESS_KEY=[REDACTED]", "X-API-KEY: [REDACTED]"},
		},
		{
			name:     "url userinfo credentials and token-only url",
			input:    "git clone https://alice:supersecret@github.com/org/repo.git && curl https://patTokenSecret99@api.example.com/v1",
			mustNot:  []string{"supersecret", "alice:supersecret", "patTokenSecret99"},
			mustHave: []string{"https://[REDACTED]@github.com/org/repo.git", "https://[REDACTED]@api.example.com/v1"},
		},
		{
			name:     "slash-bearing aws secret access key",
			input:    "key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY end",
			mustNot:  []string{"wJalrXUtnFEMI", "bPxRfiCYEXAMPLEKEY"},
			mustHave: []string{"key [REDACTED] end"},
		},
		{
			name:     "jwt and pem block",
			input:    "jwt=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.signaturePartHere -----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----",
			mustNot:  []string{"signaturePartHere", "MIIEowIBAAKCAQEA"},
			mustHave: []string{"[REDACTED]"},
		},
		{
			name:     "long high-entropy secret scrubbed",
			input:    "export FOO=AbCdEf0123456789GhIjKlMnOpQrStUv+WxYz==",
			mustNot:  []string{"AbCdEf0123456789GhIjKlMnOpQrStUv"},
			mustHave: []string{"[REDACTED]"},
		},
		{
			name:     "ordinary path and git sha preserved",
			input:    "cat /Users/alice/workspace/airtty/mesh/proto/agent_protocol.go # commit 0123456789abcdef0123456789abcdef01234567",
			mustHave: []string{"/Users/alice/workspace/airtty/mesh/proto/agent_protocol.go", "0123456789abcdef0123456789abcdef01234567"},
		},
		{
			name:     "control chars and ansi escapes stripped",
			input:    "\x1b[31merror\x1b[0m\x00\x07\tline1\r\nline2\x1b]0;title\x07",
			mustNot:  []string{"\x1b", "\x00", "\x07", "\r", "\n"},
			mustHave: []string{"error line1 line2"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := RedactPreview(tc.input, tc.maxRunes)
			if !utf8.ValidString(got) {
				t.Fatalf("output is not valid UTF-8: %q", got)
			}
			for _, bad := range tc.mustNot {
				if strings.Contains(got, bad) {
					t.Errorf("output leaked %q: %q", bad, got)
				}
			}
			for _, want := range tc.mustHave {
				if !strings.Contains(got, want) {
					t.Errorf("output missing %q: %q", want, got)
				}
			}
		})
	}

	// UTF-8 rune-boundary truncation on CJK + emoji.
	multi := "审批请求：执行单元测试🚀🔥✅继续运行更多内容"
	trunc := RedactPreview(multi, 10)
	if !utf8.ValidString(trunc) {
		t.Fatalf("truncated string invalid UTF-8: %q", trunc)
	}
	if rc := utf8.RuneCountInString(trunc); rc != 10 {
		t.Fatalf("expected 10 runes, got %d (%q)", rc, trunc)
	}
	if !strings.HasSuffix(trunc, "…") {
		t.Fatalf("expected ellipsis suffix, got %q", trunc)
	}

	// Single-rune limit.
	one := RedactPreview("你好世界", 1)
	if one != "你" {
		t.Fatalf("expected single rune '你', got %q", one)
	}

	// Invalid UTF-8 bytes dropped cleanly.
	invalid := string([]byte{'o', 'k', 0xff, 0xfe, '!'})
	if got := RedactPreview(invalid, 20); got != "ok!" {
		t.Fatalf("expected 'ok!', got %q", got)
	}
}

func TestTwoLayerIsolationNoVendorFields(t *testing.T) {
	data, err := os.ReadFile("agent_protocol.go")
	if err != nil {
		t.Fatalf("read agent_protocol.go: %v", err)
	}
	src := string(data)
	forbidden := []string{
		"updatedInput",
		"permission.asked",
		"protojson",
		"60000ms",
		"requestID",
		"hooks.json",
		"BeforeTool",
		"PermissionRequest",
		"PreToolUse",
	}
	for _, token := range forbidden {
		if strings.Contains(src, token) {
			t.Errorf("agent_protocol.go must not contain vendor-specific token %q", token)
		}
	}
}
