package proto

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strconv"
	"time"
)

// Role constants for server accounts.
const (
	RoleAdmin = "admin"
	RoleUser  = "user"
)

// NATType classifies endpoint mapping behavior detected via dual-port STUN.
type NATType string

const (
	NATUnknown             NATType = "unknown"
	NATPublicOrIPv6        NATType = "public_or_ipv6"
	NATEasyCone            NATType = "easy_cone"
	NATSequentialSymmetric NATType = "sequential_symmetric"
	NATHardSymmetric       NATType = "hard_symmetric"
)

// SubnetMode controls whether and how a node exposes its local network.
type SubnetMode string

const (
	SubnetNone       SubnetMode = "none"
	SubnetLANAuto    SubnetMode = "lan_auto"
	SubnetCustomList SubnetMode = "custom_list"
)

// LinkType indicates how two peers are currently connected.
type LinkType string

const (
	LinkDisconnected LinkType = "disconnected"
	LinkDirect       LinkType = "direct"
	LinkRelay        LinkType = "relay"
)

// StreamKind identifies multiplexed QUIC streams between two sshmon-netd peers.
type StreamKind string

const (
	StreamPeerMetrics StreamKind = "PEER_METRICS"
	StreamPeerPTY     StreamKind = "PEER_PTY"
	StreamPeerSFTP    StreamKind = "PEER_SFTP"
	StreamSubnetTCP   StreamKind = "SUBNET_TCP"
	StreamPingDiag    StreamKind = "PING_DIAG"
)

type UserInfo struct {
	ID           string    `json:"id"`
	Username     string    `json:"username"`
	Role         string    `json:"role"`
	Disabled     bool      `json:"disabled"`
	MaxNodes     int       `json:"maxNodes"`
	RelayKbpsCap int       `json:"relayKbpsCap"`
	CreatedAt    time.Time `json:"createdAt"`
}

type AuthRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type AuthResponse struct {
	AccessToken     string   `json:"accessToken"`
	RefreshToken    string   `json:"refreshToken"`
	ExpiresAt       int64    `json:"expiresAt"`
	ServerPublicKey string   `json:"serverPublicKey"` // base64 raw Ed25519 pubkey for verifying GrantTickets
	User            UserInfo `json:"user"`
}

type SubnetPolicy struct {
	Mode         SubnetMode `json:"mode"`
	AllowedRules []string   `json:"allowedRules,omitempty"` // e.g. ["192.168.1.50", "192.168.2.0/24:22", "10.0.0.12:22"]
}

type NodeSelfPolicy struct {
	AllowHostMetrics bool         `json:"allowHostMetrics"`
	AllowHostPTY     bool         `json:"allowHostPTY"`
	ActAsConnector   bool         `json:"actAsConnector"`
	SubnetPolicy     SubnetPolicy `json:"subnetPolicy"`
}

type CandidateEndpoint struct {
	Addr   string `json:"addr"`   // ip:port
	Kind   string `json:"kind"`   // "lan", "ipv6", "stun4"
	Stride int    `json:"stride"` // port delta if sequential symmetric
}

type NodeInfo struct {
	ID               string              `json:"id"`
	OwnerUserID      string              `json:"ownerUserId"`
	OwnerUsername    string              `json:"ownerUsername"`
	Name             string              `json:"name"`
	Hostname         string              `json:"hostname"`
	OSType           string              `json:"osType"` // "darwin", "linux", "windows"
	Version          string              `json:"version"`
	PublicKey        string              `json:"publicKey"` // base64 raw Ed25519 (32 bytes)
	NATType          NATType             `json:"natType"`
	Online           bool                `json:"online"`
	Endpoints        []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets       []string            `json:"lanSubnets,omitempty"` // auto-detected physical LAN CIDRs on node
	AllowHostMetrics bool                `json:"allowHostMetrics"`
	AllowHostPTY     bool                `json:"allowHostPTY"`
	ActAsConnector   bool                `json:"actAsConnector"`
	SubnetPolicy     SubnetPolicy        `json:"subnetPolicy"`
	IsSharedWithMe   bool                `json:"isSharedWithMe,omitempty"`
	GrantID          string              `json:"grantId,omitempty"`
	GrantTicket      string              `json:"grantTicket,omitempty"` // signed ticket if shared
	LastSeenAt       time.Time           `json:"lastSeenAt"`
	CreatedAt        time.Time           `json:"createdAt"`
}

