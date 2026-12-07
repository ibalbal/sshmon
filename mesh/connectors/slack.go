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
	"net/url"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

const (
	// MaxWebhookReplayWindow enforces the <= 300s timestamp replay skew limit.
	MaxWebhookReplayWindow = 300 * time.Second
	// MaxWebhookBodyBytes caps inbound Slack and Linear webhook payloads at 256 KiB.
	MaxWebhookBodyBytes = 256 * 1024
)

var (
	ErrSecretMissing           = errors.New("connector signing secret is not configured")
	ErrInvalidTimestamp        = errors.New("invalid webhook timestamp")
	ErrTimestampReplay         = errors.New("webhook timestamp outside 300s replay window")
	ErrInvalidSignature        = errors.New("invalid webhook HMAC-SHA256 signature")
	ErrPayloadTooLarge         = errors.New("webhook payload exceeds 256 KiB limit")
	ErrMalformedPayload        = errors.New("malformed webhook payload")
	ErrUnsupportedEvent        = errors.New("unsupported connector event or command")
	ErrApprovalBypassForbidden = errors.New("connectors are strictly read-only; approvals require Ed25519 verification in AirTTY")
)

// ComputeSlackSignature returns Slack's `v0=<64-hex>` HMAC-SHA256 signature over `v0:<ts>:<body>`.
func ComputeSlackSignature(secret, timestamp string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte("v0:"))
	_, _ = mac.Write([]byte(timestamp))
	_, _ = mac.Write([]byte(":"))
	_, _ = mac.Write(body)
	return "v0=" + hex.EncodeToString(mac.Sum(nil))
}

// VerifySlackSignature verifies `X-Slack-Request-Timestamp` (<= 300s skew against now)
// and `X-Slack-Signature` (`v0=<hmac-sha256>` over `v0:<ts>:<body>`) in constant time.
func VerifySlackSignature(secret, timestamp, signature string, body []byte, now time.Time) error {
	if strings.TrimSpace(secret) == "" {
		return ErrSecretMissing
	}
	if timestamp == "" || strings.TrimSpace(timestamp) != timestamp || len(timestamp) > 16 {
		return ErrInvalidTimestamp
	}
	tsStr := timestamp
	for i := 0; i < len(tsStr); i++ {
		if tsStr[i] < '0' || tsStr[i] > '9' {
			return ErrInvalidTimestamp
		}
	}
	tsSec, err := strconv.ParseInt(tsStr, 10, 64)
	if err != nil || tsSec <= 0 {
		return ErrInvalidTimestamp
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	diff := now.UTC().Sub(time.Unix(tsSec, 0).UTC())
	if diff > MaxWebhookReplayWindow || diff < -MaxWebhookReplayWindow {
		return ErrTimestampReplay
	}

	sig := strings.TrimSpace(signature)
	if !strings.HasPrefix(sig, "v0=") {
		return ErrInvalidSignature
	}
	hexSig := strings.TrimPrefix(sig, "v0=")
	if len(hexSig) != sha256.Size*2 {
		return ErrInvalidSignature
	}
	got, err := hex.DecodeString(hexSig)
	if err != nil || len(got) != sha256.Size {
		return ErrInvalidSignature
	}

	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte("v0:"))
	_, _ = mac.Write([]byte(tsStr))
	_, _ = mac.Write([]byte(":"))
	_, _ = mac.Write(body)
	expected := mac.Sum(nil)
	if !hmac.Equal(expected, got) {
		return ErrInvalidSignature
	}
	return nil
}

// SlackEventKind enumerates supported inbound Slack payload shapes.
type SlackEventKind string

const (
	SlackURLVerification   SlackEventKind = "url_verification"
	SlackSlashCommand      SlackEventKind = "slash_command"
	SlackInteractiveAction SlackEventKind = "interactive_action"
	SlackEventCallback     SlackEventKind = "event_callback"
)

// ParsedSlackEvent represents a validated, secret-redacted, read-only Slack event.
type ParsedSlackEvent struct {
	Kind         SlackEventKind `json:"kind"`
	Challenge    string         `json:"challenge,omitempty"`
	Command      string         `json:"command,omitempty"`
	TargetArg    string         `json:"targetArg,omitempty"`
	ActionID     string         `json:"actionId,omitempty"`
	TeamID       string         `json:"teamId,omitempty"`
	ChannelID    string         `json:"channelId,omitempty"`
	UserID       string         `json:"userId,omitempty"`
	EventID      string         `json:"eventId,omitempty"`
	TextRedacted string         `json:"textRedacted,omitempty"`
	ReadOnly     bool           `json:"readOnly"`
}

