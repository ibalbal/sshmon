package server

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"

	"sshmon/mesh/proto"
)

const (
	apnsProductionDefaultURL = "https://api.push.apple.com"
	apnsSandboxDefaultURL    = "https://api.sandbox.push.apple.com"
	apnsTokenCacheTTL        = 50 * time.Minute

	// Canonical actionable APNs categories for AirTTY iOS / iPadOS notifications.
	APNsCategoryApproval         = "AI_APPROVAL"
	APNsCategoryApprovalHighRisk = "AI_APPROVAL_HIGH_RISK"
	APNsCategoryAutopilotSummary = "AUTOPILOT_SUMMARY"
	APNsCategoryDecisionGate     = "DECISION_GATE"
	APNsCategoryAIOpsTriage      = "AIOPS_TRIAGE"

	// Outbox category tag for silent background dismissal pushes (collapse-id withdrawal).
	APNsCategoryApprovalDismiss = "AI_APPROVAL_DISMISS"
	// Outbox category tag for ActivityKit Live Activity remote pushes.
	APNsCategoryLiveActivity = "LIVE_ACTIVITY"

	apnsPushTypeAlert        = "alert"
	apnsPushTypeBackground   = "background"
	apnsPushTypeLiveActivity = "liveactivity"

	apnsLiveActivityTopicSuffix = ".push-type.liveactivity"
	apnsMaxPreviewRunes         = 160
	apnsMaxTitleRunes           = 100
	apnsMaxCollapseIDBytes      = 64

	PushTokenKindAlert              = "alert"
	PushTokenKindLiveActivityUpdate = "live_activity_update"
	PushTokenKindLiveActivityStart  = "live_activity_start"

	highRiskGenericLockScreenBody = "High-risk approval required. Open AirTTY to review and confirm."
)

// APNsClient is an alias for APNsNotifier for callers using client naming.
type APNsClient = APNsNotifier

var (
	apnsSecretPEMRegex       = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----`)
	apnsSecretBearerRegex    = regexp.MustCompile(`(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}`)
	apnsSecretJWTRegex       = regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b`)
	apnsSecretPrefixRegex    = regexp.MustCompile(`\b(?:sk-(?:proj-|live-|test-|ant-[A-Za-z0-9_-]+-)?[A-Za-z0-9_-]{10,}|(?:pk|rk)_(?:live|test)_[A-Za-z0-9_-]{10,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,})\b`)
	apnsSecretURLRegex       = regexp.MustCompile(`(?i)\b[a-z][a-z0-9+.-]*://[^\s/@\[\]]+:[^\s/@\[\]]+@`)
	apnsDeviceTokenPathRegex = regexp.MustCompile(`(?i)/3/device/[0-9a-f]{16,}`)
)

func sanitizeAPNsRequestError(deviceID string, err error) error {
	if err == nil {
		return nil
	}
	inner := err
	for {
		var ue *url.Error
		if errors.As(inner, &ue) && ue != nil && ue.Err != nil {
			inner = ue.Err
			continue
		}
		break
	}
	msg := apnsDeviceTokenPathRegex.ReplaceAllString(inner.Error(), "/3/device/[REDACTED]")
	return fmt.Errorf("apns request failed for device %s: %s", deviceID, msg)
}

func isValidPushTokenKind(kind string) bool {
	switch kind {
	case PushTokenKindAlert, PushTokenKindLiveActivityUpdate, PushTokenKindLiveActivityStart:
		return true
	default:
		return false
	}
}

// ApprovalAPNsCategory maps an approval's risk level and policy tier to its APNs category.
// High/critical risk or Tier C escalation MUST always use AI_APPROVAL_HIGH_RISK so lock-screen
// APPROVE_ONCE actions are never exposed.
func ApprovalAPNsCategory(riskLevel proto.RiskLevel, policyTier proto.PolicyTier) string {
	if riskLevel == proto.RiskHigh || riskLevel == proto.RiskCritical || policyTier == proto.PolicyTierCEscalate {
		return APNsCategoryApprovalHighRisk
	}
	return APNsCategoryApproval
}

// AllowedLockScreenActions returns the canonical lock-screen action identifiers registered for a category.
// AI_APPROVAL_HIGH_RISK strictly omits APPROVE_ONCE so high-risk actions require unlocking into the app.
func AllowedLockScreenActions(category string) []string {
	switch category {
	case APNsCategoryApproval:
		return []string{"APPROVE_ONCE", "DENY", "QUICK_REPLY"}
	case APNsCategoryApprovalHighRisk:
		return []string{"OPEN_IN_APP", "DENY"}
	case APNsCategoryAutopilotSummary:
		return []string{"VIEW_SUMMARY", "OPEN_TERMINAL"}
	case APNsCategoryDecisionGate:
		return []string{"OPEN_IN_APP", "REJECT"}
	case APNsCategoryAIOpsTriage:
		return []string{"VIEW_DIAGNOSTIC", "OPEN_TERMINAL"}
	default:
		return nil
	}
}

// ApprovalCollapseID builds an APNs-compliant (<=64 byte) collapse identifier for an approval.
func ApprovalCollapseID(approvalID string) string {
	return boundAPNsCollapseID("apr_" + strings.TrimSpace(approvalID))
}