type RegisterNodeRequest struct {
	NodeID     string              `json:"nodeId,omitempty"`
	Name       string              `json:"name"`
	Hostname   string              `json:"hostname"`
	OSType     string              `json:"osType"`
	Version    string              `json:"version"`
	PublicKey  string              `json:"publicKey"`
	NATType    NATType             `json:"natType"`
	Endpoints  []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets []string            `json:"lanSubnets,omitempty"`
	Policy     NodeSelfPolicy      `json:"policy"`
}

type CreateShareRequest struct {
	NodeID           string       `json:"nodeId"`
	Note             string       `json:"note"`
	AllowHostMetrics bool         `json:"allowHostMetrics"`
	AllowHostPTY     bool         `json:"allowHostPTY"`
	SubnetPolicy     SubnetPolicy `json:"subnetPolicy"`
	MaxUses          int          `json:"maxUses"`          // 0 = unlimited redemptions
	MaxSessions      int          `json:"maxSessions"`      // 0 = unlimited connections per grant
	ExpiresInSeconds int64        `json:"expiresInSeconds"` // 0 = never expires
}

type ShareCodeInfo struct {
	ID               string       `json:"id"`
	Code             string       `json:"code"`      // e.g. SM-8K2P-9X4A
	ShareURL         string       `json:"shareUrl"`  // sshmon://share/SM-8K2P-9X4A?server=...
	NodeID           string       `json:"nodeId"`
	NodeName         string       `json:"nodeName"`
	OwnerUserID      string       `json:"ownerUserId"`
	OwnerUsername    string       `json:"ownerUsername"`
	Note             string       `json:"note"`
	AllowHostMetrics bool         `json:"allowHostMetrics"`
	AllowHostPTY     bool         `json:"allowHostPTY"`
	SubnetPolicy     SubnetPolicy `json:"subnetPolicy"`
	MaxUses          int          `json:"maxUses"`
	UsedCount        int          `json:"usedCount"`
	MaxSessions      int          `json:"maxSessions"`
	ExpiresAt        *time.Time   `json:"expiresAt,omitempty"`
	RevokedAt        *time.Time   `json:"revokedAt,omitempty"`
	CreatedAt        time.Time    `json:"createdAt"`
}

type RedeemShareRequest struct {
	Code string `json:"code"`
}

type ShareGrantInfo struct {
	ID               string       `json:"id"`
	ShareCodeID      string       `json:"shareCodeId"`
	Code             string       `json:"code"`
	NodeID           string       `json:"nodeId"`
	NodeName         string       `json:"nodeName"`
	OwnerUserID      string       `json:"ownerUserId"`
	OwnerUsername    string       `json:"ownerUsername"`
	GranteeUserID    string       `json:"granteeUserId"`
	GranteeUsername  string       `json:"granteeUsername"`
	AllowHostMetrics bool         `json:"allowHostMetrics"`
	AllowHostPTY     bool         `json:"allowHostPTY"`
	SubnetPolicy     SubnetPolicy `json:"subnetPolicy"`
	MaxSessions      int          `json:"maxSessions"`
	UsedSessions     int          `json:"usedSessions"`
	ExpiresAt        *time.Time   `json:"expiresAt,omitempty"`
	RevokedAt        *time.Time   `json:"revokedAt,omitempty"`
	GrantTicket      string       `json:"grantTicket,omitempty"`
	CreatedAt        time.Time    `json:"createdAt"`
}

// GrantTicketPayload is cryptographically signed by sshmon-server's Ed25519 private key
// and verified locally by the target peer node on every cross-account stream open.
type GrantTicketPayload struct {
	GrantID          string       `json:"gid"`
	ShareCodeID      string       `json:"sid"`
	TargetNodeID     string       `json:"nid"`
	OwnerUserID      string       `json:"oid"`
	GranteeUserID    string       `json:"uid"`
	AllowedPubKeys   []string     `json:"pks"` // base64 Ed25519 pubkeys of grantee's nodes
	AllowHostMetrics bool         `json:"hm"`
	AllowHostPTY     bool         `json:"hp"`
	SubnetPolicy     SubnetPolicy `json:"sp"`
	MaxSessions      int          `json:"ms"`
	IssuedAt         int64        `json:"iat"`
	ExpiresAt        int64        `json:"exp"` // 0 = no expiry
}

