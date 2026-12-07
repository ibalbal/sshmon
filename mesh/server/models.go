package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"
	_ "github.com/ncruces/go-sqlite3/embed"
	"github.com/ncruces/go-sqlite3/gormlite"
	"gorm.io/driver/mysql"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"

	"sshmon/mesh/proto"
)

type UserModel struct {
	ID                     string    `gorm:"primaryKey;type:varchar(64)"`
	Username               string    `gorm:"type:varchar(64);uniqueIndex;not null"`
	PasswordHash           string    `gorm:"type:varchar(255);not null"`
	Role                   string    `gorm:"type:varchar(16);not null;index"`
	Disabled               bool      `gorm:"not null;default:false"`
	MaxNodes               int       `gorm:"not null;default:20"`
	RelayKbpsCap           int       `gorm:"not null;default:4096"`
	TokenVersion           int       `gorm:"not null;default:1"`
	TOTPEnabled            bool      `gorm:"not null;default:false"`
	TOTPSecret             string    `gorm:"type:varchar(128)"`
	TOTPPendingSecret      string    `gorm:"type:varchar(128)"`
	TOTPRecoveryHashesJSON string    `gorm:"type:text"`
	RequireNodeApproval    bool      `gorm:"not null;default:false"`
	CreatedAt              time.Time `gorm:"not null"`
	UpdatedAt              time.Time `gorm:"not null"`
}

func (UserModel) TableName() string { return "users" }

func (u *UserModel) ToProto() proto.UserInfo {
	return proto.UserInfo{
		ID:                  u.ID,
		Username:            u.Username,
		Role:                u.Role,
		Disabled:            u.Disabled,
		MaxNodes:            u.MaxNodes,
		RelayKbpsCap:        u.RelayKbpsCap,
		TOTPEnabled:         u.TOTPEnabled,
		RequireNodeApproval: u.RequireNodeApproval,
		CreatedAt:           u.CreatedAt,
	}
}

type NodeModel struct {
	ID                       string    `gorm:"primaryKey;type:varchar(64)"`
	OwnerUserID              string    `gorm:"type:varchar(64);not null;index"`
	MachineID                string    `gorm:"type:varchar(128);index"`
	Name                     string    `gorm:"type:varchar(128);not null"`
	Hostname                 string    `gorm:"type:varchar(255)"`
	OSType                   string    `gorm:"type:varchar(32)"`
	Version                  string    `gorm:"type:varchar(64)"`
	PublicKey                string    `gorm:"type:varchar(255)"`
	KeyVerified              bool      `gorm:"not null;default:false"`
	PendingApproval          bool      `gorm:"not null;default:false;index"`
	NATType                  string    `gorm:"type:varchar(32);not null;default:'unknown'"`
	HomeRelayID              string    `gorm:"type:varchar(64)"`
	Online                   bool      `gorm:"not null;default:false;index"`
	EndpointsJSON            string    `gorm:"type:text"`
	LANSubnetsJSON           string    `gorm:"type:text"`
	AllowHostMetrics         bool      `gorm:"not null;default:false"`
	AllowHostPTY             bool      `gorm:"not null;default:false"`
	AllowHostSSH             bool      `gorm:"not null;default:false"`
	HostSSHPort              int       `gorm:"not null;default:22"`
	HostSSHUser              string    `gorm:"type:varchar(64)"`
	AllowLocalForwards       bool      `gorm:"not null;default:false"`
	LocalForwardPortsJSON    string    `gorm:"type:text"`
	AllowReadOnlyTriageAgent bool      `gorm:"column:allow_read_only_triage_agent;not null;default:false"`
	ActAsConnector           bool      `gorm:"not null;default:false"`
	SubnetPolicyJSON         string    `gorm:"type:text"`
	LastSeenAt               time.Time `gorm:"not null"`
	CreatedAt                time.Time `gorm:"not null"`
	UpdatedAt                time.Time `gorm:"not null"`
}

func (NodeModel) TableName() string { return "nodes" }

func (n *NodeModel) Endpoints() []proto.CandidateEndpoint {
	if n.EndpointsJSON == "" {
		return nil
	}
	var out []proto.CandidateEndpoint
	_ = json.Unmarshal([]byte(n.EndpointsJSON), &out)
	return out
}

func (n *NodeModel) SetEndpoints(eps []proto.CandidateEndpoint) {
	if len(eps) == 0 {
		n.EndpointsJSON = "[]"
		return
	}
	b, _ := json.Marshal(eps)
	n.EndpointsJSON = string(b)
}