func boundAPNsCollapseID(raw string) string {
	s := strings.Map(func(r rune) rune {
		if r < 0x20 || r >= 0x7f {
			return -1
		}
		return r
	}, strings.TrimSpace(raw))
	if len(s) <= apnsMaxCollapseIDBytes {
		return s
	}
	sum := sha256.Sum256([]byte(raw))
	prefixLen := 16
	if len(s) < prefixLen {
		prefixLen = len(s)
	}
	// Prefix plus 40 hex chars fits strictly inside 64 ASCII bytes.
	prefix := strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			return r
		}
		return '_'
	}, s[:prefixLen])
	if len(prefix) > 16 {
		prefix = prefix[:16]
	}
	return prefix + "_" + hex.EncodeToString(sum[:20])
}

// APNsOutboundMessage stores the APNs HTTP/2 headers and pre-redacted JSON payload for delivery
// and persistence in notification_outbox.
type APNsOutboundMessage struct {
	PushType    string          `json:"pushType"`
	Priority    string          `json:"priority"`
	CollapseID  string          `json:"collapseId,omitempty"`
	TopicSuffix string          `json:"topicSuffix,omitempty"`
	TokenKind   string          `json:"tokenKind,omitempty"`
	ActivityID  string          `json:"activityId,omitempty"`
	Expiration  int64           `json:"expiration,omitempty"`
	Payload     json.RawMessage `json:"payload"`
}

// APNsActionableAPS carries standard APNs fields for actionable alert categories and silent dismissals.
type APNsActionableAPS struct {
	Alert             *apnsAlertBody `json:"alert,omitempty"`
	Sound             string         `json:"sound,omitempty"`
	Category          string         `json:"category,omitempty"`
	ThreadID          string         `json:"thread-id,omitempty"`
	MutableContent    int            `json:"mutable-content,omitempty"`
	ContentAvailable  int            `json:"content-available,omitempty"`
	InterruptionLevel string         `json:"interruption-level,omitempty"`
}

// APNsApprovalPayload is the redacted APNs wire payload for AI_APPROVAL and AI_APPROVAL_HIGH_RISK.
type APNsApprovalPayload struct {
	APS                    APNsActionableAPS `json:"aps"`
	ApprovalID             string            `json:"approvalID"`
	WorkspaceID            string            `json:"workspaceID,omitempty"`
	NodeID                 string            `json:"nodeID,omitempty"`
	SessionID              string            `json:"sessionID"`
	Nonce                  string            `json:"nonce,omitempty"`
	AgentKind              string            `json:"agentKind,omitempty"`
	ToolName               string            `json:"toolName,omitempty"`
	CommandPreviewRedacted string            `json:"commandPreviewRedacted,omitempty"`
	RiskLevel              string            `json:"riskLevel"`
	PolicyTier             string            `json:"policyTier"`
	ExpiresAt              int64             `json:"expiresAt"`
	DeepLink               string            `json:"deepLink"`
}

// ApprovalAPNsInput parameterizes BuildApprovalAPNsMessage.
type ApprovalAPNsInput struct {
	ApprovalID            string
	WorkspaceID           string
	NodeID                string
	SessionID             string
	Nonce                 string
	AgentKind             proto.AgentKind
	ToolName              string
	CommandPreview        string
	RiskLevel             proto.RiskLevel
	PolicyTier            proto.PolicyTier
	ExpiresAtMs           int64
	Title                 string
	GenericLockScreenBody bool
}

