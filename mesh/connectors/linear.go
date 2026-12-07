package connectors

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

var (
	linearTriageMentionRegex  = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9._-])@airtty[\s:,]+triage(?:\s+([^\r\n]+))?`)
	linearApproveMentionRegex = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9._-])@airtty[\s:,]+(?:gate[\s:,]+)?(?:approve|allow|deny|reject|resolve|override|grant|bypass)\b`)
)

// ComputeLinearSignature computes Linear's raw 64-char lowercase hex HMAC-SHA256 signature.
func ComputeLinearSignature(secret string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	return hex.EncodeToString(mac.Sum(nil))
}

// VerifyLinearSignature verifies Linear's `Linear-Signature` raw hex HMAC-SHA256 digest
// in constant time and enforces the <= 300s webhookTimestampMs replay window.
func VerifyLinearSignature(secret, signature string, body []byte, webhookTimestampMs int64, now time.Time) error {
	if strings.TrimSpace(secret) == "" {
		return ErrSecretMissing
	}
	if webhookTimestampMs <= 0 {
		return ErrInvalidTimestamp
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	diff := now.UTC().Sub(time.UnixMilli(webhookTimestampMs).UTC())
	if diff > MaxWebhookReplayWindow || diff < -MaxWebhookReplayWindow {
		return ErrTimestampReplay
	}

	hexSig := strings.TrimSpace(signature)
	// Reject prefixed forms (e.g. sha256=... or v0=...) — Linear sends raw 64-hex.
	if len(hexSig) != sha256.Size*2 {
		return ErrInvalidSignature
	}
	got, err := hex.DecodeString(hexSig)
	if err != nil || len(got) != sha256.Size {
		return ErrInvalidSignature
	}

	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(body)
	expected := mac.Sum(nil)
	if !hmac.Equal(expected, got) {
		return ErrInvalidSignature
	}
	return nil
}

// ParsedLinearWebhook carries sanitized metadata from a Linear Issue or Comment webhook.
type ParsedLinearWebhook struct {
	Action             string `json:"action"`
	Type               string `json:"type"`
	OrganizationID     string `json:"organizationId,omitempty"`
	WebhookID          string `json:"webhookId,omitempty"`
	WebhookTimestampMs int64  `json:"webhookTimestampMs"`
	EntityID           string `json:"entityId"`
	IssueID            string `json:"issueId,omitempty"`
	IssueIdentifier    string `json:"issueIdentifier,omitempty"`
	TitleRedacted      string `json:"titleRedacted,omitempty"`
	BodyRedacted       string `json:"bodyRedacted,omitempty"`
	MentionsTriage     bool   `json:"mentionsTriage"`
	TriageArgsRedacted string `json:"triageArgsRedacted,omitempty"`
	ReadOnly           bool   `json:"readOnly"`
}

type rawLinearWebhook struct {
	Action           string         `json:"action"`
	Type             string         `json:"type"`
	OrganizationID   string         `json:"organizationId,omitempty"`
	WebhookID        string         `json:"webhookId,omitempty"`
	WebhookTimestamp int64          `json:"webhookTimestamp"`
	Data             *rawLinearData `json:"data"`
}

type rawLinearData struct {
	ID          string          `json:"id"`
	Identifier  string          `json:"identifier,omitempty"`
	Title       string          `json:"title,omitempty"`
	Description string          `json:"description,omitempty"`
	Body        string          `json:"body,omitempty"`
	IssueID     string          `json:"issueId,omitempty"`
	Issue       *rawLinearIssue `json:"issue,omitempty"`
}

type rawLinearIssue struct {
	ID         string `json:"id,omitempty"`
	Identifier string `json:"identifier,omitempty"`
	Title      string `json:"title,omitempty"`
}

// ParseLinearWebhook parses a Linear `Issue` or `Comment` webhook payload, detects
// `@airtty triage` mentions, rejects any `@airtty approve|deny|resolve` bypass attempts,
// and redacts all free-text fields via proto.RedactPreview.
//
// IMPORTANT: Callers MUST verify the signature via VerifyLinearSignature before trusting input.
func ParseLinearWebhook(body []byte) (ParsedLinearWebhook, error) {
	if len(body) > MaxWebhookBodyBytes {
		return ParsedLinearWebhook{}, ErrPayloadTooLarge
	}
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: expected JSON object", ErrMalformedPayload)
	}
	var raw rawLinearWebhook
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	if err := dec.Decode(&raw); err != nil {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: %v", ErrMalformedPayload, err)
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: unexpected trailing tokens", ErrMalformedPayload)
	}

	evType := strings.TrimSpace(raw.Type)
	if evType != "Issue" && evType != "Comment" {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: linear type %q (expected Issue|Comment)", ErrUnsupportedEvent, proto.RedactPreview(evType, 32))
	}
	action := strings.ToLower(strings.TrimSpace(raw.Action))
	if action == "" {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: missing linear action", ErrMalformedPayload)
	}
	if raw.Data == nil || strings.TrimSpace(raw.Data.ID) == "" {
		return ParsedLinearWebhook{}, fmt.Errorf("%w: missing data.id", ErrMalformedPayload)
	}

	issueID := raw.Data.IssueID
	issueIdent := raw.Data.Identifier
	title := raw.Data.Title
	text := raw.Data.Description
	if evType == "Issue" {
		if issueID == "" {
			issueID = raw.Data.ID
		}
	} else {
		text = raw.Data.Body
		if raw.Data.Issue != nil {
			if issueID == "" {
				issueID = raw.Data.Issue.ID
			}
			if issueIdent == "" {
				issueIdent = raw.Data.Issue.Identifier
			}
			if title == "" {
				title = raw.Data.Issue.Title
			}
		}
	}

	// Scan combined title + text for @airtty commands before redacting so mentions
	// remain detectable, then redact all extracted arguments and text immediately.
	combined := title + "\n" + text
	if linearApproveMentionRegex.MatchString(combined) {
		return ParsedLinearWebhook{}, ErrApprovalBypassForbidden
	}
	mentionsTriage := false
	triageArgs := ""
	if m := linearTriageMentionRegex.FindStringSubmatch(combined); len(m) > 0 {
		mentionsTriage = true
		if len(m) > 1 {
			triageArgs = proto.RedactPreview(strings.TrimSpace(m[1]), 160)
		}
	}

	return ParsedLinearWebhook{
		Action:             proto.RedactPreview(action, 32),
		Type:               evType,
		OrganizationID:     proto.RedactPreview(raw.OrganizationID, 64),
		WebhookID:          proto.RedactPreview(raw.WebhookID, 64),
		WebhookTimestampMs: raw.WebhookTimestamp,
		EntityID:           proto.RedactPreview(raw.Data.ID, 64),
		IssueID:            proto.RedactPreview(issueID, 64),
		IssueIdentifier:    proto.RedactPreview(issueIdent, 32),
		TitleRedacted:      proto.RedactPreview(title, 180),
		BodyRedacted:       proto.RedactPreview(text, proto.DefaultMaxSummaryRunes),
		MentionsTriage:     mentionsTriage,
		TriageArgsRedacted: triageArgs,
		ReadOnly:           true,
	}, nil
}