func (n *NodeModel) LANSubnets() []string {
	if n.LANSubnetsJSON == "" {
		return nil
	}
	var out []string
	_ = json.Unmarshal([]byte(n.LANSubnetsJSON), &out)
	return out
}

func (n *NodeModel) SetLANSubnets(subnets []string) {
	if len(subnets) == 0 {
		n.LANSubnetsJSON = "[]"
		return
	}
	b, _ := json.Marshal(subnets)
	n.LANSubnetsJSON = string(b)
}

func (n *NodeModel) SubnetPolicy() proto.SubnetPolicy {
	var sp proto.SubnetPolicy
	if n.SubnetPolicyJSON != "" {
		_ = json.Unmarshal([]byte(n.SubnetPolicyJSON), &sp)
	}
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	return sp
}

func (n *NodeModel) SetSubnetPolicy(sp proto.SubnetPolicy) {
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	b, _ := json.Marshal(sp)
	n.SubnetPolicyJSON = string(b)
}

func (n *NodeModel) EffectiveHostSSHPort() int {
	return proto.NormalizeHostSSHPort(n.HostSSHPort)
}

func (n *NodeModel) LocalForwardPorts() []int {
	if strings.TrimSpace(n.LocalForwardPortsJSON) == "" {
		return nil
	}
	var out []int
	_ = json.Unmarshal([]byte(n.LocalForwardPortsJSON), &out)
	return proto.SanitizeLocalForwardPorts(out)
}

func (n *NodeModel) SetLocalForwardPorts(ports []int) {
	norm := proto.SanitizeLocalForwardPorts(ports)
	if len(norm) == 0 {
		n.LocalForwardPortsJSON = "[]"
		return
	}
	b, _ := json.Marshal(norm)
	n.LocalForwardPortsJSON = string(b)
}

func (n *NodeModel) ToProto(ownerUsername string, online bool) proto.NodeInfo {
	nat := proto.NATType(n.NATType)
	if nat == "" {
		nat = proto.NATUnknown
	}
	hostSSHPort := 0
	hostSSHUser := ""
	if n.AllowHostSSH {
		hostSSHPort = n.EffectiveHostSSHPort()
		hostSSHUser = proto.SanitizeHostSSHUser(n.HostSSHUser)
	} else if n.HostSSHPort > 0 {
		hostSSHPort = n.EffectiveHostSSHPort()
	}
	return proto.NodeInfo{
		ID:                       n.ID,
		OwnerUserID:              n.OwnerUserID,
		OwnerUsername:            ownerUsername,
		Name:                     n.Name,
		Hostname:                 n.Hostname,
		OSType:                   n.OSType,
		Version:                  n.Version,
		PublicKey:                n.PublicKey,
		KeyFingerprint:           proto.PublicKeyFingerprint(n.PublicKey),
		KeyVerified:              n.KeyVerified,
		PendingApproval:          n.PendingApproval,
		NATType:                  nat,
		HomeRelayID:              strings.TrimSpace(n.HomeRelayID),
		Online:                   online,
		Endpoints:                n.Endpoints(),
		LANSubnets:               n.LANSubnets(),
		AllowHostMetrics:         n.AllowHostMetrics,
		AllowHostPTY:             n.AllowHostPTY,
		AllowHostSSH:             n.AllowHostSSH,
		HostSSHPort:              hostSSHPort,
		HostSSHUser:              hostSSHUser,
		AllowLocalForwards:       n.AllowLocalForwards,
		LocalForwardPorts:        n.LocalForwardPorts(),
		AllowReadOnlyTriageAgent: n.AllowReadOnlyTriageAgent,
		ActAsConnector:           n.ActAsConnector,
		SubnetPolicy:             n.SubnetPolicy(),
		LastSeenAt:               n.LastSeenAt,
		CreatedAt:                n.CreatedAt,
	}
}