// BuildApprovalAPNsMessage constructs a strictly redacted actionable APNs push message for
// AI_APPROVAL (low/medium) or AI_APPROVAL_HIGH_RISK (high/critical or tier_c_escalate).
func BuildApprovalAPNsMessage(in ApprovalAPNsInput) (APNsOutboundMessage, string, error) {
	approvalID := strings.TrimSpace(in.ApprovalID)
	if approvalID == "" {
		return APNsOutboundMessage{}, "", errors.New("approvalID is required")
	}
	category := ApprovalAPNsCategory(in.RiskLevel, in.PolicyTier)
	toolName := proto.RedactPreview(in.ToolName, 64)
	preview := proto.RedactPreview(in.CommandPreview, apnsMaxPreviewRunes)

	title := proto.RedactPreview(in.Title, apnsMaxTitleRunes)
	if title == "" {
		if category == APNsCategoryApprovalHighRisk {
			title = "High-Risk Approval Required"
		} else {
			title = "Approval Required"
		}
		if toolName != "" {
			title = proto.RedactPreview(title+" · "+toolName, apnsMaxTitleRunes)
		}
	}

	var body string
	payloadPreview := preview
	if category == APNsCategoryApprovalHighRisk && in.GenericLockScreenBody {
		body = highRiskGenericLockScreenBody
		payloadPreview = ""
	} else if preview != "" {
		if toolName != "" {
			body = proto.RedactPreview(toolName+": "+preview, apnsMaxPreviewRunes)
		} else {
			body = preview
		}
	} else if category == APNsCategoryApprovalHighRisk {
		body = highRiskGenericLockScreenBody
	} else if toolName != "" {
		body = proto.RedactPreview("Action requested for "+toolName, apnsMaxPreviewRunes)
	} else {
		body = "Agent action waiting for approval."
	}

	if category == APNsCategoryApprovalHighRisk {
		title = strings.ReplaceAll(title, "APPROVE_ONCE", "[REDACTED]")
		body = strings.ReplaceAll(body, "APPROVE_ONCE", "[REDACTED]")
		payloadPreview = strings.ReplaceAll(payloadPreview, "APPROVE_ONCE", "[REDACTED]")
	}

	sessionID := strings.TrimSpace(in.SessionID)
	threadID := ""
	if sessionID != "" {
		threadID = "sess_" + sessionID
	}

	payload := APNsApprovalPayload{
		APS: APNsActionableAPS{
			Alert: &apnsAlertBody{
				Title: title,
				Body:  body,
			},
			Sound:             "default",
			Category:          category,
			ThreadID:          threadID,
			MutableContent:    1,
			InterruptionLevel: "time-sensitive",
		},
		ApprovalID:             approvalID,
		WorkspaceID:            strings.TrimSpace(in.WorkspaceID),
		NodeID:                 strings.TrimSpace(in.NodeID),
		SessionID:              sessionID,
		Nonce:                  strings.TrimSpace(in.Nonce),
		AgentKind:              string(in.AgentKind),
		ToolName:               toolName,
		CommandPreviewRedacted: payloadPreview,
		RiskLevel:              string(in.RiskLevel),
		PolicyTier:             string(in.PolicyTier),
		ExpiresAt:              in.ExpiresAtMs,
		DeepLink:               proto.BrandURLScheme + "://approval/" + approvalID,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, "", err
	}
	if err := ValidateAPNsPayloadNoRawSecrets(raw); err != nil {
		return APNsOutboundMessage{}, "", err
	}
	if category == APNsCategoryApprovalHighRisk && strings.Contains(string(raw), "APPROVE_ONCE") {
		return APNsOutboundMessage{}, "", errors.New("high-risk APNs payload must never contain APPROVE_ONCE")
	}

	collapseID := ApprovalCollapseID(approvalID)
	var expSec int64
	if in.ExpiresAtMs > 0 {
		expSec = in.ExpiresAtMs / 1000
		if in.ExpiresAtMs%1000 != 0 && expSec < math.MaxInt64 {
			expSec++
		}
	}
	return APNsOutboundMessage{
		PushType:   apnsPushTypeAlert,
		Priority:   "10",
		CollapseID: collapseID,
		TokenKind:  PushTokenKindAlert,
		Expiration: expSec,
		Payload:    raw,
	}, category, nil
}

// AutopilotSummaryAPNsInput parameterizes BuildAutopilotSummaryAPNsMessage.
type AutopilotSummaryAPNsInput struct {
	RunID             string
	WorkspaceID       string
	NodeID            string
	SessionID         string
	Title             string
	Summary           string
	Status            string
	CompletedCount    int
	TotalCount        int
	RetryCount        int
	AutoApprovedCount int
}

// APNsAutopilotSummaryPayload is the redacted APNs payload for AUTOPILOT_SUMMARY notifications.
type APNsAutopilotSummaryPayload struct {
	APS               APNsActionableAPS `json:"aps"`
	RunID             string            `json:"runID"`
	WorkspaceID       string            `json:"workspaceID,omitempty"`
	NodeID            string            `json:"nodeID,omitempty"`
	SessionID         string            `json:"sessionID,omitempty"`
	Status            string            `json:"status,omitempty"`
	CompletedCount    int               `json:"completedCount"`
	TotalCount        int               `json:"totalCount"`
	RetryCount        int               `json:"retryCount"`
	AutoApprovedCount int               `json:"autoApprovedCount"`
	DeepLink          string            `json:"deepLink"`
}

// BuildAutopilotSummaryAPNsMessage constructs a redacted AUTOPILOT_SUMMARY push with active interruption level.
func BuildAutopilotSummaryAPNsMessage(in AutopilotSummaryAPNsInput) (APNsOutboundMessage, error) {
	runID := strings.TrimSpace(in.RunID)
	if runID == "" {
		return APNsOutboundMessage{}, errors.New("runID is required")
	}
	title := proto.RedactPreview(in.Title, apnsMaxTitleRunes)
	if title == "" {
		title = "Autopilot Run Summary"
	}
	body := proto.RedactPreview(in.Summary, apnsMaxPreviewRunes)
	if body == "" {
		body = fmt.Sprintf("%d/%d subtasks completed", in.CompletedCount, in.TotalCount)
	}
	wsID := strings.TrimSpace(in.WorkspaceID)
	sessID := strings.TrimSpace(in.SessionID)
	threadID := ""
	deepLink := proto.BrandURLScheme + "://workspace/" + wsID
	if wsID != "" {
		threadID = "ws_" + wsID
	} else if sessID != "" {
		threadID = "sess_" + sessID
		deepLink = proto.BrandURLScheme + "://session/" + sessID
	} else {
		deepLink = proto.BrandURLScheme + "://autopilot/" + runID
	}

	payload := APNsAutopilotSummaryPayload{
		APS: APNsActionableAPS{
			Alert: &apnsAlertBody{
				Title: title,
				Body:  body,
			},
			Sound:             "default",
			Category:          APNsCategoryAutopilotSummary,
			ThreadID:          threadID,
			MutableContent:    1,
			InterruptionLevel: "active",
		},
		RunID:             runID,
		WorkspaceID:       wsID,
		NodeID:            strings.TrimSpace(in.NodeID),
		SessionID:         sessID,
		Status:            proto.RedactPreview(in.Status, 32),
		CompletedCount:    in.CompletedCount,
		TotalCount:        in.TotalCount,
		RetryCount:        in.RetryCount,
		AutoApprovedCount: in.AutoApprovedCount,
		DeepLink:          deepLink,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, err
	}
	if err := ValidateAPNsPayloadNoRawSecrets(raw); err != nil {
		return APNsOutboundMessage{}, err
	}
	return APNsOutboundMessage{
		PushType:   apnsPushTypeAlert,
		Priority:   "10",
		CollapseID: boundAPNsCollapseID("run_" + runID),
		TokenKind:  PushTokenKindAlert,
		Payload:    raw,
	}, nil
}