// LinearCommentInput describes a secret-redacted Linear issue comment payload.
type LinearCommentInput struct {
	IssueID   string
	Title     string
	NodeID    string
	Summary   string
	RootCause string
	DeepLink  string
	Findings  []string
}

// BuildLinearCommentPayload builds a JSON comment payload (`issueId`, `body`, `readOnly`,
// `requiresEd25519Approval`) with every dynamic string redacted via proto.RedactPreview.
func BuildLinearCommentPayload(in LinearCommentInput) ([]byte, error) {
	issueID := strings.TrimSpace(in.IssueID)
	if issueID == "" || len(issueID) > 128 || hasControlChars(issueID) {
		return nil, fmt.Errorf("%w: issueId is required", ErrMalformedPayload)
	}
	title := proto.RedactPreview(strings.TrimSpace(in.Title), 140)
	if title == "" {
		title = "AirTTY Read-Only Triage Report"
	}
	nodeID := proto.RedactPreview(in.NodeID, 64)
	summary := proto.RedactPreview(in.Summary, 400)
	if summary == "" {
		summary = "No summary provided."
	}
	rootCause := proto.RedactPreview(in.RootCause, 280)

	lines := []string{"### " + title}
	if nodeID != "" {
		lines = append(lines, "**Node:** `"+nodeID+"`")
	}
	lines = append(lines, "", summary)
	if rootCause != "" {
		lines = append(lines, "", "**Suspected root cause:** "+rootCause)
	}
	maxFindings := len(in.Findings)
	if maxFindings > 8 {
		maxFindings = 8
	}
	if maxFindings > 0 {
		lines = append(lines, "")
		for i := 0; i < maxFindings; i++ {
			if f := proto.RedactPreview(in.Findings[i], 200); f != "" {
				lines = append(lines, "- "+f)
			}
		}
	}
	if link := sanitizeDeepLink(in.DeepLink); link != "" {
		lines = append(lines, "", "**Deep link:** `"+link+"`")
	}
	lines = append(lines, "", "_Read-only AirTTY triage · Zero commands executed; approvals require Ed25519 verification in AirTTY._")

	return json.Marshal(map[string]any{
		"issueId":                 proto.RedactPreview(issueID, 128),
		"body":                    strings.Join(lines, "\n"),
		"readOnly":                true,
		"requiresEd25519Approval": true,
	})
}
