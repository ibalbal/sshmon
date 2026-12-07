package server

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"sshmon/mesh/dispatch"
)

const (
	// GateDecisionDomainPrefix matches SSHMonKit and mesh/dispatch byte-for-byte.
	GateDecisionDomainPrefix = dispatch.GateDecisionDomainPrefix

	// InboxCmdKindGateDecision identifies signed DecisionGate resolutions queued for target nodes.
	InboxCmdKindGateDecision = "gate.decision"

	maxPendingGatesLimit  = 200
	maxWebhookBodyBytes   = 1 << 20 // 1 MiB
	maxWebhookSecretBytes = 256
)

// DecisionGateModel persists a redacted cross-device human DecisionGate and its atomic Ed25519-signed decision.
type DecisionGateModel struct {
	ID                string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID            string    `gorm:"column:user_id;type:varchar(64);not null;index:idx_decision_gates_user_status_exp,priority:1;index"`
	RunID             string    `gorm:"column:run_id;type:varchar(64);not null;index"`
	NodeID            string    `gorm:"column:node_id;type:varchar(64);not null;default:'';index"`
	Question          string    `gorm:"column:question;type:varchar(512);not null"`
	ContextRedacted   string    `gorm:"column:context_redacted;type:varchar(2048);not null;default:''"`
	OptionsJSON       string    `gorm:"column:options_json;type:text;not null"`
	Nonce             string    `gorm:"column:nonce;type:varchar(128);not null"`
	Status            string    `gorm:"column:status;type:varchar(32);not null;default:'pending';index:idx_decision_gates_user_status_exp,priority:2"`
	SelectedOption    string    `gorm:"column:selected_option;type:varchar(256);not null;default:''"`
	Reason            string    `gorm:"column:reason;type:varchar(512);not null;default:''"`
	TimeoutSec        int64     `gorm:"column:timeout_sec;not null;default:1800"`
	CreatedAtMs       int64     `gorm:"column:created_at_ms;not null"`
	ExpiresAtMs       int64     `gorm:"column:expires_at_ms;not null;index:idx_decision_gates_user_status_exp,priority:3"`
	DecidedAtMs       int64     `gorm:"column:decided_at_ms;not null;default:0"`
	ActorDeviceID     string    `gorm:"column:actor_device_id;type:varchar(64);not null;default:''"`
	DecisionSignature string    `gorm:"column:decision_signature;type:varchar(512);not null;default:''"`
	CreatedAt         time.Time `gorm:"column:created_at;not null"`
	UpdatedAt         time.Time `gorm:"column:updated_at;not null"`
}

func (DecisionGateModel) TableName() string { return "decision_gates" }

func (g *DecisionGateModel) Options() []string {
	if strings.TrimSpace(g.OptionsJSON) == "" {
		return []string{}
	}
	var opts []string
	if err := json.Unmarshal([]byte(g.OptionsJSON), &opts); err != nil || opts == nil {
		return []string{}
	}
	return opts
}

func (g *DecisionGateModel) ToRecord() dispatch.DecisionGateRecord {
	return dispatch.DecisionGateRecord{
		ID:                g.ID,
		RunID:             g.RunID,
		NodeID:            g.NodeID,
		Question:          g.Question,
		ContextRedacted:   g.ContextRedacted,
		Options:           g.Options(),
		Nonce:             g.Nonce,
		Status:            dispatch.DecisionGateStatus(g.Status),
		SelectedOption:    g.SelectedOption,
		Reason:            g.Reason,
		TimeoutSec:        g.TimeoutSec,
		CreatedAtUnixMs:   g.CreatedAtMs,
		ExpiresAtUnixMs:   g.ExpiresAtMs,
		DecidedAtUnixMs:   g.DecidedAtMs,
		ActorDeviceID:     g.ActorDeviceID,
		DecisionSignature: g.DecisionSignature,
	}
}

// GateCommandPayload is queued inside node_inbox_commands upon signed DecisionGate resolution.
type GateCommandPayload struct {
	CommandID         string `json:"commandId"`
	GateID            string `json:"gateId"`
	RunID             string `json:"runId"`
	NodeID            string `json:"nodeId"`
	Allow             bool   `json:"allow"`
	SelectedOption    string `json:"selectedOption,omitempty"`
	Nonce             string `json:"nonce"`
	Status            string `json:"status"`
	ActorDeviceID     string `json:"actorDeviceId"`
	DecisionSignature string `json:"decisionSignature"`
	Reason            string `json:"reason,omitempty"`
	DecidedAtUnixMs   int64  `json:"decidedAtUnixMs"`
}