func SignGrantTicket(payload GrantTicketPayload, priv ed25519.PrivateKey) (string, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	sig := ed25519.Sign(priv, raw)
	return base64.RawURLEncoding.EncodeToString(raw) + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

func VerifyGrantTicket(ticket string, pub ed25519.PublicKey, now time.Time) (*GrantTicketPayload, error) {
	if len(pub) != ed25519.PublicKeySize {
		return nil, errors.New("invalid server public key")
	}
	var splitAt = -1
	for i := 0; i < len(ticket); i++ {
		if ticket[i] == '.' {
			splitAt = i
			break
		}
	}
	if splitAt <= 0 || splitAt >= len(ticket)-1 {
		return nil, errors.New("malformed grant ticket")
	}
	raw, err := base64.RawURLEncoding.DecodeString(ticket[:splitAt])
	if err != nil {
		return nil, fmt.Errorf("decode ticket payload: %w", err)
	}
	sig, err := base64.RawURLEncoding.DecodeString(ticket[splitAt+1:])
	if err != nil {
		return nil, fmt.Errorf("decode ticket signature: %w", err)
	}
	if !ed25519.Verify(pub, raw, sig) {
		return nil, errors.New("grant ticket signature invalid")
	}
	var payload GrantTicketPayload
	if err := json.Unmarshal(raw, &payload); err != nil {
		return nil, fmt.Errorf("unmarshal ticket payload: %w", err)
	}
	if payload.ExpiresAt > 0 && now.Unix() > payload.ExpiresAt {
		return nil, errors.New("grant ticket expired")
	}
	return &payload, nil
}

// NodeMetricsPayload carries compact scalar host telemetry (~100 bytes) over /ws/signal.
type NodeMetricsPayload struct {
	CPUPercent            *float64 `json:"cpu,omitempty"`
	MemoryPercent         *float64 `json:"mem,omitempty"`
	DiskPercent           *float64 `json:"disk,omitempty"`
	ReceiveBytesPerSecond *float64 `json:"rx,omitempty"`
	SendBytesPerSecond    *float64 `json:"tx,omitempty"`
	TemperatureCelsius    *float64 `json:"temp,omitempty"`
	SampledAt             int64    `json:"ts,omitempty"`
}

// SignalEnvelope is exchanged over WSS /ws/signal.
type SignalEnvelope struct {
	Type            string              `json:"type"` // "hello", "peers_snapshot", "peer_update", "punch_request", "punch_start", "grant_revoked", "policy_updated", "ping", "pong", "metrics", "metrics_rate"
	FromNodeID      string              `json:"fromNodeId,omitempty"`
	ToNodeID        string              `json:"toNodeId,omitempty"`
	NATType         NATType             `json:"natType,omitempty"`
	Endpoints       []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets      []string            `json:"lanSubnets,omitempty"`
	Peers           []NodeInfo          `json:"peers,omitempty"`
	Node            *NodeInfo           `json:"node,omitempty"`
	GrantID         string              `json:"grantId,omitempty"`
	ShareID         string              `json:"shareId,omitempty"`
	Metrics         *NodeMetricsPayload `json:"metrics,omitempty"`
	IntervalSeconds int                 `json:"intervalSeconds,omitempty"`
	Timestamp       int64               `json:"timestamp,omitempty"`
}

// StreamOpenRequest is the length-prefixed / newline JSON header sent first on every QUIC stream.
type StreamOpenRequest struct {
	Kind        StreamKind `json:"kind"`
	Target      string     `json:"target,omitempty"`      // host:port for SUBNET_TCP
	Cols        uint16     `json:"cols,omitempty"`        // initial columns for PEER_PTY
	Rows        uint16     `json:"rows,omitempty"`        // initial rows for PEER_PTY
	Term        string     `json:"term,omitempty"`        // e.g. xterm-256color
	GrantTicket string     `json:"grantTicket,omitempty"` // required if cross-account
	ClientTime  int64      `json:"clientTime,omitempty"`  // unix nano for PING_DIAG
}

type StreamOpenResponse struct {
	OK         bool     `json:"ok"`
	Error      string   `json:"error,omitempty"`
	LinkType   LinkType `json:"linkType,omitempty"`
	ServerTime int64    `json:"serverTime,omitempty"`
}

// PTYFrameHeader frames PEER_PTY stream messages: 1 byte type + 4 byte big-endian length.
const (
	PTYFrameData   byte = 1 // raw terminal bytes
	PTYFrameResize byte = 2 // JSON {"cols":120,"rows":36}
	PTYFrameExit   byte = 3 // JSON {"exitCode":0}
)

type PTYResizePayload struct {
	Cols uint16 `json:"cols"`
	Rows uint16 `json:"rows"`
}

// ServerSettings & DashboardStats for Admin / Web Console.
type ServerSettings struct {
	AllowOpenRegistration bool   `json:"allowOpenRegistration"`
	DefaultMaxNodes       int    `json:"defaultMaxNodes"`
	DefaultRelayKbpsCap   int    `json:"defaultRelayKbpsCap"`
	PublicServerURL       string `json:"publicServerUrl"`
	STUNPort1             int    `json:"stunPort1"`
	STUNPort2             int    `json:"stunPort2"`
	APNsEnabled           bool   `json:"apnsEnabled"`
	APNsTeamID            string `json:"apnsTeamId"`
	APNsKeyID             string `json:"apnsKeyId"`
	APNsBundleID          string `json:"apnsBundleId"`
	APNsEnvironment       string `json:"apnsEnvironment"`
	APNsPrivateKey        string `json:"apnsPrivateKey,omitempty"`
	APNsKeyConfigured     bool   `json:"apnsKeyConfigured"`
}

type DashboardStats struct {
	TotalUsers          int            `json:"totalUsers"`
	TotalNodes          int            `json:"totalNodes"`
	OnlineNodes         int            `json:"onlineNodes"`
	ActiveShareCodes    int            `json:"activeShareCodes"`
	ActiveGrants        int            `json:"activeGrants"`
	ActiveRelaySessions int            `json:"activeRelaySessions"`
	RelayBytesForwarded int64          `json:"relayBytesForwarded"`
	NATDistribution     map[string]int `json:"natDistribution"`
}

// Local IPC Status returned by sshmon-netd over Unix Socket to Swift App.
type PeerRuntimeStatus struct {
	Node       NodeInfo `json:"node"`
	LinkType   LinkType `json:"linkType"`
	RTTMillis  int64    `json:"rttMillis"`
	RemoteAddr string   `json:"remoteAddr,omitempty"`
	LastError  string   `json:"lastError,omitempty"`
}

type DaemonStatus struct {
	Running         bool                `json:"running"`
	Version         string              `json:"version,omitempty"`
	PID             int                 `json:"pid,omitempty"`
	LoggedIn        bool                `json:"loggedIn"`
	ServerURL       string              `json:"serverUrl"`
	SignalConnected bool                `json:"signalConnected"`
	SelfNodeID      string              `json:"selfNodeId"`
	SelfPublicKey   string              `json:"selfPublicKey"`
	SelfNATType     NATType             `json:"selfNatType"`
	SelfPolicy      NodeSelfPolicy      `json:"selfPolicy"`
	User            *UserInfo           `json:"user,omitempty"`
	Peers           []PeerRuntimeStatus `json:"peers"`
	MyShares        []ShareCodeInfo     `json:"myShares"`
	ReceivedGrants  []ShareGrantInfo    `json:"receivedGrants"`
}

// EpochMillis decodes JSON numbers represented as either integer or floating-point milliseconds
// since 1970 (as emitted by Swift Foundation's .millisecondsSince1970 or Double) and always
// marshals as an integer int64 millisecond timestamp.
type EpochMillis int64

func (m EpochMillis) Int64() int64 {
	return int64(m)
}

func (m EpochMillis) MarshalJSON() ([]byte, error) {
	return []byte(strconv.FormatInt(int64(m), 10)), nil
}

func (m *EpochMillis) UnmarshalJSON(b []byte) error {
	trimmed := bytes.TrimSpace(b)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*m = 0
		return nil
	}
	s := string(trimmed)
	if i, err := strconv.ParseInt(s, 10, 64); err == nil {
		*m = EpochMillis(i)
		return nil
	}
	f, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
		return fmt.Errorf("invalid millisecond timestamp %s", s)
	}
	*m = EpochMillis(math.Round(f))
	return nil
}