// APNsApprovalDismissPayload is the silent background withdrawal payload clearing resolved approvals across devices.
type APNsApprovalDismissPayload struct {
	APS         APNsActionableAPS `json:"aps"`
	ApprovalID  string            `json:"approvalID"`
	SessionID   string            `json:"sessionID,omitempty"`
	WorkspaceID string            `json:"workspaceID,omitempty"`
	Status      string            `json:"status"`
	Dismiss     bool              `json:"dismiss"`
}

// BuildApprovalDismissAPNsMessage builds a silent background push sharing apns-collapse-id apr_<id>.
func BuildApprovalDismissAPNsMessage(approvalID, sessionID, workspaceID, status string) (APNsOutboundMessage, error) {
	id := strings.TrimSpace(approvalID)
	if id == "" {
		return APNsOutboundMessage{}, errors.New("approvalID is required")
	}
	payload := APNsApprovalDismissPayload{
		APS: APNsActionableAPS{
			ContentAvailable: 1,
		},
		ApprovalID:  id,
		SessionID:   strings.TrimSpace(sessionID),
		WorkspaceID: strings.TrimSpace(workspaceID),
		Status:      strings.TrimSpace(status),
		Dismiss:     true,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, err
	}
	return APNsOutboundMessage{
		PushType:   apnsPushTypeBackground,
		Priority:   "5",
		CollapseID: ApprovalCollapseID(id),
		TokenKind:  PushTokenKindAlert,
		Payload:    raw,
	}, nil
}

// APNsDecisionGatePayload is the redacted APNs wire payload for DECISION_GATE pushes.
type APNsDecisionGatePayload struct {
	APS              APNsActionableAPS `json:"aps"`
	GateID           string            `json:"gateID"`
	RunID            string            `json:"runID"`
	NodeID           string            `json:"nodeID,omitempty"`
	Nonce            string            `json:"nonce,omitempty"`
	QuestionRedacted string            `json:"questionRedacted"`
	ExpiresAt        int64             `json:"expiresAt"`
	DeepLink         string            `json:"deepLink"`
}

// DecisionGateAPNsInput parameterizes BuildDecisionGateAPNsMessage.
type DecisionGateAPNsInput struct {
	GateID      string
	RunID       string
	NodeID      string
	Question    string
	Nonce       string
	ExpiresAtMs int64
	Title       string
}

// BuildDecisionGateAPNsMessage constructs a strictly redacted DECISION_GATE push (<= 160 runes,
// zero raw secrets) linking to airtty://gate/<id>.
func BuildDecisionGateAPNsMessage(in DecisionGateAPNsInput) (APNsOutboundMessage, error) {
	gateID := strings.TrimSpace(in.GateID)
	if gateID == "" {
		return APNsOutboundMessage{}, errors.New("gateID is required")
	}
	title := proto.RedactPreview(in.Title, apnsMaxTitleRunes)
	if title == "" {
		title = "Decision Gate Required"
	}
	question := proto.RedactPreview(in.Question, apnsMaxPreviewRunes)
	if question == "" {
		question = "Open AirTTY to review and sign the decision gate."
	}
	deepLink := "airtty://gate/" + url.PathEscape(gateID)
	payload := APNsDecisionGatePayload{
		APS: APNsActionableAPS{
			Alert: &apnsAlertBody{
				Title: title,
				Body:  question,
			},
			Sound:             "default",
			Category:          APNsCategoryDecisionGate,
			ThreadID:          boundAPNsCollapseID("run_" + strings.TrimSpace(in.RunID)),
			InterruptionLevel: "time-sensitive",
		},
		GateID:           gateID,
		RunID:            strings.TrimSpace(in.RunID),
		NodeID:           strings.TrimSpace(in.NodeID),
		Nonce:            strings.TrimSpace(in.Nonce),
		QuestionRedacted: question,
		ExpiresAt:        in.ExpiresAtMs,
		DeepLink:         deepLink,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, err
	}
	if err := ValidateAPNsPayloadNoRawSecrets(raw); err != nil {
		return APNsOutboundMessage{}, err
	}
	var expSec int64
	if in.ExpiresAtMs > 0 {
		expSec = in.ExpiresAtMs / 1000
	}
	return APNsOutboundMessage{
		PushType:   apnsPushTypeAlert,
		Priority:   "10",
		CollapseID: boundAPNsCollapseID("gate_" + gateID),
		TokenKind:  PushTokenKindAlert,
		Expiration: expSec,
		Payload:    raw,
	}, nil
}