type ShareCodeModel struct {
	ID                    string     `gorm:"primaryKey;type:varchar(64)"`
	Code                  string     `gorm:"type:varchar(32);uniqueIndex;not null"`
	NodeID                string     `gorm:"type:varchar(64);not null;index"`
	OwnerUserID           string     `gorm:"type:varchar(64);not null;index"`
	Note                  string     `gorm:"type:varchar(512)"`
	AllowHostMetrics      bool       `gorm:"not null;default:false"`
	AllowHostPTY          bool       `gorm:"not null;default:false"`
	AllowHostSSH          bool       `gorm:"not null;default:false"`
	HostSSHPort           int        `gorm:"not null;default:0"`
	AllowLocalForwards    bool       `gorm:"not null;default:false"`
	LocalForwardPortsJSON string     `gorm:"type:text"`
	SubnetPolicyJSON      string     `gorm:"type:text"`
	MaxUses               int        `gorm:"not null;default:0"`
	UsedCount             int        `gorm:"not null;default:0"`
	MaxSessions           int        `gorm:"not null;default:0"`
	ExpiresAt             *time.Time `gorm:"index"`
	RevokedAt             *time.Time `gorm:"index"`
	CreatedAt             time.Time  `gorm:"not null"`
	UpdatedAt             time.Time  `gorm:"not null"`
}

func (ShareCodeModel) TableName() string { return "share_codes" }

func (sc *ShareCodeModel) LocalForwardPorts() []int {
	if strings.TrimSpace(sc.LocalForwardPortsJSON) == "" {
		return nil
	}
	var out []int
	_ = json.Unmarshal([]byte(sc.LocalForwardPortsJSON), &out)
	return proto.SanitizeLocalForwardPorts(out)
}

func (sc *ShareCodeModel) SetLocalForwardPorts(ports []int) {
	norm := proto.SanitizeLocalForwardPorts(ports)
	if len(norm) == 0 {
		sc.LocalForwardPortsJSON = "[]"
		return
	}
	b, _ := json.Marshal(norm)
	sc.LocalForwardPortsJSON = string(b)
}

func (sc *ShareCodeModel) SubnetPolicy() proto.SubnetPolicy {
	var sp proto.SubnetPolicy
	if sc.SubnetPolicyJSON != "" {
		_ = json.Unmarshal([]byte(sc.SubnetPolicyJSON), &sp)
	}
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	return sp
}

func (sc *ShareCodeModel) SetSubnetPolicy(sp proto.SubnetPolicy) {
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	b, _ := json.Marshal(sp)
	sc.SubnetPolicyJSON = string(b)
}

type ShareGrantModel struct {
	ID                    string     `gorm:"primaryKey;type:varchar(64)"`
	ShareCodeID           string     `gorm:"type:varchar(64);not null;index"`
	Code                  string     `gorm:"type:varchar(32);not null"`
	NodeID                string     `gorm:"type:varchar(64);not null;index"`
	OwnerUserID           string     `gorm:"type:varchar(64);not null;index"`
	GranteeUserID         string     `gorm:"type:varchar(64);not null;index"`
	AllowHostMetrics      bool       `gorm:"not null;default:false"`
	AllowHostPTY          bool       `gorm:"not null;default:false"`
	AllowHostSSH          bool       `gorm:"not null;default:false"`
	HostSSHPort           int        `gorm:"not null;default:0"`
	AllowLocalForwards    bool       `gorm:"not null;default:false"`
	LocalForwardPortsJSON string     `gorm:"type:text"`
	SubnetPolicyJSON      string     `gorm:"type:text"`
	MaxSessions           int        `gorm:"not null;default:0"`
	UsedSessions          int        `gorm:"not null;default:0"`
	ExpiresAt             *time.Time `gorm:"index"`
	RevokedAt             *time.Time `gorm:"index"`
	CreatedAt             time.Time  `gorm:"not null"`
	UpdatedAt             time.Time  `gorm:"not null"`
}

func (ShareGrantModel) TableName() string { return "share_grants" }

func (sg *ShareGrantModel) LocalForwardPorts() []int {
	if strings.TrimSpace(sg.LocalForwardPortsJSON) == "" {
		return nil
	}
	var out []int
	_ = json.Unmarshal([]byte(sg.LocalForwardPortsJSON), &out)
	return proto.SanitizeLocalForwardPorts(out)
}

func (sg *ShareGrantModel) SetLocalForwardPorts(ports []int) {
	norm := proto.SanitizeLocalForwardPorts(ports)
	if len(norm) == 0 {
		sg.LocalForwardPortsJSON = "[]"
		return
	}
	b, _ := json.Marshal(norm)
	sg.LocalForwardPortsJSON = string(b)
}

func (sg *ShareGrantModel) SubnetPolicy() proto.SubnetPolicy {
	var sp proto.SubnetPolicy
	if sg.SubnetPolicyJSON != "" {
		_ = json.Unmarshal([]byte(sg.SubnetPolicyJSON), &sp)
	}
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	return sp
}

