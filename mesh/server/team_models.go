package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	// TeamRole constants define the strict RBAC role hierarchy for AirTTY teams.
	TeamRoleOwner    = "owner"
	TeamRoleAdmin    = "admin"
	TeamRoleOperator = "operator"
	TeamRoleApprover = "approver"
	TeamRoleViewer   = "viewer"

	// AuditGenesisPrevHash is the 64-zero previous hash for a team's seq=1 genesis audit entry.
	AuditGenesisPrevHash  = "0000000000000000000000000000000000000000000000000000000000000000"
	auditHashDomainPrefix = "airtty-audit-v1:"
	maxAuditSummaryBytes  = 1024
	defaultAuditListLimit = 50
	maxAuditListLimit     = 200
	maxAuditExportLimit   = 1000

	// Collaborative share session modes.
	ShareCollabModeReadonlySpectate = "readonly_spectate"
	ShareCollabModeCollabApprove    = "collab_approve"

	// Bi-directional team connector providers.
	ConnectorProviderSlack  = "slack"
	ConnectorProviderLinear = "linear"

	maxTeamJSONBodyBytes    = 64 * 1024
	maxConnectorBodyBytes   = 256 * 1024
	maxConnectorReplaySkew  = 300 * time.Second
	minConnectorSecretBytes = 16
	maxConnectorSecretBytes = 512
	connectorSecretEncPref  = "enc:v1:"
)

// TeamRoleRank returns the monotonic hierarchy level for a team role (0 if invalid).
func TeamRoleRank(role string) int {
	switch role {
	case TeamRoleViewer:
		return 1
	case TeamRoleApprover:
		return 2
	case TeamRoleOperator:
		return 3
	case TeamRoleAdmin:
		return 4
	case TeamRoleOwner:
		return 5
	default:
		return 0
	}
}

// IsValidTeamRole reports whether role is one of the five canonical AirTTY team roles.
func IsValidTeamRole(role string) bool {
	return TeamRoleRank(role) > 0
}

// TeamRoleAtLeast reports whether role meets or exceeds minimum in the hierarchy.
func TeamRoleAtLeast(role, minimum string) bool {
	r := TeamRoleRank(role)
	m := TeamRoleRank(minimum)
	return r > 0 && m > 0 && r >= m
}

// TeamRolePermissions captures explicit capability flags for a team role.
type TeamRolePermissions struct {
	CanReadTeam         bool `json:"canReadTeam"`
	CanManageMembers    bool `json:"canManageMembers"`
	CanGrantAdminOrOwn  bool `json:"canGrantAdminOrOwner"`
	CanExportAudit      bool `json:"canExportAudit"`
	CanManageConnectors bool `json:"canManageConnectors"`
	CanOperateSessions  bool `json:"canOperateSessions"`
	CanApproveTierAB    bool `json:"canApproveTierAB"`
	CanApproveTierC     bool `json:"canApproveTierC"`
}

// PermissionsForTeamRole returns the RBAC capability matrix row for role.
// Tier C approvals remain strictly non-delegable to team roles (owner Ed25519 device only, N8).
func PermissionsForTeamRole(role string) TeamRolePermissions {
	switch role {
	case TeamRoleOwner:
		return TeamRolePermissions{
			CanReadTeam:         true,
			CanManageMembers:    true,
			CanGrantAdminOrOwn:  true,
			CanExportAudit:      true,
			CanManageConnectors: true,
			CanOperateSessions:  true,
			CanApproveTierAB:    true,
			CanApproveTierC:     false,
		}
	case TeamRoleAdmin:
		return TeamRolePermissions{
			CanReadTeam:         true,
			CanManageMembers:    true,
			CanGrantAdminOrOwn:  false,
			CanExportAudit:      true,
			CanManageConnectors: true,
			CanOperateSessions:  true,
			CanApproveTierAB:    true,
			CanApproveTierC:     false,
		}
	case TeamRoleOperator:
		return TeamRolePermissions{
			CanReadTeam:        true,
			CanOperateSessions: true,
		}
	case TeamRoleApprover:
		return TeamRolePermissions{
			CanReadTeam:      true,
			CanApproveTierAB: true,
		}
	case TeamRoleViewer:
		return TeamRolePermissions{
			CanReadTeam: true,
		}
	default:
		return TeamRolePermissions{}
	}
}