// APNsAIOpsTriagePayload is the redacted APNs wire payload for AIOPS_TRIAGE pushes.
type APNsAIOpsTriagePayload struct {
	APS             APNsActionableAPS `json:"aps"`
	TriageID        string            `json:"triageID"`
	NodeID          string            `json:"nodeID,omitempty"`
	MetricKind      string            `json:"metricKind,omitempty"`
	SummaryRedacted string            `json:"summaryRedacted"`
	DeepLink        string            `json:"deepLink"`
}

// AIOpsTriageAPNsInput parameterizes BuildAIOpsTriageAPNsMessage.
type AIOpsTriageAPNsInput struct {
	TriageID   string
	NodeID     string
	MetricKind string
	Summary    string
	Title      string
}

// BuildAIOpsTriageAPNsMessage constructs a strictly redacted AIOPS_TRIAGE push (<= 160 runes,
// zero raw secrets) linking to airtty://aiops/<id>.
func BuildAIOpsTriageAPNsMessage(in AIOpsTriageAPNsInput) (APNsOutboundMessage, error) {
	triageID := strings.TrimSpace(in.TriageID)
	if triageID == "" {
		return APNsOutboundMessage{}, errors.New("triageID is required")
	}
	nodeID := proto.RedactPreview(in.NodeID, 64)
	metric := proto.RedactPreview(in.MetricKind, 48)
	title := proto.RedactPreview(in.Title, apnsMaxTitleRunes)
	if title == "" {
		if nodeID != "" && metric != "" {
			title = proto.RedactPreview("AIOps Triage · "+nodeID+" ("+metric+")", apnsMaxTitleRunes)
		} else {
			title = "AIOps Read-Only Triage Ready"
		}
	}
	summary := proto.RedactPreview(in.Summary, apnsMaxPreviewRunes)
	if summary == "" {
		summary = "Read-only diagnostic card ready. Open AirTTY to inspect and approve any fix."
	}
	deepLink := "airtty://aiops/" + url.PathEscape(triageID)
	payload := APNsAIOpsTriagePayload{
		APS: APNsActionableAPS{
			Alert: &apnsAlertBody{
				Title: title,
				Body:  summary,
			},
			Sound:             "default",
			Category:          APNsCategoryAIOpsTriage,
			ThreadID:          boundAPNsCollapseID("aiops_" + nodeID),
			InterruptionLevel: "time-sensitive",
		},
		TriageID:        triageID,
		NodeID:          nodeID,
		MetricKind:      metric,
		SummaryRedacted: summary,
		DeepLink:        deepLink,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, err
	}
	if err := ValidateAPNsPayloadNoRawSecrets(raw); err != nil {
		return APNsOutboundMessage{}, err
	}
	return APNsOutboundMessage{
		PushType:   apnsPushTypeAlert,
		Priority:   "10",
		CollapseID: boundAPNsCollapseID("aiops_" + triageID),
		TokenKind:  PushTokenKindAlert,
		Payload:    raw,
	}, nil
}

// LiveActivityContentState is the redacted dynamic state pushed to iOS ActivityKit Live Activities.
type LiveActivityContentState struct {
	SessionID          string `json:"sessionID"`
	TitleRedacted      string `json:"titleRedacted"`
	AgentKind          string `json:"agentKind"`
	TurnState          string `json:"turnState,omitempty"`
	WaitingCount       int    `json:"waitingCount"`
	ActiveSessionCount int    `json:"activeSessionCount,omitempty"`
	StaleAt            int64  `json:"staleAt,omitempty"`
}

// APNsLiveActivityAPS encodes Apple's ActivityKit push envelope under "aps".
type APNsLiveActivityAPS struct {
	Timestamp     int64                    `json:"timestamp"`
	Event         string                   `json:"event"` // "update" | "end"
	ContentState  LiveActivityContentState `json:"content-state"`
	StaleDate     int64                    `json:"stale-date,omitempty"`
	DismissalDate int64                    `json:"dismissal-date,omitempty"`
}

// APNsLiveActivityPayload is the top-level JSON body for ActivityKit remote pushes.
type APNsLiveActivityPayload struct {
	APS APNsLiveActivityAPS `json:"aps"`
}

// LiveActivityAPNsInput parameterizes BuildLiveActivityAPNsMessage.
type LiveActivityAPNsInput struct {
	ActivityID    string
	Event         string // "update" | "end"
	Timestamp     int64  // Unix seconds (defaults to now if <= 0)
	StaleDate     int64  // Optional Unix seconds
	DismissalDate int64  // Optional Unix seconds (for "end")
	Priority      string // "10" (default) or "5"
	ContentState  LiveActivityContentState
}

