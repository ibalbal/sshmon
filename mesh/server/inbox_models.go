package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

const (
	// ApprovalDecisionDomainPrefix domain-separates Ed25519 approval decision signatures.
	ApprovalDecisionDomainPrefix = "airtty-approval-v1:"

	// DefaultNodeInboxCommandTTL is how long queued offline node commands remain deliverable.
	DefaultNodeInboxCommandTTL = 15 * time.Minute

	// ApprovalDecisionMaxClockSkew rejects replayed or future-dated signed decisions beyond +/-5m.
	ApprovalDecisionMaxClockSkew = 5 * time.Minute

	InboxCmdKindApprovalDecision = "approval.decision"

	InboxCmdStatusQueued    = "queued"
	InboxCmdStatusDelivered = "delivered"
	InboxCmdStatusAcked     = "acked"
	InboxCmdStatusExpired   = "expired"

	OutboxStatusPending = "pending"
	OutboxStatusSent    = "sent"
	OutboxStatusFailed  = "failed"
	OutboxStatusDead    = "dead"

	WorkspaceLifecycleActive      = "active"
	WorkspaceLifecyclePausedSleep = "paused_sleep"
	WorkspaceLifecycleInReview    = "in_review"
	WorkspaceLifecycleCompleted   = "completed"
	WorkspaceLifecycleArchived    = "archived"
	WorkspaceLifecycleFailed      = "failed"
)

func isValidWorkspaceLifecycleState(s string) bool {
	switch s {
	case WorkspaceLifecycleActive,
		WorkspaceLifecyclePausedSleep,
		WorkspaceLifecycleInReview,
		WorkspaceLifecycleCompleted,
		WorkspaceLifecycleArchived,
		WorkspaceLifecycleFailed:
		return true
	default:
		return false
	}
}

// WorkspaceModel stores redacted cross-device workspace metadata (never source code or prompts).
type WorkspaceModel struct {
	ID             string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID         string    `gorm:"column:user_id;type:varchar(64);not null;index:idx_workspaces_user_updated,priority:1;index"`
	NodeID         string    `gorm:"column:node_id;type:varchar(64);not null;index"`
	ProjectName    string    `gorm:"column:project_name;type:varchar(255);not null;default:''"`
	TitleRedacted  string    `gorm:"column:title_redacted;type:varchar(512);not null;default:''"`
	Branch         string    `gorm:"column:branch;type:varchar(255);not null;default:''"`
	LifecycleState string    `gorm:"column:lifecycle_state;type:varchar(32);not null;default:'active';index"`
	UpdatedAt      time.Time `gorm:"column:updated_at;not null;index:idx_workspaces_user_updated,priority:2"`
}

func (WorkspaceModel) TableName() string { return "workspaces" }

// WorkspaceInfo is the serialized redacted workspace projection returned by REST APIs.
type WorkspaceInfo struct {
	ID             string    `json:"id"`
	UserID         string    `json:"userId"`
	NodeID         string    `json:"nodeId"`
	ProjectName    string    `json:"projectName"`
	TitleRedacted  string    `json:"titleRedacted"`
	Branch         string    `json:"branch"`
	LifecycleState string    `json:"lifecycleState"`
	UpdatedAt      time.Time `json:"updatedAt"`
}

func (w *WorkspaceModel) ToInfo() WorkspaceInfo {
	return WorkspaceInfo{
		ID:             w.ID,
		UserID:         w.UserID,
		NodeID:         w.NodeID,
		ProjectName:    w.ProjectName,
		TitleRedacted:  w.TitleRedacted,
		Branch:         w.Branch,
		LifecycleState: w.LifecycleState,
		UpdatedAt:      w.UpdatedAt,
	}
}