func (sg *ShareGrantModel) SetSubnetPolicy(sp proto.SubnetPolicy) {
	if sp.Mode == "" {
		sp.Mode = proto.SubnetNone
	}
	b, _ := json.Marshal(sp)
	sg.SubnetPolicyJSON = string(b)
}

func (sg *ShareGrantModel) IsActive(now time.Time) bool {
	if sg.RevokedAt != nil {
		return false
	}
	if sg.ExpiresAt != nil && !now.Before(*sg.ExpiresAt) {
		return false
	}
	return true
}

type ServerSettingModel struct {
	ID                    int       `gorm:"primaryKey;autoIncrement:false"`
	AllowOpenRegistration bool      `gorm:"not null;default:true"`
	DefaultMaxNodes       int       `gorm:"not null;default:20"`
	DefaultRelayKbpsCap   int       `gorm:"not null;default:4096"`
	PublicServerURL       string    `gorm:"type:varchar(512)"`
	STUNPort1             int       `gorm:"not null;default:3478"`
	STUNPort2             int       `gorm:"not null;default:3479"`
	APNsEnabled           bool      `gorm:"not null;default:false"`
	APNsTeamID            string    `gorm:"type:varchar(64)"`
	APNsKeyID             string    `gorm:"type:varchar(64)"`
	APNsBundleID          string    `gorm:"type:varchar(255)"`
	APNsEnvironment       string    `gorm:"type:varchar(32);not null;default:'production'"`
	APNsPrivateKeyPEM     string    `gorm:"type:text"`
	UpdatedAt             time.Time `gorm:"not null"`
}

func (ServerSettingModel) TableName() string { return "server_settings" }

func (m *ServerSettingModel) ToProto() proto.ServerSettings {
	env := strings.TrimSpace(m.APNsEnvironment)
	if env == "" {
		env = "production"
	}
	return proto.ServerSettings{
		AllowOpenRegistration: m.AllowOpenRegistration,
		DefaultMaxNodes:       m.DefaultMaxNodes,
		DefaultRelayKbpsCap:   m.DefaultRelayKbpsCap,
		PublicServerURL:       m.PublicServerURL,
		STUNPort1:             m.STUNPort1,
		STUNPort2:             m.STUNPort2,
		APNsEnabled:           m.APNsEnabled,
		APNsTeamID:            m.APNsTeamID,
		APNsKeyID:             m.APNsKeyID,
		APNsBundleID:          m.APNsBundleID,
		APNsEnvironment:       env,
		APNsKeyConfigured:     strings.TrimSpace(m.APNsPrivateKeyPEM) != "",
	}
}

type RefreshTokenModel struct {
	ID        string    `gorm:"primaryKey;type:varchar(64)"`
	UserID    string    `gorm:"type:varchar(64);not null;index"`
	TokenHash string    `gorm:"type:varchar(64);uniqueIndex;not null"`
	ExpiresAt time.Time `gorm:"not null;index"`
	Revoked   bool      `gorm:"not null;default:false"`
	CreatedAt time.Time `gorm:"not null"`
}

func (RefreshTokenModel) TableName() string { return "refresh_tokens" }

type ServerKeyModel struct {
	ID         string    `gorm:"primaryKey;type:varchar(32)"`
	PublicKey  string    `gorm:"type:varchar(128);not null"`
	PrivateKey string    `gorm:"type:varchar(255);not null"`
	CreatedAt  time.Time `gorm:"not null"`
}

func (ServerKeyModel) TableName() string { return "server_keys" }

type WatchTokenModel struct {
	ID        string    `gorm:"primaryKey;type:varchar(64)"`
	UserID    string    `gorm:"type:varchar(64);not null;index"`
	TokenHash string    `gorm:"type:varchar(64);uniqueIndex;not null"`
	Revoked   bool      `gorm:"not null;default:false;index"`
	CreatedAt time.Time `gorm:"not null"`
}

func (WatchTokenModel) TableName() string { return "watch_tokens" }