// BuildLiveActivityAPNsMessage constructs a validated ActivityKit remote push using
// apns-push-type: liveactivity and topic suffix .push-type.liveactivity.
func BuildLiveActivityAPNsMessage(in LiveActivityAPNsInput, now time.Time) (APNsOutboundMessage, error) {
	ev := strings.ToLower(strings.TrimSpace(in.Event))
	if ev != "update" && ev != "end" {
		return APNsOutboundMessage{}, fmt.Errorf("invalid live activity event %q (expected update or end)", in.Event)
	}
	ts := in.Timestamp
	if ts <= 0 {
		if now.IsZero() {
			now = time.Now().UTC()
		}
		ts = now.UTC().Unix()
	}
	prio := strings.TrimSpace(in.Priority)
	if prio != "5" && prio != "10" {
		prio = "10"
	}

	state := in.ContentState
	state.SessionID = strings.TrimSpace(state.SessionID)
	state.TitleRedacted = proto.RedactPreview(state.TitleRedacted, apnsMaxPreviewRunes)
	state.AgentKind = strings.TrimSpace(state.AgentKind)
	state.TurnState = strings.TrimSpace(state.TurnState)

	payload := APNsLiveActivityPayload{
		APS: APNsLiveActivityAPS{
			Timestamp:     ts,
			Event:         ev,
			ContentState:  state,
			StaleDate:     in.StaleDate,
			DismissalDate: in.DismissalDate,
		},
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return APNsOutboundMessage{}, err
	}
	if err := ValidateAPNsPayloadNoRawSecrets(raw); err != nil {
		return APNsOutboundMessage{}, err
	}

	actID := strings.TrimSpace(in.ActivityID)
	collapseID := ""
	if actID != "" {
		collapseID = boundAPNsCollapseID("la_" + actID)
	}
	return APNsOutboundMessage{
		PushType:    apnsPushTypeLiveActivity,
		Priority:    prio,
		CollapseID:  collapseID,
		TopicSuffix: apnsLiveActivityTopicSuffix,
		TokenKind:   PushTokenKindLiveActivityUpdate,
		ActivityID:  actID,
		Payload:     raw,
	}, nil
}

// ValidateAPNsPayloadNoRawSecrets performs defense-in-depth inspection on an encoded APNs payload
// to guarantee no raw private keys, bearer credentials, JWTs, URL passwords, or API key prefixes escape.
func ValidateAPNsPayloadNoRawSecrets(payloadBytes []byte) error {
	s := string(payloadBytes)
	switch {
	case apnsSecretPEMRegex.MatchString(s):
		return errors.New("apns payload contains raw private key material")
	case apnsSecretBearerRegex.MatchString(s):
		return errors.New("apns payload contains raw authorization credential")
	case apnsSecretJWTRegex.MatchString(s):
		return errors.New("apns payload contains raw JWT token")
	case apnsSecretPrefixRegex.MatchString(s):
		return errors.New("apns payload contains raw API key prefix")
	case apnsSecretURLRegex.MatchString(s):
		return errors.New("apns payload contains raw URL credentials")
	default:
		return nil
	}
}

type apnsAlertBody struct {
	Title string `json:"title"`
	Body  string `json:"body"`
}

type apnsAPS struct {
	Alert             apnsAlertBody `json:"alert"`
	Sound             string        `json:"sound"`
	InterruptionLevel string        `json:"interruption-level"`
}

// APNsPushPayload matches the exact wire contract for iOS time-sensitive alert banners & deep links.
type APNsPushPayload struct {
	APS      apnsAPS `json:"aps"`
	HostID   string  `json:"hostID"`
	HostName string  `json:"hostName"`
	Metric   string  `json:"metric"`
	Kind     string  `json:"kind"`
}

// ParseAPNsPrivateKey parses an Apple .p8 PKCS#8 (or SEC1) ECDSA P-256 private key from PEM or raw base64.
func ParseAPNsPrivateKey(raw string) (*ecdsa.PrivateKey, error) {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return nil, errors.New("empty APNs .p8 private key")
	}
	cleaned = strings.ReplaceAll(cleaned, `\n`, "\n")
	cleaned = strings.ReplaceAll(cleaned, "\r\n", "\n")

	var der []byte
	if block, _ := pem.Decode([]byte(cleaned)); block != nil {
		der = block.Bytes
	} else {
		b64 := strings.NewReplacer("\n", "", " ", "", "\t", "").Replace(cleaned)
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil {
			return nil, errors.New("invalid PEM or base64 encoding for APNs .p8 private key")
		}
		der = decoded
	}

	if parsed, err := x509.ParsePKCS8PrivateKey(der); err == nil {
		ecKey, ok := parsed.(*ecdsa.PrivateKey)
		if !ok {
			return nil, errors.New("APNs .p8 key is not an ECDSA private key")
		}
		if ecKey.Curve != elliptic.P256() {
			return nil, errors.New("APNs .p8 key must use P-256 (prime256v1) curve")
		}
		return ecKey, nil
	}

	if ecKey, err := x509.ParseECPrivateKey(der); err == nil {
		if ecKey.Curve != elliptic.P256() {
			return nil, errors.New("APNs EC key must use P-256 (prime256v1) curve")
		}
		return ecKey, nil
	}

	return nil, errors.New("failed to parse APNs .p8 private key (expected PKCS#8 P-256 key)")
}

// APNsNotifier delivers official Apple Push Notification service HTTP/2 pushes signed with ES256 .p8 keys.
type APNsNotifier struct {
	srv *Server

	mu            sync.Mutex
	httpClient    *http.Client
	prodBaseURL   string
	sandBaseURL   string
	nowFn         func() time.Time
	cachedJWT     string
	cachedAt      time.Time
	cachedTeamID  string
	cachedKeyID   string
	cachedKeyHash string
}