// WebhookSecretModel stores a per-user HMAC-SHA256 secret for inbound github/sentry webhooks.
type WebhookSecretModel struct {
	ID        string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID    string    `gorm:"column:user_id;type:varchar(64);not null;uniqueIndex:idx_webhook_secrets_user_provider,priority:1;index"`
	Provider  string    `gorm:"column:provider;type:varchar(32);not null;uniqueIndex:idx_webhook_secrets_user_provider,priority:2"`
	Secret    string    `gorm:"column:secret;type:varchar(256);not null"`
	CreatedAt time.Time `gorm:"column:created_at;not null"`
	UpdatedAt time.Time `gorm:"column:updated_at;not null"`
}

func (WebhookSecretModel) TableName() string { return "webhook_secrets" }

// WebhookEventModel stores redacted accepted webhook triggers and enforces tenant-scoped DB delivery replay uniqueness.
type WebhookEventModel struct {
	ID              string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	UserID          string    `gorm:"column:user_id;type:varchar(64);not null;default:'';uniqueIndex:idx_webhook_events_user_provider_delivery,priority:1;index"`
	Provider        string    `gorm:"column:provider;type:varchar(32);not null;uniqueIndex:idx_webhook_events_user_provider_delivery,priority:2;index"`
	DeliveryID      string    `gorm:"column:delivery_id;type:varchar(128);not null;uniqueIndex:idx_webhook_events_user_provider_delivery,priority:3"`
	NodeID          string    `gorm:"column:node_id;type:varchar(64);not null;default:''"`
	MetricKind      string    `gorm:"column:metric_kind;type:varchar(64);not null;default:''"`
	IncidentID      string    `gorm:"column:incident_id;type:varchar(128);not null;default:''"`
	IncidentKey     string    `gorm:"column:incident_key;type:varchar(256);not null;index"`
	Deduplicated    bool      `gorm:"column:deduplicated;not null;default:false"`
	SummaryRedacted string    `gorm:"column:summary_redacted;type:varchar(512);not null;default:''"`
	CreatedAt       time.Time `gorm:"column:created_at;not null"`
}

func (WebhookEventModel) TableName() string { return "webhook_events" }

// GateDecisionSigningMessage builds the canonical domain-separated payload:
// "airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>".
func GateDecisionSigningMessage(id string, allow bool, option, nonce string, tsMs int64) string {
	return dispatch.GateDecisionSigningMessage(id, allow, option, nonce, tsMs)
}

// BuildGateDecisionSigningMessage validates framing constraints (rejecting empty/whitespace-padded
// id or nonce, non-positive tsMs, and C0/DEL/C1/U+2028/U+2029 control runes) and builds:
// "airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>".
func BuildGateDecisionSigningMessage(id string, allow bool, option, nonce string, tsMs int64) (string, error) {
	return dispatch.BuildGateDecisionSigningMessage(id, allow, option, nonce, tsMs)
}

// SignGateDecision validates framing and signs the canonical gate decision payload using Ed25519 (unpadded base64url).
func SignGateDecision(priv ed25519.PrivateKey, id string, allow bool, option, nonce string, tsMs int64) (string, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return "", errors.New("invalid Ed25519 private key size")
	}
	msg, err := dispatch.BuildGateDecisionSigningMessage(id, allow, option, nonce, tsMs)
	if err != nil {
		return "", err
	}
	sig := ed25519.Sign(priv, []byte(msg))
	return base64.RawURLEncoding.EncodeToString(sig), nil
}

// VerifyGateDecisionSignature validates framing, verifies an Ed25519 DecisionGate signature,
// and enforces +/-5m clock skew.
func VerifyGateDecisionSignature(
	pub ed25519.PublicKey,
	id string,
	allow bool,
	option string,
	nonce string,
	tsMs int64,
	signature string,
	now time.Time,
) (string, error) {
	if len(pub) != ed25519.PublicKeySize {
		return "", errors.New("invalid Ed25519 public key")
	}
	msg, err := dispatch.BuildGateDecisionSigningMessage(id, allow, option, nonce, tsMs)
	if err != nil {
		return "", err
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
	if !ed25519.Verify(pub, []byte(msg), sigBytes) {
		return "", errors.New("invalid Ed25519 gate decision signature")
	}
	return canonicalSig, nil
}