// CanManageTeamMembers reports whether actorRole may invite, update, or remove team members.
func CanManageTeamMembers(actorRole string) bool {
	return actorRole == TeamRoleOwner || actorRole == TeamRoleAdmin
}

// CanGrantTeamRole reports whether actorRole may assign targetRole when adding a member.
// Only owners may grant admin or owner roles.
func CanGrantTeamRole(actorRole, targetRole string) bool {
	if !IsValidTeamRole(targetRole) {
		return false
	}
	if actorRole == TeamRoleOwner {
		return true
	}
	if actorRole == TeamRoleAdmin {
		return targetRole == TeamRoleOperator || targetRole == TeamRoleApprover || targetRole == TeamRoleViewer
	}
	return false
}

// CanModifyTeamMember reports whether actorRole may change a member's role from existingRole to newRole.
// Admins cannot modify owners or peer admins, nor promote anyone to admin or owner.
func CanModifyTeamMember(actorRole, existingRole, newRole string) bool {
	if !IsValidTeamRole(existingRole) || !IsValidTeamRole(newRole) {
		return false
	}
	if actorRole == TeamRoleOwner {
		return true
	}
	if actorRole == TeamRoleAdmin {
		if existingRole == TeamRoleOwner || existingRole == TeamRoleAdmin {
			return false
		}
		return CanGrantTeamRole(actorRole, newRole)
	}
	return false
}

// CanRemoveTeamMember reports whether actorRole may remove a member currently holding targetRole.
// Sole-owner protection is enforced separately inside a serialized database transaction.
func CanRemoveTeamMember(actorRole, targetRole string) bool {
	if !IsValidTeamRole(targetRole) {
		return false
	}
	if actorRole == TeamRoleOwner {
		return true
	}
	if actorRole == TeamRoleAdmin {
		return targetRole != TeamRoleOwner && targetRole != TeamRoleAdmin
	}
	return false
}

// CanExportTeamAudit reports whether actorRole may export team audit logs as NDJSON.
func CanExportTeamAudit(actorRole string) bool {
	return actorRole == TeamRoleOwner || actorRole == TeamRoleAdmin
}

// CanManageTeamConnectors reports whether actorRole may rotate team connector signing secrets.
func CanManageTeamConnectors(actorRole string) bool {
	return actorRole == TeamRoleOwner || actorRole == TeamRoleAdmin
}

// ============================================================================
// GORM Models (SQLite & MySQL 8.4 utf8mb4 compatible)
// ============================================================================

// TeamModel represents an isolated AirTTY governance team.
type TeamModel struct {
	ID              string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	Name            string    `gorm:"column:name;type:varchar(128);not null"`
	Slug            string    `gorm:"column:slug;type:varchar(64);uniqueIndex;not null"`
	CreatedByUserID string    `gorm:"column:created_by_user_id;type:varchar(64);not null;index"`
	CreatedAtMs     int64     `gorm:"column:created_at_ms;not null"`
	CreatedAt       time.Time `gorm:"column:created_at;not null"`
	UpdatedAt       time.Time `gorm:"column:updated_at;not null"`
}

func (TeamModel) TableName() string { return "teams" }

// TeamMemberModel maps a user to a team with an explicit RBAC role.
type TeamMemberModel struct {
	ID            string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	TeamID        string    `gorm:"column:team_id;type:varchar(64);not null;uniqueIndex:idx_team_members_team_user,priority:1;index"`
	UserID        string    `gorm:"column:user_id;type:varchar(64);not null;uniqueIndex:idx_team_members_team_user,priority:2;index"`
	Role          string    `gorm:"column:role;type:varchar(32);not null;index"`
	AddedByUserID string    `gorm:"column:added_by_user_id;type:varchar(64);not null"`
	CreatedAtMs   int64     `gorm:"column:created_at_ms;not null"`
	CreatedAt     time.Time `gorm:"column:created_at;not null"`
	UpdatedAt     time.Time `gorm:"column:updated_at;not null"`
}