type PushDeviceTokenModel struct {
	ID          string    `gorm:"primaryKey;type:varchar(64)"`
	UserID      string    `gorm:"type:varchar(64);not null;index"`
	DeviceToken string    `gorm:"type:varchar(255);uniqueIndex;not null"`
	BundleID    string    `gorm:"type:varchar(255);not null"`
	Platform    string    `gorm:"type:varchar(32);not null;default:'ios'"`
	Environment string    `gorm:"type:varchar(32);not null;default:'production'"`
	DeviceName  string    `gorm:"type:varchar(128)"`
	TokenKind   string    `gorm:"type:varchar(32);not null;default:'alert';index"`
	ActivityID  string    `gorm:"type:varchar(128);not null;default:'';index"`
	CreatedAt   time.Time `gorm:"not null"`
	UpdatedAt   time.Time `gorm:"not null"`
}

func (PushDeviceTokenModel) TableName() string { return "push_device_tokens" }

type AlertRuleConfigModel struct {
	UserID     string    `gorm:"primaryKey;type:varchar(64)"`
	ConfigJSON string    `gorm:"type:text;not null"`
	UpdatedAt  time.Time `gorm:"not null"`
}

func (AlertRuleConfigModel) TableName() string { return "alert_rule_configs" }

type AlertEventModel struct {
	ID        string    `gorm:"primaryKey;type:varchar(64)"`
	UserID    string    `gorm:"type:varchar(64);not null;index:idx_alert_events_user_created,priority:1"`
	HostID    string    `gorm:"type:varchar(64);not null;index"`
	HostName  string    `gorm:"type:varchar(128);not null"`
	Metric    string    `gorm:"type:varchar(32);not null"`
	Kind      string    `gorm:"type:varchar(32);not null"`
	Value     float64   `gorm:"not null;default:0"`
	Threshold float64   `gorm:"not null;default:0"`
	Message   string    `gorm:"type:varchar(512)"`
	SampledAt int64     `gorm:"not null"`
	CreatedAt time.Time `gorm:"not null;index:idx_alert_events_user_created,priority:2"`
}

func (AlertEventModel) TableName() string { return "alert_events" }

func (e *AlertEventModel) ToProto() proto.AlertEventInfo {
	return proto.AlertEventInfo{
		ID:        e.ID,
		HostID:    e.HostID,
		HostName:  e.HostName,
		Metric:    e.Metric,
		Kind:      e.Kind,
		Value:     e.Value,
		Threshold: e.Threshold,
		Message:   e.Message,
		SampledAt: e.SampledAt,
		CreatedAt: e.CreatedAt,
	}
}

type PasskeyCredentialModel struct {
	ID             string `gorm:"primaryKey;type:varchar(64)"`
	UserID         string `gorm:"type:varchar(64);not null;index"`
	CredentialID   string `gorm:"type:varchar(512);uniqueIndex;not null"`
	Name           string `gorm:"type:varchar(128);not null"`
	Algorithm      int    `gorm:"not null"`
	PublicKeyB64   string `gorm:"type:text;not null"`
	SignCount      uint32 `gorm:"not null;default:0"`
	AAGUID         string `gorm:"type:varchar(64)"`
	TransportsJSON string `gorm:"type:text"`
	BackupEligible bool   `gorm:"not null;default:false"`
	BackupState    bool   `gorm:"not null;default:false"`
	LastUsedAt     *time.Time
	LastUsedIP     string    `gorm:"type:varchar(64)"`
	CreatedAt      time.Time `gorm:"not null"`
	UpdatedAt      time.Time `gorm:"not null"`
}

func (PasskeyCredentialModel) TableName() string { return "passkey_credentials" }

func (p *PasskeyCredentialModel) Transports() []string {
	if strings.TrimSpace(p.TransportsJSON) == "" {
		return nil
	}
	var out []string
	_ = json.Unmarshal([]byte(p.TransportsJSON), &out)
	if len(out) == 0 {
		return nil
	}
	return out
}

func (p *PasskeyCredentialModel) SetTransports(ts []string) {
	if len(ts) == 0 {
		p.TransportsJSON = "[]"
		return
	}
	b, _ := json.Marshal(ts)
	p.TransportsJSON = string(b)
}

func (p *PasskeyCredentialModel) ToProto() proto.PasskeyInfo {
	return proto.PasskeyInfo{
		ID:             p.ID,
		Name:           p.Name,
		CredentialID:   p.CredentialID,
		AAGUID:         p.AAGUID,
		Transports:     p.Transports(),
		BackupEligible: p.BackupEligible,
		BackupState:    p.BackupState,
		LastUsedAt:     p.LastUsedAt,
		LastUsedIP:     p.LastUsedIP,
		CreatedAt:      p.CreatedAt,
	}
}

const sqliteReadPoolMaxOpenConns = 4