// Snapshot status values matching Sources/SSHMonShared/HostSnapshot.swift.
const (
	SnapshotStatusConnecting   = "connecting"
	SnapshotStatusConnected    = "connected"
	SnapshotStatusDisconnected = "disconnected"
	SnapshotStatusError        = "error"
)

// SnapshotPoint matches Sources/SSHMonShared/HostSnapshot.swift SnapshotPoint.
type SnapshotPoint struct {
	SampledAt int64    `json:"sampledAt"`
	Value     *float64 `json:"value,omitempty"`
}

// HostSnapshot matches Sources/SSHMonShared/HostSnapshot.swift byte-for-byte.
type HostSnapshot struct {
	SchemaVersion         int             `json:"schemaVersion"`
	HostID                string          `json:"hostID"`
	Name                  string          `json:"name"`
	Status                string          `json:"status"`
	SampledAt             *int64          `json:"sampledAt,omitempty"`
	CPUPercent            *float64        `json:"cpuPercent,omitempty"`
	MemoryPercent         *float64        `json:"memoryPercent,omitempty"`
	TemperatureCelsius    *float64        `json:"temperatureCelsius,omitempty"`
	ReceiveBytesPerSecond *float64        `json:"receiveBytesPerSecond,omitempty"`
	SendBytesPerSecond    *float64        `json:"sendBytesPerSecond,omitempty"`
	DiskPercent           *float64        `json:"diskPercent,omitempty"`
	CPUHistory            []SnapshotPoint `json:"cpuHistory"`
	MemoryHistory         []SnapshotPoint `json:"memoryHistory"`
}