func (TeamMemberModel) TableName() string { return "team_members" }

// TeamAuditLogModel stores a single entry in a team's tamper-evident SHA-256 hash chain.
type TeamAuditLogModel struct {
	ID              string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	TeamID          string    `gorm:"column:team_id;type:varchar(64);not null;uniqueIndex:idx_team_audit_team_seq,priority:1;index"`
	Seq             int64     `gorm:"column:seq;not null;uniqueIndex:idx_team_audit_team_seq,priority:2"`
	ActorUserID     string    `gorm:"column:actor_user_id;type:varchar(64);not null;index"`
	ActorUsername   string    `gorm:"column:actor_username;type:varchar(64);not null;default:''"`
	Action          string    `gorm:"column:action;type:varchar(64);not null;index"`
	TargetType      string    `gorm:"column:target_type;type:varchar(64);not null;default:''"`
	TargetID        string    `gorm:"column:target_id;type:varchar(64);not null;default:''"`
	SummaryRedacted string    `gorm:"column:summary_redacted;type:varchar(1024);not null;default:''"`
	PrevHash        string    `gorm:"column:prev_hash;type:varchar(64);not null"`
	EntryHash       string    `gorm:"column:entry_hash;type:varchar(64);not null"`
	CreatedAtMs     int64     `gorm:"column:created_at_ms;not null;index"`
	CreatedAt       time.Time `gorm:"column:created_at;not null"`
}

func (TeamAuditLogModel) TableName() string { return "team_audit_logs" }

// ShareSessionCollabModel attaches collaboration & delegated Tier A/B approval settings to a ShareCodeModel.
// AllowApprovalTierC is always forced to false per N8.
type ShareSessionCollabModel struct {
	ID                 string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	ShareID            string    `gorm:"column:share_id;type:varchar(64);uniqueIndex;not null"`
	Mode               string    `gorm:"column:mode;type:varchar(32);not null;default:'readonly_spectate'"`
	AllowApprovalTierA bool      `gorm:"column:allow_approval_tier_a;not null;default:false"`
	AllowApprovalTierB bool      `gorm:"column:allow_approval_tier_b;not null;default:false"`
	AllowApprovalTierC bool      `gorm:"column:allow_approval_tier_c;not null;default:false"`
	UpdatedAtMs        int64     `gorm:"column:updated_at_ms;not null;default:0"`
	CreatedAt          time.Time `gorm:"column:created_at;not null"`
	UpdatedAt          time.Time `gorm:"column:updated_at;not null"`
}

func (ShareSessionCollabModel) TableName() string { return "share_session_collabs" }

// TeamConnectorSecretModel stores an encrypted per-team signing secret and delivery telemetry
// for inbound Slack or Linear webhooks. SigningSecret is never returned in API responses.
type TeamConnectorSecretModel struct {
	ID            string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	TeamID        string    `gorm:"column:team_id;type:varchar(64);not null;uniqueIndex:idx_team_connectors_team_provider,priority:1;index"`
	Provider      string    `gorm:"column:provider;type:varchar(32);not null;uniqueIndex:idx_team_connectors_team_provider,priority:2"`
	SigningSecret string    `gorm:"column:signing_secret;type:varchar(1024);not null" json:"-"`
	LastEventAtMs int64     `gorm:"column:last_event_at_ms;not null;default:0"`
	LastStatus    string    `gorm:"column:last_status;type:varchar(64);not null;default:''"`
	CreatedAt     time.Time `gorm:"column:created_at;not null"`
	UpdatedAt     time.Time `gorm:"column:updated_at;not null"`
}

func (TeamConnectorSecretModel) TableName() string { return "team_connector_secrets" }