type slackJSONEnvelope struct {
	Type      string           `json:"type"`
	Challenge string           `json:"challenge,omitempty"`
	TeamID    string           `json:"team_id,omitempty"`
	EventID   string           `json:"event_id,omitempty"`
	Event     *slackInnerEvent `json:"event,omitempty"`
	// Interactive fields when submitted directly as JSON.
	User    *slackActor         `json:"user,omitempty"`
	Team    *slackTeamRef       `json:"team,omitempty"`
	Channel *slackChannelRef    `json:"channel,omitempty"`
	Actions []slackActionRecord `json:"actions,omitempty"`
}

type slackInnerEvent struct {
	Type    string `json:"type"`
	User    string `json:"user,omitempty"`
	Channel string `json:"channel,omitempty"`
	Text    string `json:"text,omitempty"`
}

type slackActor struct {
	ID string `json:"id,omitempty"`
}

type slackTeamRef struct {
	ID string `json:"id,omitempty"`
}

type slackChannelRef struct {
	ID string `json:"id,omitempty"`
}

type slackActionRecord struct {
	ActionID string `json:"action_id,omitempty"`
	Name     string `json:"name,omitempty"`
	Value    string `json:"value,omitempty"`
}

var forbiddenApprovalKeywords = []string{
	"approve", "approval_allow", "allow", "deny", "reject", "resolve",
	"bypass", "override", "grant", "tier_c", "execute", "confirm_exec",
}