func isSQLiteMemoryDSN(dsn string) bool {
	trimmed := strings.TrimSpace(dsn)
	lower := strings.ToLower(trimmed)
	if trimmed == ":memory:" || strings.HasPrefix(lower, "file::memory:") {
		return true
	}
	if strings.HasPrefix(lower, "file:") {
		if qIdx := strings.IndexByte(trimmed, '?'); qIdx >= 0 {
			rawQuery := trimmed[qIdx+1:]
			if q, err := url.ParseQuery(rawQuery); q != nil {
				if strings.EqualFold(q.Get("mode"), "memory") {
					return true
				}
				if err != nil {
					for _, part := range strings.Split(rawQuery, "&") {
						if strings.EqualFold(strings.TrimSpace(part), "mode=memory") {
							return true
						}
					}
				}
			}
		}
	}
	return false
}

func sqliteReadOnlyDSN(dsn string) string {
	trimmed := strings.TrimSpace(dsn)
	pragmas := []string{"busy_timeout(5000)", "query_only(ON)"}
	if strings.HasPrefix(strings.ToLower(trimmed), "file:") {
		base := trimmed
		var q url.Values
		if qIdx := strings.IndexByte(trimmed, '?'); qIdx >= 0 {
			base = trimmed[:qIdx]
			if parsed, _ := url.ParseQuery(trimmed[qIdx+1:]); parsed != nil {
				q = parsed
			}
		}
		if q == nil {
			q = url.Values{}
		}
		existing := q["_pragma"]
		for _, p := range pragmas {
			found := false
			for _, ex := range existing {
				if strings.EqualFold(ex, p) {
					found = true
					break
				}
			}
			if !found {
				q.Add("_pragma", p)
			}
		}
		return base + "?" + q.Encode()
	}

	slashPath := filepath.ToSlash(trimmed)
	u := &url.URL{
		Scheme: "file",
		Path:   slashPath,
	}
	q := url.Values{}
	for _, p := range pragmas {
		q.Add("_pragma", p)
	}
	u.RawQuery = q.Encode()
	return u.String()
}

func closeGormDB(db *gorm.DB) {
	if db == nil {
		return
	}
	if sqlDB, err := db.DB(); err == nil && sqlDB != nil {
		_ = sqlDB.Close()
	}
}

// OpenDBPools opens the primary read/write database pool and, for SQLite file DSNs
// (excluding :memory: and mode=memory), a dedicated read-only connection pool with
// MaxOpenConns(4) and PRAGMA query_only = ON applied on every connection.
// For MySQL or in-memory SQLite DSNs, readDB aliases writeDB.
func OpenDBPools(dbDriver, dbDSN string) (writeDB *gorm.DB, readDB *gorm.DB, err error) {
	driver := strings.ToLower(strings.TrimSpace(dbDriver))
	if driver == "" {
		driver = "sqlite"
	}
	effectiveDSN := dbDSN
	if (driver == "sqlite" || driver == "sqlite3") && effectiveDSN == "" {
		effectiveDSN = "./data/" + proto.DefaultDBFileName
	}

	writeDB, err = OpenDB(driver, effectiveDSN)
	if err != nil {
		return nil, nil, err
	}

	if (driver != "sqlite" && driver != "sqlite3") || isSQLiteMemoryDSN(effectiveDSN) {
		return writeDB, writeDB, nil
	}

	gormCfg := &gorm.Config{
		Logger: logger.Default.LogMode(logger.Silent),
	}
	roDSN := sqliteReadOnlyDSN(effectiveDSN)
	readDB, err = gorm.Open(gormlite.Open(roDSN), gormCfg)
	if err != nil {
		closeGormDB(writeDB)
		return nil, nil, fmt.Errorf("open sqlite read-only pool: %w", err)
	}
	readSQLDB, sqlErr := readDB.DB()
	if sqlErr != nil {
		closeGormDB(readDB)
		closeGormDB(writeDB)
		return nil, nil, fmt.Errorf("sqlite read-only sql.DB: %w", sqlErr)
	}
	readSQLDB.SetMaxOpenConns(sqliteReadPoolMaxOpenConns)
	readSQLDB.SetMaxIdleConns(sqliteReadPoolMaxOpenConns)
	if err := readDB.Exec("PRAGMA query_only = ON;").Error; err != nil {
		closeGormDB(readDB)
		closeGormDB(writeDB)
		return nil, nil, fmt.Errorf("sqlite read-only pragma query_only: %w", err)
	}
	if err := readDB.Exec("PRAGMA busy_timeout = 5000;").Error; err != nil {
		closeGormDB(readDB)
		closeGormDB(writeDB)
		return nil, nil, fmt.Errorf("sqlite read-only pragma busy_timeout: %w", err)
	}
	return writeDB, readDB, nil
}