// SessionEventModel stores canonical, redacted AirTTY Agent Protocol v1 events with
// idempotent uniqueness on both event_id and (user_id, session_id, seq).
type SessionEventModel struct {
	ID              string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID          string    `gorm:"column:user_id;type:varchar(64);not null;uniqueIndex:idx_session_events_user_session_seq,priority:1;index:idx_session_events_user_occurred,priority:1"`
	WorkspaceID     string    `gorm:"column:workspace_id;type:varchar(64);not null;default:'';index"`
	SessionID       string    `gorm:"column:session_id;type:varchar(64);not null;uniqueIndex:idx_session_events_user_session_seq,priority:2"`
	Seq             int64     `gorm:"column:seq;not null;uniqueIndex:idx_session_events_user_session_seq,priority:3"`
	EventID         string    `gorm:"column:event_id;type:varchar(128);not null;uniqueIndex:idx_session_events_event_id"`
	Kind            string    `gorm:"column:kind;type:varchar(64);not null;index"`
	AgentKind       string    `gorm:"column:agent_kind;type:varchar(32);not null;default:'none'"`
	Source          string    `gorm:"column:source;type:varchar(32);not null;default:''"`
	TurnState       string    `gorm:"column:turn_state;type:varchar(32);not null;default:'none'"`
	SummaryRedacted string    `gorm:"column:summary_redacted;type:varchar(1024);not null;default:''"`
	OccurredAtMs    int64     `gorm:"column:occurred_at_ms;not null;index:idx_session_events_user_occurred,priority:2"`
	CreatedAt       time.Time `gorm:"column:created_at;not null"`
}

func (SessionEventModel) TableName() string { return "session_events" }

// SessionEventInfo is the serialized redacted event record returned by inbox APIs.
type SessionEventInfo struct {
	ID              string    `json:"id"`
	UserID          string    `json:"userId"`
	WorkspaceID     string    `json:"workspaceId,omitempty"`
	SessionID       string    `json:"sessionId"`
	Seq             int64     `json:"seq"`
	EventID         string    `json:"eventId"`
	Kind            string    `json:"kind"`
	AgentKind       string    `json:"agentKind"`
	Source          string    `json:"source"`
	TurnState       string    `json:"turnState"`
	SummaryRedacted string    `json:"summaryRedacted,omitempty"`
	OccurredAtMs    int64     `json:"occurredAtUnixMs"`
	CreatedAt       time.Time `json:"createdAt"`
}

func (e *SessionEventModel) ToInfo() SessionEventInfo {
	return SessionEventInfo{
		ID:              e.ID,
		UserID:          e.UserID,
		WorkspaceID:     e.WorkspaceID,
		SessionID:       e.SessionID,
		Seq:             e.Seq,
		EventID:         e.EventID,
		Kind:            e.Kind,
		AgentKind:       e.AgentKind,
		Source:          e.Source,
		TurnState:       e.TurnState,
		SummaryRedacted: e.SummaryRedacted,
		OccurredAtMs:    e.OccurredAtMs,
		CreatedAt:       e.CreatedAt,
	}
}

// ApprovalModel stores a redacted cross-device approval request and its atomic Ed25519-signed decision.
type ApprovalModel struct {
	ID                     string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID                 string    `gorm:"column:user_id;type:varchar(64);not null;index:idx_approvals_user_status_exp,priority:1"`
	WorkspaceID            string    `gorm:"column:workspace_id;type:varchar(64);not null;default:'';index"`
	SessionID              string    `gorm:"column:session_id;type:varchar(64);not null;index"`
	NodeID                 string    `gorm:"column:node_id;type:varchar(64);not null;default:'';index"`
	AgentKind              string    `gorm:"column:agent_kind;type:varchar(32);not null"`
	ToolName               string    `gorm:"column:tool_name;type:varchar(128);not null"`
	CommandPreviewRedacted string    `gorm:"column:command_preview_redacted;type:varchar(1024);not null;default:''"`
	RiskLevel              string    `gorm:"column:risk_level;type:varchar(32);not null"`
	PolicyTier             string    `gorm:"column:policy_tier;type:varchar(32);not null"`
	Nonce                  string    `gorm:"column:nonce;type:varchar(128);not null"`
	Status                 string    `gorm:"column:status;type:varchar(32);not null;default:'pending';index:idx_approvals_user_status_exp,priority:2"`
	DecisionSource         string    `gorm:"column:decision_source;type:varchar(32);not null;default:''"`
	RequestedScope         string    `gorm:"column:requested_scope;type:varchar(32);not null;default:''"`
	EffectiveScope         string    `gorm:"column:effective_scope;type:varchar(32);not null;default:''"`
	ActorDeviceID          string    `gorm:"column:actor_device_id;type:varchar(64);not null;default:''"`
	DecisionSignature      string    `gorm:"column:decision_signature;type:varchar(512);not null;default:''"`
	ReasonRedacted         string    `gorm:"column:reason_redacted;type:varchar(512);not null;default:''"`
	ExpiresAtMs            int64     `gorm:"column:expires_at_ms;not null;index:idx_approvals_user_status_exp,priority:3"`
	DecidedAtMs            int64     `gorm:"column:decided_at_ms;not null;default:0"`
	CreatedAt              time.Time `gorm:"column:created_at;not null"`
	UpdatedAt              time.Time `gorm:"column:updated_at;not null"`
}