func NewAPNsNotifier(srv *Server) *APNsNotifier {
	tr := &http.Transport{
		ForceAttemptHTTP2: true,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
		MaxIdleConns:        16,
		MaxIdleConnsPerHost: 8,
		IdleConnTimeout:     90 * time.Second,
	}
	return &APNsNotifier{
		srv: srv,
		httpClient: &http.Client{
			Transport: tr,
			Timeout:   10 * time.Second,
		},
		prodBaseURL: apnsProductionDefaultURL,
		sandBaseURL: apnsSandboxDefaultURL,
		nowFn:       func() time.Time { return time.Now().UTC() },
	}
}

func (n *APNsNotifier) Name() string {
	return "apns"
}

// SetEndpointOverrides overrides production/sandbox APNs URLs and HTTP client (used by HTTP/2 tests).
func (n *APNsNotifier) SetEndpointOverrides(prodURL, sandboxURL string, client *http.Client) {
	n.mu.Lock()
	if strings.TrimSpace(prodURL) != "" {
		n.prodBaseURL = strings.TrimRight(strings.TrimSpace(prodURL), "/")
	}
	if strings.TrimSpace(sandboxURL) != "" {
		n.sandBaseURL = strings.TrimRight(strings.TrimSpace(sandboxURL), "/")
	}
	if client != nil {
		n.httpClient = client
	}
	n.mu.Unlock()
}

// SetClockForTest overrides the clock used for ES256 provider JWT caching tests.
func (n *APNsNotifier) SetClockForTest(fn func() time.Time) {
	n.mu.Lock()
	if fn != nil {
		n.nowFn = fn
	}
	n.mu.Unlock()
}

// InvalidateTokenCache clears the cached ES256 provider token when APNs credentials change.
func (n *APNsNotifier) InvalidateTokenCache() {
	n.mu.Lock()
	n.cachedJWT = ""
	n.cachedAt = time.Time{}
	n.cachedTeamID = ""
	n.cachedKeyID = ""
	n.cachedKeyHash = ""
	n.mu.Unlock()
}

func (n *APNsNotifier) providerToken(teamID, keyID, privateKeyPEM string) (string, error) {
	sum := sha256.Sum256([]byte(privateKeyPEM))
	keyHash := hex.EncodeToString(sum[:])

	n.mu.Lock()
	defer n.mu.Unlock()

	now := n.nowFn()
	if n.cachedJWT != "" &&
		n.cachedTeamID == teamID &&
		n.cachedKeyID == keyID &&
		n.cachedKeyHash == keyHash &&
		!n.cachedAt.IsZero() &&
		now.Sub(n.cachedAt) >= 0 &&
		now.Sub(n.cachedAt) < apnsTokenCacheTTL {
		return n.cachedJWT, nil
	}

	privKey, err := ParseAPNsPrivateKey(privateKeyPEM)
	if err != nil {
		return "", err
	}

	tok := jwt.NewWithClaims(jwt.SigningMethodES256, jwt.MapClaims{
		"iss": teamID,
		"iat": now.Unix(),
	})
	tok.Header["kid"] = keyID

	signed, err := tok.SignedString(privKey)
	if err != nil {
		return "", fmt.Errorf("sign APNs ES256 JWT: %w", err)
	}

	n.cachedJWT = signed
	n.cachedAt = now
	n.cachedTeamID = teamID
	n.cachedKeyID = keyID
	n.cachedKeyHash = keyHash
	return signed, nil
}

// IsConfigured reports whether official APNs delivery is enabled and credentials are present.
func (n *APNsNotifier) IsConfigured() bool {
	if n == nil || n.srv == nil || n.srv.db == nil {
		return false
	}
	st := n.srv.getSettings()
	return st.APNsEnabled &&
		strings.TrimSpace(st.APNsTeamID) != "" &&
		strings.TrimSpace(st.APNsKeyID) != "" &&
		strings.TrimSpace(st.APNsPrivateKeyPEM) != ""
}