// OpenDB opens SQLite (with WAL + busy_timeout) or MySQL based strictly on dbDriver,
// runs AutoMigrate on all GORM models, and resets stale Online flags.
func OpenDB(dbDriver, dbDSN string) (*gorm.DB, error) {
	driver := strings.ToLower(strings.TrimSpace(dbDriver))
	if driver == "" {
		driver = "sqlite"
	}

	gormCfg := &gorm.Config{
		Logger: logger.Default.LogMode(logger.Silent),
	}

	var db *gorm.DB
	var err error

	switch driver {
	case "sqlite", "sqlite3":
		if dbDSN == "" {
			dbDSN = "./data/" + proto.DefaultDBFileName
		}
		if dbDSN != ":memory:" && !strings.HasPrefix(dbDSN, "file:") {
			dir := filepath.Dir(dbDSN)
			if dir != "" && dir != "." {
				if mkErr := os.MkdirAll(dir, 0o700); mkErr != nil {
					return nil, fmt.Errorf("create sqlite data directory: %w", mkErr)
				}
				_ = os.Chmod(dir, 0o700)
			}
		}
		db, err = gorm.Open(gormlite.Open(dbDSN), gormCfg)
		if err != nil {
			return nil, fmt.Errorf("open sqlite db: %w", err)
		}
		if dbDSN != ":memory:" && !strings.HasPrefix(dbDSN, "file:") {
			_ = os.Chmod(dbDSN, 0o600)
			_ = os.Chmod(dbDSN+"-wal", 0o600)
			_ = os.Chmod(dbDSN+"-shm", 0o600)
		}
		sqlDB, sqlErr := db.DB()
		if sqlErr != nil {
			return nil, fmt.Errorf("sqlite sql.DB: %w", sqlErr)
		}
		// Keep a single writer/connection for SQLite to guarantee :memory: consistency
		// and prevent SQLITE_BUSY races across concurrent goroutines.
		sqlDB.SetMaxOpenConns(1)
		if err := db.Exec("PRAGMA busy_timeout=5000;").Error; err != nil {
			return nil, fmt.Errorf("sqlite pragma busy_timeout: %w", err)
		}
		// Enable WAL when supported by kernel/filesystem; fall back cleanly on legacy mounts.
		if err := db.Exec("PRAGMA journal_mode=WAL;").Error; err != nil {
			_ = db.Exec("PRAGMA journal_mode=TRUNCATE;").Error
		}
		_ = db.Exec("PRAGMA synchronous=NORMAL;").Error
		_ = db.Exec("PRAGMA foreign_keys=ON;").Error

	case "mysql":
		if dbDSN == "" {
			return nil, errors.New("mysql db-dsn is required")
		}
		if !strings.Contains(dbDSN, "parseTime=") {
			sep := "?"
			if strings.Contains(dbDSN, "?") {
				sep = "&"
			}
			dbDSN = dbDSN + sep + "parseTime=true&loc=UTC"
		}
		db, err = gorm.Open(mysql.Open(dbDSN), gormCfg)
		if err != nil {
			return nil, fmt.Errorf("open mysql db: %w", err)
		}
		sqlDB, sqlErr := db.DB()
		if sqlErr != nil {
			return nil, fmt.Errorf("mysql sql.DB: %w", sqlErr)
		}
		sqlDB.SetMaxOpenConns(50)
		sqlDB.SetMaxIdleConns(10)
		sqlDB.SetConnMaxLifetime(5 * time.Minute)

	default:
		return nil, fmt.Errorf("unsupported db-driver %q (expected sqlite or mysql)", dbDriver)
	}

	if err := db.AutoMigrate(
		&UserModel{},
		&PasskeyCredentialModel{},
		&NodeModel{},
		&ShareCodeModel{},
		&ShareGrantModel{},
		&ServerSettingModel{},
		&RefreshTokenModel{},
		&ServerKeyModel{},
		&WatchTokenModel{},
		&PushDeviceTokenModel{},
		&AlertRuleConfigModel{},
		&AlertEventModel{},
		&WorkspaceModel{},
		&SessionEventModel{},
		&ApprovalModel{},
		&NodeInboxCommandModel{},
		&NotificationOutboxModel{},
		&UserSnippetModel{},
		&DecisionGateModel{},
		&WebhookSecretModel{},
		&WebhookEventModel{},
		&TeamModel{},
		&TeamMemberModel{},
		&TeamAuditLogModel{},
		&ShareSessionCollabModel{},
		&TeamConnectorSecretModel{},
		&RelayRegionModel{},
	); err != nil {
		return nil, fmt.Errorf("auto-migrate schema: %w", err)
	}

	// Mark all nodes offline at boot before WebSocket clients connect.
	_ = db.Model(&NodeModel{}).Where("online = ?", true).Update("online", false).Error

	return db, nil
}