// WatchCatalog matches Sources/SSHMonShared/WatchSnapshotContract.swift byte-for-byte.
type WatchCatalog struct {
	SchemaVersion int            `json:"schemaVersion"`
	GeneratedAt   int64          `json:"generatedAt"`
	Hosts         []HostSnapshot `json:"hosts"`
}

// ScalarHostSnapshot is reported by macOS Plan A sync via POST /v1/snapshots/report -> /api/v1/snapshots/report.
type ScalarHostSnapshot struct {
	HostID                string       `json:"hostID"`
	Name                  string       `json:"name"`
	Status                string       `json:"status"`
	SampledAt             *EpochMillis `json:"sampledAt,omitempty"`
	CPUPercent            *float64     `json:"cpuPercent,omitempty"`
	MemoryPercent         *float64     `json:"memoryPercent,omitempty"`
	TemperatureCelsius    *float64     `json:"temperatureCelsius,omitempty"`
	ReceiveBytesPerSecond *float64     `json:"receiveBytesPerSecond,omitempty"`
	SendBytesPerSecond    *float64     `json:"sendBytesPerSecond,omitempty"`
	DiskPercent           *float64     `json:"diskPercent,omitempty"`
}

type SnapshotReportRequest struct {
	SourceNodeID string               `json:"sourceNodeId,omitempty"`
	Hosts        []ScalarHostSnapshot `json:"hosts"`
}

type SnapshotReportResponse struct {
	OK                  bool `json:"ok"`
	NextIntervalSeconds int  `json:"nextIntervalSeconds"`
}

type WatchTokenResponse struct {
	Token     string    `json:"token"`
	CreatedAt time.Time `json:"createdAt"`
}

// PushTokenRegisterRequest registers an iOS/watchOS APNs device token.
type PushTokenRegisterRequest struct {
	DeviceToken string `json:"deviceToken"`
	BundleID    string `json:"bundleId"`
	Platform    string `json:"platform"`    // e.g. "ios"
	Environment string `json:"environment"` // "sandbox" | "production"
	DeviceName  string `json:"deviceName"`
}

// AlertRuleItem represents one metric threshold rule for a user.
type AlertRuleItem struct {
	Metric             string  `json:"metric"` // "cpu" | "memory" | "disk"
	Enabled            bool    `json:"enabled"`
	Threshold          float64 `json:"threshold"`
	RecoveryThreshold  float64 `json:"recoveryThreshold"`
	ConsecutiveSamples int     `json:"consecutiveSamples"`
	CooldownSeconds    int     `json:"cooldownSeconds"`
}

// AlertRulesConfig is returned by GET /api/v1/alerts/rules and accepted by PUT /api/v1/alerts/rules.
type AlertRulesConfig struct {
	Enabled                bool            `json:"enabled"`
	CPUThreshold           float64         `json:"cpuThreshold"`
	MemoryThreshold        float64         `json:"memoryThreshold"`
	DiskThreshold          float64         `json:"diskThreshold"`
	RecoveryDelta          float64         `json:"recoveryDelta"`
	ConsecutiveSamples     int             `json:"consecutiveSamples"`
	CooldownSeconds        int             `json:"cooldownSeconds"`
	OfflineEnabled         bool            `json:"offlineEnabled"`
	OfflineSeconds         int             `json:"offlineSeconds"`
	OfflineRecoverySeconds int             `json:"offlineRecoverySeconds"`
	Rules                  []AlertRuleItem `json:"rules"`
}

// AlertEventInfo represents a persisted alert event in GET /api/v1/alerts/events.
type AlertEventInfo struct {
	ID        string    `json:"id"`
	HostID    string    `json:"hostID"`
	HostName  string    `json:"hostName"`
	Metric    string    `json:"metric"` // "cpu" | "memory" | "disk" | "offline"
	Kind      string    `json:"kind"`   // "triggered" | "recovered"
	Value     float64   `json:"value"`
	Threshold float64   `json:"threshold"`
	Message   string    `json:"message"`
	SampledAt int64     `json:"sampledAt"`
	CreatedAt time.Time `json:"createdAt"`
}