func (n *APNsNotifier) Notify(ctx context.Context, userID string, ev AlertNotification) error {
	if n.srv == nil || n.srv.db == nil || userID == "" {
		return nil
	}

	payload := APNsPushPayload{
		APS: apnsAPS{
			Alert: apnsAlertBody{
				Title: ev.Title,
				Body:  ev.Body,
			},
			Sound:             "default",
			InterruptionLevel: "time-sensitive",
		},
		HostID:   ev.HostID,
		HostName: ev.HostName,
		Metric:   ev.Metric,
		Kind:     ev.Kind,
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	return n.SendMessage(ctx, userID, APNsOutboundMessage{
		PushType:  apnsPushTypeAlert,
		Priority:  "10",
		TokenKind: PushTokenKindAlert,
		Payload:   bodyBytes,
	})
}

// SendOutboxRecord decodes a persisted NotificationOutboxModel payload and dispatches it via APNs.
func (n *APNsNotifier) SendOutboxRecord(ctx context.Context, rec NotificationOutboxModel) error {
	if strings.TrimSpace(rec.UserID) == "" {
		return nil
	}
	var msg APNsOutboundMessage
	if err := json.Unmarshal([]byte(rec.PayloadJSON), &msg); err != nil {
		return fmt.Errorf("decode outbox APNs message %s: %w", rec.ID, err)
	}
	if len(msg.Payload) == 0 {
		return fmt.Errorf("empty APNs payload in outbox record %s", rec.ID)
	}
	if msg.CollapseID == "" && strings.TrimSpace(rec.CollapseID) != "" {
		msg.CollapseID = boundAPNsCollapseID(rec.CollapseID)
	}
	return n.SendMessage(ctx, rec.UserID, msg)
}

// SendLiveActivityPush builds and sends an ActivityKit Live Activity remote push to a user's registered tokens.
func (n *APNsNotifier) SendLiveActivityPush(ctx context.Context, userID string, in LiveActivityAPNsInput) error {
	n.mu.Lock()
	now := n.nowFn()
	n.mu.Unlock()
	msg, err := BuildLiveActivityAPNsMessage(in, now)
	if err != nil {
		return err
	}
	return n.SendMessage(ctx, userID, msg)
}

// SendMessage delivers a structured APNs HTTP/2 message (alert, background withdrawal, or liveactivity)
// to all matching device tokens owned by userID, auto-pruning 410 Unregistered tokens.
func (n *APNsNotifier) SendMessage(ctx context.Context, userID string, msg APNsOutboundMessage) error {
	if n == nil || n.srv == nil || n.srv.db == nil || userID == "" {
		return nil
	}

	st := n.srv.getSettings()
	teamID := strings.TrimSpace(st.APNsTeamID)
	keyID := strings.TrimSpace(st.APNsKeyID)
	privPEM := strings.TrimSpace(st.APNsPrivateKeyPEM)
	if !st.APNsEnabled || teamID == "" || keyID == "" || privPEM == "" {
		return nil
	}

	if err := ValidateAPNsPayloadNoRawSecrets(msg.Payload); err != nil {
		return err
	}

	tokenKind := strings.ToLower(strings.TrimSpace(msg.TokenKind))
	if tokenKind == "" {
		tokenKind = PushTokenKindAlert
	}

	q := n.srv.readerDB().Where("user_id = ?", userID)
	if tokenKind == PushTokenKindAlert {
		q = q.Where("(token_kind = '' OR token_kind = ?)", PushTokenKindAlert)
	} else {
		q = q.Where("token_kind = ?", tokenKind)
		if actID := strings.TrimSpace(msg.ActivityID); actID != "" {
			q = q.Where("activity_id = ?", actID)
		}
	}
	var devices []PushDeviceTokenModel
	if err := q.Find(&devices).Error; err != nil || len(devices) == 0 {
		return err
	}

	jwtToken, err := n.providerToken(teamID, keyID, privPEM)
	if err != nil {
		return err
	}

	n.mu.Lock()
	client := n.httpClient
	prodBase := n.prodBaseURL
	sandBase := n.sandBaseURL
	n.mu.Unlock()

	defaultBundle := strings.TrimSpace(st.APNsBundleID)
	if defaultBundle == "" {
		defaultBundle = proto.DefaultIOSBundleID
	}
	defaultEnv := strings.ToLower(strings.TrimSpace(st.APNsEnvironment))

	pushType := strings.TrimSpace(msg.PushType)
	if pushType == "" {
		pushType = apnsPushTypeAlert
	}
	priority := strings.TrimSpace(msg.Priority)
	if priority == "" {
		if pushType == apnsPushTypeBackground {
			priority = "5"
		} else {
			priority = "10"
		}
	}
	collapseID := ""
	if strings.TrimSpace(msg.CollapseID) != "" {
		collapseID = boundAPNsCollapseID(msg.CollapseID)
	}
	topicSuffix := strings.TrimSpace(msg.TopicSuffix)

	var firstErr error
	for i := range devices {
		dev := &devices[i]
		env := strings.ToLower(strings.TrimSpace(dev.Environment))
		if env == "" {
			env = defaultEnv
		}
		baseURL := prodBase
		if env == "sandbox" {
			baseURL = sandBase
		}

		topic := strings.TrimSpace(dev.BundleID)
		if topic == "" {
			topic = defaultBundle
		}
		if topicSuffix != "" && !strings.HasSuffix(topic, topicSuffix) {
			topic += topicSuffix
		}

		reqURL := baseURL + "/3/device/" + dev.DeviceToken
		req, rerr := http.NewRequestWithContext(ctx, http.MethodPost, reqURL, bytes.NewReader(msg.Payload))
		if rerr != nil {
			if firstErr == nil {
				firstErr = sanitizeAPNsRequestError(dev.ID, rerr)
			}
			continue
		}
		req.Header.Set("authorization", "bearer "+jwtToken)
		req.Header.Set("apns-push-type", pushType)
		req.Header.Set("apns-priority", priority)
		req.Header.Set("apns-topic", topic)
		req.Header.Set("content-type", "application/json")
		if collapseID != "" {
			req.Header.Set("apns-collapse-id", collapseID)
		}
		if msg.Expiration > 0 {
			req.Header.Set("apns-expiration", strconv.FormatInt(msg.Expiration, 10))
		}

		resp, derr := client.Do(req)
		if derr != nil {
			if firstErr == nil {
				firstErr = sanitizeAPNsRequestError(dev.ID, derr)
			}
			continue
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 8192))
		_ = resp.Body.Close()

		if resp.StatusCode == http.StatusGone {
			// Auto-clean 410 Unregistered device tokens immediately on the writer pool.
			_ = n.srv.db.Delete(&PushDeviceTokenModel{}, "id = ?", dev.ID).Error
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			if firstErr == nil {
				firstErr = fmt.Errorf("apns HTTP %d for device %s", resp.StatusCode, dev.ID)
			}
		}
	}

	return firstErr
}