func (ApprovalModel) TableName() string { return "approvals" }

// ApprovalInfo is the serialized redacted approval record returned by inbox & decision APIs.
type ApprovalInfo struct {
	ID                     string    `json:"id"`
	UserID                 string    `json:"userId"`
	WorkspaceID            string    `json:"workspaceId,omitempty"`
	SessionID              string    `json:"sessionId"`
	NodeID                 string    `json:"nodeId,omitempty"`
	AgentKind              string    `json:"agentKind"`
	ToolName               string    `json:"toolName"`
	CommandPreviewRedacted string    `json:"commandPreviewRedacted,omitempty"`
	RiskLevel              string    `json:"riskLevel"`
	PolicyTier             string    `json:"policyTier"`
	Nonce                  string    `json:"nonce"`
	Status                 string    `json:"status"`
	DecisionSource         string    `json:"decisionSource,omitempty"`
	RequestedScope         string    `json:"requestedScope,omitempty"`
	EffectiveScope         string    `json:"effectiveScope,omitempty"`
	ActorDeviceID          string    `json:"actorDeviceId,omitempty"`
	DecisionSignature      string    `json:"decisionSignature,omitempty"`
	ReasonRedacted         string    `json:"reasonRedacted,omitempty"`
	ExpiresAtMs            int64     `json:"expiresAtMs"`
	DecidedAtMs            int64     `json:"decidedAtMs,omitempty"`
	CreatedAt              time.Time `json:"createdAt"`
	UpdatedAt              time.Time `json:"updatedAt"`
}

func (a *ApprovalModel) ToInfo() ApprovalInfo {
	return ApprovalInfo{
		ID:                     a.ID,
		UserID:                 a.UserID,
		WorkspaceID:            a.WorkspaceID,
		SessionID:              a.SessionID,
		NodeID:                 a.NodeID,
		AgentKind:              a.AgentKind,
		ToolName:               a.ToolName,
		CommandPreviewRedacted: a.CommandPreviewRedacted,
		RiskLevel:              a.RiskLevel,
		PolicyTier:             a.PolicyTier,
		Nonce:                  a.Nonce,
		Status:                 a.Status,
		DecisionSource:         a.DecisionSource,
		RequestedScope:         a.RequestedScope,
		EffectiveScope:         a.EffectiveScope,
		ActorDeviceID:          a.ActorDeviceID,
		DecisionSignature:      a.DecisionSignature,
		ReasonRedacted:         a.ReasonRedacted,
		ExpiresAtMs:            a.ExpiresAtMs,
		DecidedAtMs:            a.DecidedAtMs,
		CreatedAt:              a.CreatedAt,
		UpdatedAt:              a.UpdatedAt,
	}
}