// RelayRegionModel stores an administrator-registered regional SMUR/WSS relay endpoint.
type RelayRegionModel struct {
	ID             string    `gorm:"column:id;primaryKey;type:varchar(64)"`
	RegionCode     string    `gorm:"column:region_code;type:varchar(64);uniqueIndex;not null"`
	DisplayName    string    `gorm:"column:display_name;type:varchar(128);not null"`
	EndpointURL    string    `gorm:"column:endpoint_url;type:varchar(512);not null"`
	UDPRelayHost   string    `gorm:"column:udp_relay_host;type:varchar(191);not null;default:''"`
	UDPRelayPort   int       `gorm:"column:udp_relay_port;not null;default:0"`
	Weight         int       `gorm:"column:weight;not null;default:100"`
	Healthy        bool      `gorm:"column:healthy;not null;default:false;index"`
	ActiveSessions int       `gorm:"column:active_sessions;not null;default:0"`
	RTTMsHint      int       `gorm:"column:rtt_ms_hint;not null;default:0"`
	UpdatedAtMs    int64     `gorm:"column:updated_at_ms;not null"`
	CreatedAt      time.Time `gorm:"column:created_at;not null"`
	UpdatedAt      time.Time `gorm:"column:updated_at;not null"`
}

func (RelayRegionModel) TableName() string { return "relay_regions" }

// ============================================================================
// Wire DTOs
// ============================================================================

// TeamSummary is the wire representation returned by GET/POST /api/v1/teams.
type TeamSummary struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	Slug            string `json:"slug"`
	MyRole          string `json:"myRole"`
	MemberCount     int    `json:"memberCount"`
	CreatedAtUnixMs int64  `json:"createdAtUnixMs"`
}

// TeamMemberInfo is the wire representation for team member endpoints.
type TeamMemberInfo struct {
	ID              string `json:"id"`
	TeamID          string `json:"teamId"`
	UserID          string `json:"userId"`
	Username        string `json:"username"`
	Role            string `json:"role"`
	AddedByUserID   string `json:"addedByUserId"`
	CreatedAtUnixMs int64  `json:"createdAtUnixMs"`
}

// TeamAuditEntryInfo is the wire representation for audit log queries and NDJSON exports.
type TeamAuditEntryInfo struct {
	Seq             int64  `json:"seq"`
	ID              string `json:"id"`
	TeamID          string `json:"teamId"`
	ActorUserID     string `json:"actorUserId"`
	ActorUsername   string `json:"actorUsername"`
	Action          string `json:"action"`
	TargetType      string `json:"targetType"`
	TargetID        string `json:"targetId"`
	SummaryRedacted string `json:"summaryRedacted"`
	PrevHash        string `json:"prevHash"`
	EntryHash       string `json:"entryHash"`
	CreatedAtUnixMs int64  `json:"createdAtUnixMs"`
}

func (m *TeamAuditLogModel) ToInfo() TeamAuditEntryInfo {
	return TeamAuditEntryInfo{
		Seq:             m.Seq,
		ID:              m.ID,
		TeamID:          m.TeamID,
		ActorUserID:     m.ActorUserID,
		ActorUsername:   m.ActorUsername,
		Action:          m.Action,
		TargetType:      m.TargetType,
		TargetID:        m.TargetID,
		SummaryRedacted: m.SummaryRedacted,
		PrevHash:        m.PrevHash,
		EntryHash:       m.EntryHash,
		CreatedAtUnixMs: m.CreatedAtMs,
	}
}

// AuditChainVerifyResult summarizes SHA-256 hash-chain verification for a team.
type AuditChainVerifyResult struct {
	TeamID         string `json:"teamId"`
	Valid          bool   `json:"valid"`
	CheckedCount   int    `json:"checkedCount"`
	HeadSeq        int64  `json:"headSeq"`
	HeadHash       string `json:"headHash"`
	FirstBrokenSeq int64  `json:"firstBrokenSeq"`
	Error          string `json:"error"`
}

