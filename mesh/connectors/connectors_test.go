package connectors

import (
	"encoding/json"
	"errors"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestSlackSignatureVerificationAndReplay(t *testing.T) {
	secret := "slack-signing-secret-test-0123456789"
	now := time.Unix(1700001000, 0).UTC()
	ts := strconv.FormatInt(now.Unix()-60, 10)
	body := []byte(`{"type":"url_verification","challenge":"abc123"}`)
	sig := ComputeSlackSignature(secret, ts, body)

	if err := VerifySlackSignature(secret, ts, sig, body, now); err != nil {
		t.Fatalf("expected valid Slack signature, got %v", err)
	}
	// Exact boundary (300s) allowed; 301s stale or future rejected.
	ts300 := strconv.FormatInt(now.Unix()-300, 10)
	if err := VerifySlackSignature(secret, ts300, ComputeSlackSignature(secret, ts300, body), body, now); err != nil {
		t.Fatalf("expected 300s boundary allowed, got %v", err)
	}
	tsStale := strconv.FormatInt(now.Unix()-301, 10)
	if err := VerifySlackSignature(secret, tsStale, ComputeSlackSignature(secret, tsStale, body), body, now); !errors.Is(err, ErrTimestampReplay) {
		t.Fatalf("expected ErrTimestampReplay for stale ts, got %v", err)
	}
	tsFuture := strconv.FormatInt(now.Unix()+301, 10)
	if err := VerifySlackSignature(secret, tsFuture, ComputeSlackSignature(secret, tsFuture, body), body, now); !errors.Is(err, ErrTimestampReplay) {
		t.Fatalf("expected ErrTimestampReplay for future ts, got %v", err)
	}
	// Tampered body.
	if err := VerifySlackSignature(secret, ts, sig, []byte(`{"type":"url_verification","challenge":"tampered"}`), now); !errors.Is(err, ErrInvalidSignature) {
		t.Fatalf("expected ErrInvalidSignature on tampered body, got %v", err)
	}
	// Wrong prefix.
	wrongPrefix := "sha256=" + strings.TrimPrefix(sig, "v0=")
	if err := VerifySlackSignature(secret, ts, wrongPrefix, body, now); !errors.Is(err, ErrInvalidSignature) {
		t.Fatalf("expected ErrInvalidSignature on wrong prefix, got %v", err)
	}
	// Missing secret.
	if err := VerifySlackSignature("", ts, sig, body, now); !errors.Is(err, ErrSecretMissing) {
		t.Fatalf("expected ErrSecretMissing, got %v", err)
	}
	// Non-numeric or whitespace-padded timestamp rejected.
	if err := VerifySlackSignature(secret, "not-a-ts", sig, body, now); !errors.Is(err, ErrInvalidTimestamp) {
		t.Fatalf("expected ErrInvalidTimestamp, got %v", err)
	}
	if err := VerifySlackSignature(secret, " "+ts, sig, body, now); !errors.Is(err, ErrInvalidTimestamp) {
		t.Fatalf("expected leading whitespace timestamp rejected, got %v", err)
	}
	if err := VerifySlackSignature(secret, ts+" ", sig, body, now); !errors.Is(err, ErrInvalidTimestamp) {
		t.Fatalf("expected trailing whitespace timestamp rejected, got %v", err)
	}
}

func TestSlackEventParsingReadOnlyAndApprovalBypassBlock(t *testing.T) {
	// url_verification
	ev, err := ParseSlackEvent("application/json", []byte(`{"type":"url_verification","challenge":"tok-xyz"}`))
	if err != nil || ev.Kind != SlackURLVerification || ev.Challenge != "tok-xyz" || !ev.ReadOnly {
		t.Fatalf("unexpected url_verification: %+v err=%v", ev, err)
	}

	// Slash command /airtty triage node-1 token=sk-proj-secret1234567890
	form := url.Values{}
	form.Set("command", "/airtty")
	form.Set("text", "triage node-1 api_key=sk-proj-secret1234567890")
	form.Set("team_id", "T1")
	form.Set("user_id", "U1")
	ev, err = ParseSlackEvent("application/x-www-form-urlencoded", []byte(form.Encode()))
	if err != nil || ev.Kind != SlackSlashCommand || ev.Command != "triage" || !ev.ReadOnly {
		t.Fatalf("unexpected slash triage: %+v err=%v", ev, err)
	}
	if strings.Contains(ev.TargetArg, "sk-proj-secret1234567890") {
		t.Fatalf("secret leaked in slash arg: %q", ev.TargetArg)
	}

	// Slash command approval bypass MUST be rejected (including trailing args).
	for _, bad := range []string{"approve gate-1", "allow all", "gate approve gate-1", "gate gate-123 approve", "triage node-1 override", "deny gate-1", "resolve gate-1"} {
		f := url.Values{"command": {"/airtty"}, "text": {bad}}
		if _, err := ParseSlackEvent("application/x-www-form-urlencoded", []byte(f.Encode())); !errors.Is(err, ErrApprovalBypassForbidden) {
			t.Fatalf("expected ErrApprovalBypassForbidden for %q, got %v", bad, err)
		}
	}

	// Interactive read-only action allowed.
	interForm := url.Values{"payload": {`{"type":"block_actions","user":{"id":"U1"},"team":{"id":"T1"},"actions":[{"action_id":"view_triage","value":"inc-42"}]}`}}
	ev, err = ParseSlackEvent("application/x-www-form-urlencoded", []byte(interForm.Encode()))
	if err != nil || ev.Kind != SlackInteractiveAction || ev.ActionID != "view_triage" {
		t.Fatalf("unexpected interactive event: %+v err=%v", ev, err)
	}

	// Interactive approval bypass MUST be rejected (both action_id and name even when action_id looks safe).
	for _, payload := range []string{
		`{"type":"block_actions","actions":[{"action_id":"approve_gate","value":"gate-9"}]}`,
		`{"type":"block_actions","actions":[{"action_id":"view_gate","name":"approve_action","value":"gate-9"}]}`,
	} {
		evilInter := url.Values{"payload": {payload}}
		if _, err := ParseSlackEvent("application/x-www-form-urlencoded", []byte(evilInter.Encode())); !errors.Is(err, ErrApprovalBypassForbidden) {
			t.Fatalf("expected ErrApprovalBypassForbidden for interactive %s, got %v", payload, err)
		}
	}

	// HTTPS DeepLink with query-string secret must be redacted, and backticks rejected.
	httpsCard, err := BuildSlackBlockKitSummary(SlackSummaryInput{
		Title:    "Alert",
		Summary:  "ok",
		DeepLink: "https://app.example.com/view?token=sk-proj-secretquery1234567890",
	})
	if err != nil {
		t.Fatalf("BuildSlackBlockKitSummary https link failed: %v", err)
	}
	if strings.Contains(string(httpsCard), "sk-proj-secretquery1234567890") {
		t.Fatalf("HTTPS DeepLink query secret leaked: %s", string(httpsCard))
	}
	if got := sanitizeDeepLink("https://app.example.com/`inject`"); got != "" {
		t.Fatalf("expected backtick deep link rejected, got %q", got)
	}

	// Block Kit redaction.
	card, err := BuildSlackBlockKitSummary(SlackSummaryInput{
		Title:    "CPU Alert",
		NodeID:   "prod-1",
		Status:   "triaged",
		Summary:  "Saw Authorization: Bearer my_secret_token_987654321",
		Details:  []string{"token=ghp_1234567890abcdef123456"},
		DeepLink: "airtty://aiops/card-1",
	})
	if err != nil {
		t.Fatalf("BuildSlackBlockKitSummary failed: %v", err)
	}
	if strings.Contains(string(card), "my_secret_token_987654321") || strings.Contains(string(card), "ghp_1234567890abcdef123456") {
		t.Fatalf("secret leaked in Slack Block Kit output: %s", string(card))
	}
	var decoded map[string]any
	if err := json.Unmarshal(card, &decoded); err != nil {
		t.Fatalf("invalid Block Kit JSON: %v", err)
	}
}

func TestLinearSignatureWebhookAndCommentRedaction(t *testing.T) {
	secret := "linear-webhook-secret-0123456789"
	now := time.Unix(1700002000, 0).UTC()
	tsMs := now.Add(-120 * time.Second).UnixMilli()
	body := []byte(`{"action":"create","type":"Comment","organizationId":"org-1","webhookId":"wh-1","webhookTimestamp":` + strconv.FormatInt(tsMs, 10) + `,"data":{"id":"c-1","body":"Please @airtty triage prod-node token=ghp_abcdef1234567890abcdef","issue":{"id":"iss-1","identifier":"AIR-42","title":"High load"}}}`)
	sig := ComputeLinearSignature(secret, body)

	if err := VerifyLinearSignature(secret, sig, body, tsMs, now); err != nil {
		t.Fatalf("expected valid Linear signature, got %v", err)
	}
	if err := VerifyLinearSignature(secret, "sha256="+sig, body, tsMs, now); !errors.Is(err, ErrInvalidSignature) {
		t.Fatalf("expected prefixed Linear signature rejected, got %v", err)
	}
	if err := VerifyLinearSignature(secret, sig, append(body, ' '), tsMs, now); !errors.Is(err, ErrInvalidSignature) {
		t.Fatalf("expected tampered Linear body rejected, got %v", err)
	}
	if err := VerifyLinearSignature(secret, sig, body, now.Add(-305*time.Second).UnixMilli(), now); !errors.Is(err, ErrTimestampReplay) {
		t.Fatalf("expected stale Linear timestamp rejected, got %v", err)
	}
	if err := VerifyLinearSignature(secret, sig, body, now.Add(305*time.Second).UnixMilli(), now); !errors.Is(err, ErrTimestampReplay) {
		t.Fatalf("expected future Linear timestamp rejected, got %v", err)
	}

	parsed, err := ParseLinearWebhook(body)
	if err != nil {
		t.Fatalf("ParseLinearWebhook failed: %v", err)
	}
	if !parsed.MentionsTriage || parsed.IssueIdentifier != "AIR-42" || !parsed.ReadOnly {
		t.Fatalf("unexpected parsed Linear webhook: %+v", parsed)
	}
	if strings.Contains(parsed.BodyRedacted, "ghp_abcdef1234567890abcdef") || strings.Contains(parsed.TriageArgsRedacted, "ghp_abcdef1234567890abcdef") {
		t.Fatalf("secret leaked in parsed Linear webhook: %+v", parsed)
	}

	// Reject approval bypass mentions including Markdown wrapping, colons, and `gate approve`.
	for _, txt := range []string{
		"@airtty approve gate-1",
		"**@airtty approve** gate-1",
		"[@airtty approve]",
		`"@airtty approve"`,
		"@airtty: approve gate-1",
		"@airtty gate approve gate-1",
	} {
		bypass, _ := json.Marshal(map[string]any{
			"action": "create", "type": "Comment", "webhookTimestamp": tsMs,
			"data": map[string]string{"id": "c-2", "body": txt},
		})
		if _, err := ParseLinearWebhook(bypass); !errors.Is(err, ErrApprovalBypassForbidden) {
			t.Fatalf("expected ErrApprovalBypassForbidden for %q, got %v", txt, err)
		}
	}

	// Issue comment builder redaction.
	comment, err := BuildLinearCommentPayload(LinearCommentInput{
		IssueID:   "iss-1",
		NodeID:    "prod-1",
		Summary:   "Found password=super_secret_pw in log",
		RootCause: "OOM killer invoked",
		Findings:  []string{"AWS AKIAIOSFODNN7EXAMPLE"},
		DeepLink:  "airtty://aiops/inc-1",
	})
	if err != nil {
		t.Fatalf("BuildLinearCommentPayload failed: %v", err)
	}
	if strings.Contains(string(comment), "super_secret_pw") || strings.Contains(string(comment), "AKIAIOSFODNN7EXAMPLE") {
		t.Fatalf("secret leaked in Linear comment payload: %s", string(comment))
	}
}

func TestSSRFOutboundWebhookURLValidation(t *testing.T) {
	allowed := []string{
		"https://hooks.slack.com/services/T000/B000/XXX",
		"https://api.linear.app/graphql",
		"https://1.1.1.1/webhook",
		"https://[2606:4700:4700::1111]/hook",
	}
	for _, raw := range allowed {
		if _, err := ValidateOutboundWebhookURL(raw); err != nil {
			t.Fatalf("expected allowed URL %q, got %v", raw, err)
		}
	}

	blocked := []string{
		"",
		"http://hooks.slack.com/services/insecure",
		"file:///etc/passwd",
		"https://user:pass@hooks.slack.com/hook",
		"https://localhost/hook",
		"https://foo.localhost/hook",
		"https://metadata.google.internal/computeMetadata/v1/",
		"https://service.local/hook",
		"https://intranet/hook",
		"https://127.0.0.1/hook",
		"https://127.1/hook",
		"https://0177.0.0.1/hook",
		"https://0x7f.0.0.1/hook",
		"https://0x7f.0x0.0x0.0x1/hook",
		"https://127.0.0.0x1/hook",
		"https://0x7f.0x01/hook",
		"https://2130706433/hook",
		"https://[::1]/hook",
		"https://[::127.0.0.1]/hook",
		"https://[::ffff:0:1.2.3.4]/hook",
		"https://[64:ff9b:1::127.0.0.1]/hook",
		"https://[2001::1]/hook",
		"https://[2002:7f00:0001::1]/hook",
		"https://[::ffff:127.0.0.1]/hook",
		"https://10.0.0.5/hook",
		"https://172.16.1.10/hook",
		"https://192.168.1.1/hook",
		"https://169.254.169.254/latest/meta-data/",
		"https://100.64.0.1/hook",
		"https://0.0.0.0/hook",
		"https://[::]/hook",
		"https://[fc00::1]/hook",
		"https://[fd12:3456:789a::1]/hook",
		"https://[fe80::1]/hook",
		"https://hooks.slack.com/hook\r\nX-Injected: 1",
	}
	for _, raw := range blocked {
		if _, err := ValidateOutboundWebhookURL(raw); err == nil {
			t.Fatalf("expected SSRF/invalid URL %q to be rejected", raw)
		}
	}
}