// NodeInboxCommandModel queues signed commands (such as approval decisions) for target nodes
// so decisions survive brief disconnects and flush cleanly on reconnect or REST pull.
type NodeInboxCommandModel struct {
	ID           string     `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID       string     `gorm:"column:user_id;type:varchar(64);not null;index"`
	TargetNodeID string     `gorm:"column:target_node_id;type:varchar(64);not null;index:idx_node_inbox_target_status,priority:1"`
	Kind         string     `gorm:"column:kind;type:varchar(64);not null"`
	PayloadJSON  string     `gorm:"column:payload_json;type:text;not null"`
	Status       string     `gorm:"column:status;type:varchar(32);not null;default:'queued';index:idx_node_inbox_target_status,priority:2"`
	ExpiresAtMs  int64      `gorm:"column:expires_at_ms;not null;index"`
	CreatedAt    time.Time  `gorm:"column:created_at;not null"`
	DeliveredAt  *time.Time `gorm:"column:delivered_at"`
}

func (NodeInboxCommandModel) TableName() string { return "node_inbox_commands" }

// NodeInboxCommandInfo is the serialized command returned by GET /api/v1/nodes/{id}/inbox.
type NodeInboxCommandInfo struct {
	ID           string          `json:"id"`
	TargetNodeID string          `json:"targetNodeId"`
	Kind         string          `json:"kind"`
	Payload      json.RawMessage `json:"payload"`
	Status       string          `json:"status"`
	ExpiresAtMs  int64           `json:"expiresAtMs"`
	CreatedAt    time.Time       `json:"createdAt"`
	DeliveredAt  *time.Time      `json:"deliveredAt,omitempty"`
}

func (c *NodeInboxCommandModel) ToInfo() NodeInboxCommandInfo {
	raw := json.RawMessage(c.PayloadJSON)
	if !json.Valid(raw) {
		raw = json.RawMessage(`{}`)
	}
	return NodeInboxCommandInfo{
		ID:           c.ID,
		TargetNodeID: c.TargetNodeID,
		Kind:         c.Kind,
		Payload:      raw,
		Status:       c.Status,
		ExpiresAtMs:  c.ExpiresAtMs,
		CreatedAt:    c.CreatedAt,
		DeliveredAt:  c.DeliveredAt,
	}
}

// ApprovalCommandPayload is the redacted signed decision payload forwarded to target nodes
// via /ws/signal or node_inbox_commands.
type ApprovalCommandPayload struct {
	CommandID         string              `json:"commandId"`
	ApprovalID        string              `json:"approvalId"`
	WorkspaceID       string              `json:"workspaceId,omitempty"`
	SessionID         string              `json:"sessionId"`
	NodeID            string              `json:"nodeId"`
	Allow             bool                `json:"allow"`
	Scope             proto.ApprovalScope `json:"scope"`
	RequestedScope    proto.ApprovalScope `json:"requestedScope"`
	ScopeDowngraded   bool                `json:"scopeDowngraded,omitempty"`
	Nonce             string              `json:"nonce"`
	Status            string              `json:"status"`
	DecisionSource    string              `json:"decisionSource"`
	ActorDeviceID     string              `json:"actorDeviceId"`
	DecisionSignature string              `json:"decisionSignature"`
	ReasonRedacted    string              `json:"reasonRedacted,omitempty"`
	DecidedAtUnixMs   int64               `json:"decidedAtUnixMs"`
}

// NotificationOutboxModel persists outgoing APNs deliveries for bounded exponential-backoff retry.
type NotificationOutboxModel struct {
	ID            string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID        string    `gorm:"column:user_id;type:varchar(64);not null;index"`
	ApprovalID    string    `gorm:"column:approval_id;type:varchar(64);not null;default:'';index"`
	Category      string    `gorm:"column:category;type:varchar(64);not null"`
	CollapseID    string    `gorm:"column:collapse_id;type:varchar(128);not null;default:'';index"`
	PayloadJSON   string    `gorm:"column:payload_json;type:text;not null"`
	Status        string    `gorm:"column:status;type:varchar(32);not null;default:'pending';index:idx_notif_outbox_status_next,priority:1"`
	Attempts      int       `gorm:"column:attempts;not null;default:0"`
	NextAttemptAt time.Time `gorm:"column:next_attempt_at;not null;index:idx_notif_outbox_status_next,priority:2"`
	LastError     string    `gorm:"column:last_error;type:varchar(512);not null;default:''"`
	CreatedAt     time.Time `gorm:"column:created_at;not null"`
}

func (NotificationOutboxModel) TableName() string { return "notification_outbox" }

func hasControlChars(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}

func generateApprovalNonce() (string, error) {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", fmt.Errorf("generate approval nonce: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(buf[:]), nil
}

// ApprovalDecisionSigningMessage constructs the canonical domain-separated string signed by
// an approved same-account device's Ed25519 key when resolving an approval.
func ApprovalDecisionSigningMessage(id string, allow bool, scope proto.ApprovalScope, nonce string, tsMs int64) string {
	allowStr := "false"
	if allow {
		allowStr = "true"
	}
	return ApprovalDecisionDomainPrefix + "\n" +
		id + "\n" +
		allowStr + "\n" +
		string(scope) + "\n" +
		nonce + "\n" +
		strconv.FormatInt(tsMs, 10)
}

// SignApprovalDecision signs the canonical approval decision string using Ed25519 and returns
// an unpadded base64url signature matching the iOS/macOS wire format.
func SignApprovalDecision(priv ed25519.PrivateKey, id string, allow bool, scope proto.ApprovalScope, nonce string, tsMs int64) (string, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return "", errors.New("invalid Ed25519 private key size")
	}
	msg := ApprovalDecisionSigningMessage(id, allow, scope, nonce, tsMs)
	sig := ed25519.Sign(priv, []byte(msg))
	return base64.RawURLEncoding.EncodeToString(sig), nil
}

// DecodeEd25519Signature parses a 64-byte Ed25519 signature encoded in raw/padded base64url or standard base64,
// returning the raw bytes and canonical unpadded base64url representation.
func DecodeEd25519Signature(raw string) ([]byte, string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, "", errors.New("empty signature")
	}
	encodings := []*base64.Encoding{
		base64.RawURLEncoding,
		base64.URLEncoding,
		base64.StdEncoding,
		base64.RawStdEncoding,
	}
	for _, enc := range encodings {
		if decoded, err := enc.DecodeString(s); err == nil && len(decoded) == ed25519.SignatureSize {
			out := make([]byte, ed25519.SignatureSize)
			copy(out, decoded)
			return out, base64.RawURLEncoding.EncodeToString(out), nil
		}
	}
	return nil, "", errors.New("invalid 64-byte Ed25519 signature")
}

// VerifyApprovalDecisionSignature verifies an Ed25519 approval decision signature against pub
// and enforces a symmetric +/- ApprovalDecisionMaxClockSkew window against now.
func VerifyApprovalDecisionSignature(
	pub ed25519.PublicKey,
	id string,
	allow bool,
	scope proto.ApprovalScope,
	nonce string,
	tsMs int64,
	signature string,
	now time.Time,
) (string, error) {
	if len(pub) != ed25519.PublicKeySize {
		return "", errors.New("invalid Ed25519 public key")
	}
	if tsMs <= 0 {
		return "", errors.New("decidedAtUnixMs must be positive")
	}
	skewMs := now.UTC().UnixMilli() - tsMs
	maxSkewMs := ApprovalDecisionMaxClockSkew.Milliseconds()
	if skewMs < -maxSkewMs || skewMs > maxSkewMs {
		return "", errors.New("decision timestamp outside allowed clock skew window")
	}
	sigBytes, canonicalSig, err := DecodeEd25519Signature(signature)
	if err != nil {
		return "", err
	}
	msg := ApprovalDecisionSigningMessage(id, allow, scope, nonce, tsMs)
	if !ed25519.Verify(pub, []byte(msg), sigBytes) {
		return "", errors.New("invalid Ed25519 decision signature")
	}
	return canonicalSig, nil
}