// ShareCollabInfo is the wire representation for GET/PUT /api/v1/shares/{id}/collab.
type ShareCollabInfo struct {
	ShareID            string `json:"shareId"`
	Mode               string `json:"mode"`
	AllowApprovalTierA bool   `json:"allowApprovalTierA"`
	AllowApprovalTierB bool   `json:"allowApprovalTierB"`
	AllowApprovalTierC bool   `json:"allowApprovalTierC"`
	UpdatedAtUnixMs    int64  `json:"updatedAtUnixMs"`
}

// TeamConnectorStatusInfo exposes per-provider configuration status without ever leaking secrets.
type TeamConnectorStatusInfo struct {
	Provider          string `json:"provider"`
	Configured        bool   `json:"configured"`
	TeamID            string `json:"teamId"`
	LastEventAtUnixMs int64  `json:"lastEventAtUnixMs"`
	LastStatus        string `json:"lastStatus"`
}

// RelayRegionInfo is the wire representation for regional relay endpoints.
type RelayRegionInfo struct {
	ID              string `json:"id"`
	RegionCode      string `json:"regionCode"`
	DisplayName     string `json:"displayName"`
	EndpointURL     string `json:"endpointUrl"`
	UDPRelayHost    string `json:"udpRelayHost"`
	UDPRelayPort    int    `json:"udpRelayPort"`
	Weight          int    `json:"weight"`
	Healthy         bool   `json:"healthy"`
	ActiveSessions  int    `json:"activeSessions"`
	RTTMsHint       int    `json:"rttMsHint"`
	UpdatedAtUnixMs int64  `json:"updatedAtUnixMs"`
}

func (r *RelayRegionModel) ToInfo() RelayRegionInfo {
	return RelayRegionInfo{
		ID:              r.ID,
		RegionCode:      r.RegionCode,
		DisplayName:     r.DisplayName,
		EndpointURL:     r.EndpointURL,
		UDPRelayHost:    r.UDPRelayHost,
		UDPRelayPort:    r.UDPRelayPort,
		Weight:          r.Weight,
		Healthy:         r.Healthy,
		ActiveSessions:  r.ActiveSessions,
		RTTMsHint:       r.RTTMsHint,
		UpdatedAtUnixMs: r.UpdatedAtMs,
	}
}

// ============================================================================
// Canonical Hash & Redaction Helpers
// ============================================================================

// ComputeTeamAuditEntryHash computes the canonical SHA-256 lowercase hex digest for a team audit entry:
// sha256("airtty-audit-v1:" + json.Marshal([]any{teamId, seq, actorUserId, action, targetType, targetId, summaryRedacted, createdAtUnixMs, prevHash})).
func ComputeTeamAuditEntryHash(
	teamID string,
	seq int64,
	actorUserID string,
	action string,
	targetType string,
	targetID string,
	summaryRedacted string,
	createdAtUnixMs int64,
	prevHash string,
) (string, error) {
	encoded, err := json.Marshal([]any{
		teamID,
		seq,
		actorUserID,
		action,
		targetType,
		targetID,
		summaryRedacted,
		createdAtUnixMs,
		prevHash,
	})
	if err != nil {
		return "", err
	}
	h := sha256.New()
	_, _ = h.Write([]byte(auditHashDomainPrefix))
	_, _ = h.Write(encoded)
	return hex.EncodeToString(h.Sum(nil)), nil
}

// redactTeamAuditSummary scrubs credentials/tokens/control sequences via proto.RedactPreview
// and clamps the result to at most maxAuditSummaryBytes (1024) valid UTF-8 bytes.
func redactTeamAuditSummary(raw string) string {
	redacted := proto.RedactPreview(raw, maxAuditSummaryBytes)
	return clampUTF8Bytes(redacted, maxAuditSummaryBytes)
}

func clampUTF8Bytes(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return strings.TrimSpace(s[:cut])
}

func hasUnicodeControlOrLineSep(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			return true
		}
	}
	return false
}

func isValidTeamResourceID(id string) bool {
	if id == "" || len(id) > 64 || hasControlChars(id) {
		return false
	}
	if strings.ContainsAny(id, "/\\") || id == "." || id == ".." {
		return false
	}
	return utf8.ValidString(id)
}