func looksLikeApprovalBypass(raw string) bool {
	lower := strings.ToLower(strings.TrimSpace(raw))
	if lower == "" {
		return false
	}
	for _, kw := range forbiddenApprovalKeywords {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

func isAllowedReadOnlyActionID(actionID string) bool {
	lower := strings.ToLower(strings.TrimSpace(actionID))
	if lower == "" || looksLikeApprovalBypass(lower) {
		return false
	}
	for _, pref := range []string{"view_", "inspect_", "triage_", "status_", "open_", "refresh_", "gate_view"} {
		if strings.HasPrefix(lower, pref) {
			return true
		}
	}
	switch lower {
	case "status", "triage", "gate", "view", "inspect", "refresh":
		return true
	default:
		return false
	}
}

// ParseSlackEvent parses a Slack Events API JSON body (`url_verification`,
// `event_callback`), slash command form body (`/airtty status|triage|gate`), or
// interactive action payload (`block_actions` / `interactive_message`).
//
// IMPORTANT: Callers MUST call VerifySlackSignature BEFORE calling ParseSlackEvent
// (including before echoing `url_verification` challenges!).
// Any attempt to approve/deny/resolve/bypass gates via Slack fails closed with
// ErrApprovalBypassForbidden.
func ParseSlackEvent(contentType string, body []byte) (ParsedSlackEvent, error) {
	if len(body) > MaxWebhookBodyBytes {
		return ParsedSlackEvent{}, ErrPayloadTooLarge
	}
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return ParsedSlackEvent{}, fmt.Errorf("%w: empty body", ErrMalformedPayload)
	}

	ct := strings.ToLower(strings.TrimSpace(contentType))
	isForm := strings.HasPrefix(ct, "application/x-www-form-urlencoded")
	isJSON := strings.HasPrefix(ct, "application/json")
	if !isForm && !isJSON {
		if trimmed[0] == '{' {
			isJSON = true
		} else {
			isForm = true
		}
	}

	if isForm {
		vals, err := url.ParseQuery(string(trimmed))
		if err != nil {
			return ParsedSlackEvent{}, fmt.Errorf("%w: %v", ErrMalformedPayload, err)
		}
		if payloadJSON := strings.TrimSpace(vals.Get("payload")); payloadJSON != "" {
			return parseSlackJSONPayload([]byte(payloadJSON))
		}
		cmd := strings.ToLower(strings.TrimSpace(vals.Get("command")))
		if cmd != "/airtty" {
			return ParsedSlackEvent{}, fmt.Errorf("%w: expected /airtty slash command", ErrUnsupportedEvent)
		}
		text := strings.TrimSpace(vals.Get("text"))
		fields := strings.Fields(text)
		sub := "status"
		arg := ""
		if len(fields) > 0 {
			sub = strings.ToLower(fields[0])
			if len(fields) > 1 {
				arg = strings.Join(fields[1:], " ")
			}
		}
		if looksLikeApprovalBypass(sub) {
			return ParsedSlackEvent{}, ErrApprovalBypassForbidden
		}
		switch sub {
		case "status", "triage", "gate":
			for _, f := range fields[1:] {
				if looksLikeApprovalBypass(f) {
					return ParsedSlackEvent{}, ErrApprovalBypassForbidden
				}
			}
			return ParsedSlackEvent{
				Kind:         SlackSlashCommand,
				Command:      sub,
				TargetArg:    proto.RedactPreview(arg, 160),
				TeamID:       proto.RedactPreview(vals.Get("team_id"), 64),
				ChannelID:    proto.RedactPreview(vals.Get("channel_id"), 64),
				UserID:       proto.RedactPreview(vals.Get("user_id"), 64),
				TextRedacted: proto.RedactPreview(text, proto.DefaultMaxSummaryRunes),
				ReadOnly:     true,
			}, nil
		default:
			return ParsedSlackEvent{}, fmt.Errorf("%w: unsupported /airtty subcommand %q (allowed: status|triage|gate)", ErrUnsupportedEvent, proto.RedactPreview(sub, 32))
		}
	}

	return parseSlackJSONPayload(trimmed)
}

func parseSlackJSONPayload(raw []byte) (ParsedSlackEvent, error) {
	if len(raw) > MaxWebhookBodyBytes {
		return ParsedSlackEvent{}, ErrPayloadTooLarge
	}
	var env slackJSONEnvelope
	dec := json.NewDecoder(bytes.NewReader(raw))
	if err := dec.Decode(&env); err != nil {
		return ParsedSlackEvent{}, fmt.Errorf("%w: %v", ErrMalformedPayload, err)
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return ParsedSlackEvent{}, fmt.Errorf("%w: unexpected trailing tokens", ErrMalformedPayload)
	}

	switch strings.ToLower(strings.TrimSpace(env.Type)) {
	case "url_verification":
		ch := strings.TrimSpace(env.Challenge)
		if ch == "" || len(ch) > 256 || hasControlChars(ch) {
			return ParsedSlackEvent{}, fmt.Errorf("%w: invalid url_verification challenge", ErrMalformedPayload)
		}
		return ParsedSlackEvent{
			Kind:      SlackURLVerification,
			Challenge: ch,
			ReadOnly:  true,
		}, nil

	case "block_actions", "interactive_message":
		if len(env.Actions) == 0 {
			return ParsedSlackEvent{}, fmt.Errorf("%w: interactive payload missing actions", ErrMalformedPayload)
		}
		var chosenID, chosenVal string
		for i, act := range env.Actions {
			aid := strings.TrimSpace(act.ActionID)
			if aid == "" {
				aid = strings.TrimSpace(act.Name)
			}
			if looksLikeApprovalBypass(act.ActionID) || looksLikeApprovalBypass(act.Name) || looksLikeApprovalBypass(act.Value) {
				return ParsedSlackEvent{}, ErrApprovalBypassForbidden
			}
			if !isAllowedReadOnlyActionID(aid) {
				return ParsedSlackEvent{}, fmt.Errorf("%w: action %q is not an allowed read-only action", ErrUnsupportedEvent, proto.RedactPreview(aid, 48))
			}
			if i == 0 {
				chosenID = aid
				chosenVal = act.Value
			}
		}
		teamID := env.TeamID
		if teamID == "" && env.Team != nil {
			teamID = env.Team.ID
		}
		chanID := ""
		if env.Channel != nil {
			chanID = env.Channel.ID
		}
		userID := ""
		if env.User != nil {
			userID = env.User.ID
		}
		return ParsedSlackEvent{
			Kind:         SlackInteractiveAction,
			ActionID:     proto.RedactPreview(chosenID, 64),
			TargetArg:    proto.RedactPreview(chosenVal, 160),
			TeamID:       proto.RedactPreview(teamID, 64),
			ChannelID:    proto.RedactPreview(chanID, 64),
			UserID:       proto.RedactPreview(userID, 64),
			TextRedacted: proto.RedactPreview(chosenID+" "+chosenVal, proto.DefaultMaxSummaryRunes),
			ReadOnly:     true,
		}, nil

	case "event_callback":
		if env.Event == nil || strings.TrimSpace(env.Event.Type) == "" {
			return ParsedSlackEvent{}, fmt.Errorf("%w: event_callback missing event", ErrMalformedPayload)
		}
		et := strings.ToLower(strings.TrimSpace(env.Event.Type))
		if et != "app_mention" && et != "message" {
			return ParsedSlackEvent{}, fmt.Errorf("%w: slack event type %q", ErrUnsupportedEvent, proto.RedactPreview(et, 48))
		}
		if linearApproveMentionRegex.MatchString(env.Event.Text) {
			return ParsedSlackEvent{}, ErrApprovalBypassForbidden
		}
		return ParsedSlackEvent{
			Kind:         SlackEventCallback,
			TeamID:       proto.RedactPreview(env.TeamID, 64),
			ChannelID:    proto.RedactPreview(env.Event.Channel, 64),
			UserID:       proto.RedactPreview(env.Event.User, 64),
			EventID:      proto.RedactPreview(env.EventID, 64),
			TextRedacted: proto.RedactPreview(env.Event.Text, proto.DefaultMaxSummaryRunes),
			ReadOnly:     true,
		}, nil

	default:
		return ParsedSlackEvent{}, fmt.Errorf("%w: slack payload type %q", ErrUnsupportedEvent, proto.RedactPreview(env.Type, 48))
	}
}

// SlackSummaryInput contains fields used to build a secret-redacted Slack Block Kit card.
type SlackSummaryInput struct {
	Title      string
	NodeID     string
	SessionID  string
	IncidentID string
	Status     string
	Summary    string
	DeepLink   string
	Details    []string
}

func sanitizeDeepLink(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || hasControlChars(s) || strings.ContainsRune(s, '`') || len(s) > 512 {
		return ""
	}
	if strings.HasPrefix(s, "airtty://") {
		return proto.RedactPreview(s, 256)
	}
	if _, err := ValidateOutboundWebhookURL(s); err == nil {
		return proto.RedactPreview(s, 256)
	}
	return ""
}

// BuildSlackBlockKitSummary formats a strictly secret-redacted Slack Block Kit payload.
// Every dynamic field passes through proto.RedactPreview; zero approval buttons are emitted.
func BuildSlackBlockKitSummary(in SlackSummaryInput) ([]byte, error) {
	title := proto.RedactPreview(strings.TrimSpace(in.Title), 140)
	if title == "" {
		title = "AirTTY Read-Only Triage Summary"
	}
	nodeID := proto.RedactPreview(in.NodeID, 64)
	sessionID := proto.RedactPreview(in.SessionID, 64)
	incidentID := proto.RedactPreview(in.IncidentID, 64)
	status := proto.RedactPreview(in.Status, 48)
	summary := proto.RedactPreview(in.Summary, 400)
	if summary == "" {
		summary = "No summary provided."
	}

	var metaParts []string
	if nodeID != "" {
		metaParts = append(metaParts, "*Node:* `"+nodeID+"`")
	}
	if sessionID != "" {
		metaParts = append(metaParts, "*Session:* `"+sessionID+"`")
	}
	if incidentID != "" {
		metaParts = append(metaParts, "*Incident:* `"+incidentID+"`")
	}
	if status != "" {
		metaParts = append(metaParts, "*Status:* `"+status+"`")
	}

	var bodyLines []string
	if len(metaParts) > 0 {
		bodyLines = append(bodyLines, strings.Join(metaParts, " · "))
	}
	bodyLines = append(bodyLines, summary)
	maxDetails := len(in.Details)
	if maxDetails > 8 {
		maxDetails = 8
	}
	for i := 0; i < maxDetails; i++ {
		if d := proto.RedactPreview(in.Details[i], 200); d != "" {
			bodyLines = append(bodyLines, "• "+d)
		}
	}
	if link := sanitizeDeepLink(in.DeepLink); link != "" {
		bodyLines = append(bodyLines, "Deep link: `"+link+"`")
	}

	payload := map[string]any{
		"text": title + " — " + summary,
		"blocks": []map[string]any{
			{
				"type": "header",
				"text": map[string]string{
					"type": "plain_text",
					"text": title,
				},
			},
			{
				"type": "section",
				"text": map[string]string{
					"type": "mrkdwn",
					"text": strings.Join(bodyLines, "\n"),
				},
			},
			{
				"type": "context",
				"elements": []map[string]string{
					{
						"type": "mrkdwn",
						"text": "Read-only AirTTY summary · Approvals require Ed25519 verification in AirTTY (0 mutations executed).",
					},
				},
			},
		},
	}
	return json.Marshal(payload)
}