const primaryServerKeyID = "ed25519_primary"

func loadOrCreateServerKey(db *gorm.DB) (ed25519.PublicKey, ed25519.PrivateKey, error) {
	var rec ServerKeyModel
	err := db.First(&rec, "id = ?", primaryServerKeyID).Error
	if err == nil {
		pubBytes, err1 := base64.StdEncoding.DecodeString(rec.PublicKey)
		privBytes, err2 := base64.StdEncoding.DecodeString(rec.PrivateKey)
		if err1 == nil && err2 == nil && len(pubBytes) == ed25519.PublicKeySize && len(privBytes) == ed25519.PrivateKeySize {
			return ed25519.PublicKey(pubBytes), ed25519.PrivateKey(privBytes), nil
		}
	}
	if err != nil && !errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, nil, fmt.Errorf("query server key: %w", err)
	}

	pub, priv, genErr := ed25519.GenerateKey(rand.Reader)
	if genErr != nil {
		return nil, nil, fmt.Errorf("generate server ed25519 key: %w", genErr)
	}
	rec = ServerKeyModel{
		ID:         primaryServerKeyID,
		PublicKey:  base64.StdEncoding.EncodeToString(pub),
		PrivateKey: base64.StdEncoding.EncodeToString(priv),
		CreatedAt:  time.Now().UTC(),
	}
	if err := db.Save(&rec).Error; err != nil {
		return nil, nil, fmt.Errorf("persist server ed25519 key: %w", err)
	}
	return pub, priv, nil
}

func ensureDefaultSettings(db *gorm.DB, cfg Config) (*ServerSettingModel, error) {
	var m ServerSettingModel
	err := db.First(&m, "id = ?", 1).Error
	if err == nil {
		updated := false
		if cfg.PublicServerURL != "" && m.PublicServerURL == "" {
			m.PublicServerURL = cfg.PublicServerURL
			updated = true
		}
		if updated {
			m.UpdatedAt = time.Now().UTC()
			_ = db.Save(&m).Error
		}
		return &m, nil
	}
	if !errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, fmt.Errorf("query server settings: %w", err)
	}

	p1 := cfg.STUNPort1
	if p1 <= 0 {
		p1 = 3478
	}
	p2 := cfg.STUNPort2
	if p2 <= 0 {
		p2 = 3479
	}

	m = ServerSettingModel{
		ID:                    1,
		AllowOpenRegistration: true,
		DefaultMaxNodes:       20,
		DefaultRelayKbpsCap:   4096,
		PublicServerURL:       cfg.PublicServerURL,
		STUNPort1:             p1,
		STUNPort2:             p2,
		UpdatedAt:             time.Now().UTC(),
	}
	if err := db.Create(&m).Error; err != nil {
		return nil, fmt.Errorf("init server settings: %w", err)
	}
	return &m, nil
}

func seedBootstrapAdmin(db *gorm.DB, username, password string, settings *ServerSettingModel) error {
	username = strings.TrimSpace(username)
	if username == "" || password == "" {
		return nil
	}
	var existing UserModel
	err := db.Where("username = ?", username).First(&existing).Error
	if err == nil {
		return nil
	}
	if !errors.Is(err, gorm.ErrRecordNotFound) {
		return err
	}
	hash, err := HashPassword(password)
	if err != nil {
		return err
	}
	now := time.Now().UTC()
	u := UserModel{
		ID:           uuid.NewString(),
		Username:     username,
		PasswordHash: hash,
		Role:         proto.RoleAdmin,
		Disabled:     false,
		MaxNodes:     settings.DefaultMaxNodes,
		RelayKbpsCap: settings.DefaultRelayKbpsCap,
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	return db.Create(&u).Error
}
