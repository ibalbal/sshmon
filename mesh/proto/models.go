package proto

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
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
	StreamPeerPTYCtrl StreamKind = "PEER_PTY_CTRL"
	StreamPeerSFTP    StreamKind = "PEER_SFTP"
	StreamHostSSH     StreamKind = "HOST_SSH"
	StreamSubnetTCP   StreamKind = "SUBNET_TCP"
	StreamLocalPort   StreamKind = "STREAM_LOCAL_PORT"
	StreamPingDiag    StreamKind = "PING_DIAG"
)

// RelayRegion advertises one regional SMUR UDP / WSS relay endpoint managed by sshmon-server.
type RelayRegion struct {
	ID           string `json:"id"`
	Name         string `json:"name,omitempty"`
	Host         string `json:"host,omitempty"`
	UDPRelayPort int    `json:"udpRelayPort,omitempty"`
	WSSURL       string `json:"wssUrl,omitempty"`
}

// LocalForwardStatus describes one daemon-managed local loopback port forward (`127.0.0.1:<localPort> -> peer 127.0.0.1:<remotePort>`).
type LocalForwardStatus struct {
	ID                string     `json:"id"`
	PeerNodeID        string     `json:"peerNodeId"`
	LocalPort         int        `json:"localPort"`
	RemotePort        int        `json:"remotePort"`
	BindAddr          string     `json:"bindAddr"`
	LocalURL          string     `json:"localUrl"`
	ActiveConnections int        `json:"activeConnections"`
	BytesTX           int64      `json:"bytesTx"`
	BytesRX           int64      `json:"bytesRx"`
	Route             *RouteInfo `json:"route,omitempty"`
	LastError         string     `json:"lastError,omitempty"`
	CreatedAt         time.Time  `json:"createdAt"`
}

const DefaultHostSSHPort = 22

// NormalizeHostSSHPort returns DefaultHostSSHPort (22) when port is 0 or out of range, otherwise port.
func NormalizeHostSSHPort(port int) int {
	if port <= 0 || port > 65535 {
		return DefaultHostSSHPort
	}
	return port
}

// ValidateHostSSHPort validates an optional HostSSHPort (0 means default 22; 1..65535 valid).
func ValidateHostSSHPort(port int) (int, error) {
	if port == 0 {
		return DefaultHostSSHPort, nil
	}
	if port < 0 || port > 65535 {
		return 0, fmt.Errorf("hostSSHPort must be between 1 and 65535, got %d", port)
	}
	return port, nil
}

// SanitizeHostSSHUser strictly validates an advisory local SSH login username against
// ^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$ (no leading '-', no whitespace/control chars).
func SanitizeHostSSHUser(u string) string {
	u = strings.TrimSpace(u)
	if u == "" || len(u) > 64 {
		return ""
	}
	for i := 0; i < len(u); i++ {
		ch := u[i]
		isAlphaNum := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')
		isAllowed := isAlphaNum || ch == '.' || ch == '_' || (i > 0 && ch == '-')
		if !isAllowed {
			return ""
		}
	}
	return u
}

// HostSSHPolicyEscalates reports whether updating from (curAllow, curPort) to (nextAllow, nextPort)
// enables AllowHostSSH or changes the effective HostSSHPort in a way that requires local Ed25519 signing.
// Disabling AllowHostSSH (true -> false) with nextPort == 0 or matching curPort is NOT an escalation
// (supports unsigned remote emergency kill-switch).
func HostSSHPolicyEscalates(curAllow bool, curPort int, nextAllow bool, nextPort int) bool {
	effCur := NormalizeHostSSHPort(curPort)
	effNext := NormalizeHostSSHPort(nextPort)
	if nextAllow && !curAllow {
		return true
	}
	if nextAllow && effNext != effCur {
		return true
	}
	if !nextAllow && nextPort != 0 && effNext != effCur {
		return true
	}
	return false
}

type UserInfo struct {
	ID                  string    `json:"id"`
	Username            string    `json:"username"`
	Role                string    `json:"role"`
	Disabled            bool      `json:"disabled"`
	MaxNodes            int       `json:"maxNodes"`
	RelayKbpsCap        int       `json:"relayKbpsCap"`
	TOTPEnabled         bool      `json:"totpEnabled,omitempty"`
	PasskeyCount        int       `json:"passkeyCount"`
	RequireNodeApproval bool      `json:"requireNodeApproval,omitempty"`
	CreatedAt           time.Time `json:"createdAt"`
}

type PasskeyInfo struct {
	ID             string     `json:"id"`
	Name           string     `json:"name"`
	CredentialID   string     `json:"credentialId"`
	AAGUID         string     `json:"aaguid,omitempty"`
	Transports     []string   `json:"transports,omitempty"`
	BackupEligible bool       `json:"backupEligible"`
	BackupState    bool       `json:"backupState"`
	LastUsedAt     *time.Time `json:"lastUsedAt,omitempty"`
	LastUsedIP     string     `json:"lastUsedIP,omitempty"`
	CreatedAt      time.Time  `json:"createdAt"`
}

type AuthRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
	TOTPCode string `json:"totpCode,omitempty"`
}

type AuthResponse struct {
	AccessToken     string   `json:"accessToken"`
	RefreshToken    string   `json:"refreshToken"`
	ExpiresAt       int64    `json:"expiresAt"`
	ServerPublicKey string   `json:"serverPublicKey"` // base64 raw Ed25519 pubkey for verifying GrantTickets
	User            UserInfo `json:"user"`
}

type TOTPSetupResponse struct {
	Secret     string `json:"secret"`
	OTPAuthURL string `json:"otpauthUrl"`
	Account    string `json:"account"`
	Issuer     string `json:"issuer"`
}

type TOTPEnableResponse struct {
	OK            bool     `json:"ok"`
	RecoveryCodes []string `json:"recoveryCodes"`
}

type SubnetPolicy struct {
	Mode         SubnetMode `json:"mode"`
	AllowedRules []string   `json:"allowedRules,omitempty"` // e.g. ["192.168.1.50", "192.168.2.0/24:22", "10.0.0.12:22"]
}

type NodeSelfPolicy struct {
	AllowHostMetrics         bool         `json:"allowHostMetrics"`
	AllowHostPTY             bool         `json:"allowHostPTY"`
	AllowHostSSH             bool         `json:"allowHostSSH"`
	HostSSHPort              int          `json:"hostSSHPort,omitempty"`
	HostSSHUser              string       `json:"hostSSHUser,omitempty"`
	AllowLocalForwards       bool         `json:"allowLocalForwards"`
	LocalForwardPorts        []int        `json:"localForwardPorts,omitempty"`
	AllowReadOnlyTriageAgent bool         `json:"allowReadOnlyTriageAgent,omitempty"`
	ActAsConnector           bool         `json:"actAsConnector"`
	SubnetPolicy             SubnetPolicy `json:"subnetPolicy"`
	SignedAt                 int64        `json:"signedAt,omitempty"`
	Signature                string       `json:"signature,omitempty"`
}

func (p NodeSelfPolicy) EffectiveHostSSHPort() int {
	return NormalizeHostSSHPort(p.HostSSHPort)
}

// HostSSHProbeResponse is returned by GET /v1/host-ssh/probe.
type HostSSHProbeResponse struct {
	Reachable bool   `json:"reachable"`
	Port      int    `json:"port"`
	Banner    string `json:"banner"`
	Error     string `json:"error"`
}

type CandidateEndpoint struct {
	Addr   string `json:"addr"`   // ip:port
	Kind   string `json:"kind"`   // "lan", "ipv6", "upnp", "stun4", "stun6"
	Stride int    `json:"stride"` // port delta if sequential symmetric
}

// NetPreferences configures client-side NAT traversal and relay behavior.
type NetPreferences struct {
	EnablePortMap     bool     `json:"enablePortMap"`
	EnablePublicSTUN  bool     `json:"enablePublicStun"`
	DirectOnly        bool     `json:"directOnly"`
	BypassTUN         bool     `json:"bypassTun"`
	PublicSTUNServers []string `json:"publicStunServers,omitempty"`
}

type NodeInfo struct {
	ID                       string              `json:"id"`
	OwnerUserID              string              `json:"ownerUserId"`
	OwnerUsername            string              `json:"ownerUsername"`
	Name                     string              `json:"name"`
	Hostname                 string              `json:"hostname"`
	OSType                   string              `json:"osType"` // "darwin", "linux", "windows"
	Version                  string              `json:"version"`
	PublicKey                string              `json:"publicKey"` // base64 raw Ed25519 (32 bytes)
	KeyFingerprint           string              `json:"keyFingerprint,omitempty"`
	KeyVerified              bool                `json:"keyVerified,omitempty"`
	PendingApproval          bool                `json:"pendingApproval,omitempty"`
	NATType                  NATType             `json:"natType"`
	HomeRelayID              string              `json:"homeRelayId,omitempty"`
	Online                   bool                `json:"online"`
	Endpoints                []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets               []string            `json:"lanSubnets,omitempty"` // auto-detected physical LAN CIDRs on node
	AllowHostMetrics         bool                `json:"allowHostMetrics"`
	AllowHostPTY             bool                `json:"allowHostPTY"`
	AllowHostSSH             bool                `json:"allowHostSSH"`
	HostSSHPort              int                 `json:"hostSSHPort,omitempty"`
	HostSSHUser              string              `json:"hostSSHUser,omitempty"`
	AllowLocalForwards       bool                `json:"allowLocalForwards"`
	LocalForwardPorts        []int               `json:"localForwardPorts,omitempty"`
	AllowReadOnlyTriageAgent bool                `json:"allowReadOnlyTriageAgent,omitempty"`
	ActAsConnector           bool                `json:"actAsConnector"`
	SubnetPolicy             SubnetPolicy        `json:"subnetPolicy"`
	PolicySignedAt           int64               `json:"policySignedAt,omitempty"`
	PolicySignature          string              `json:"policySignature,omitempty"`
	IsSharedWithMe           bool                `json:"isSharedWithMe,omitempty"`
	GrantID                  string              `json:"grantId,omitempty"`
	GrantTicket              string              `json:"grantTicket,omitempty"` // signed ticket if shared
	LastSeenAt               time.Time           `json:"lastSeenAt"`
	CreatedAt                time.Time           `json:"createdAt"`
}

type RegisterNodeRequest struct {
	NodeID      string              `json:"nodeId,omitempty"`
	MachineID   string              `json:"machineId,omitempty"`
	Name        string              `json:"name"`
	Hostname    string              `json:"hostname"`
	OSType      string              `json:"osType"`
	Version     string              `json:"version"`
	PublicKey   string              `json:"publicKey"`
	NATType     NATType             `json:"natType"`
	HomeRelayID string              `json:"homeRelayId,omitempty"`
	Endpoints   []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets  []string            `json:"lanSubnets,omitempty"`
	Policy      NodeSelfPolicy      `json:"policy"`
	SignedAt    int64               `json:"signedAt,omitempty"`
	Signature   string              `json:"signature,omitempty"`
}

// PublicKeyFingerprint computes a compact SHA256 fingerprint ("SHA256:xxxxxxxxxxxx") for a 32-byte Ed25519 public key.
func PublicKeyFingerprint(pubB64 string) string {
	s := strings.TrimSpace(pubB64)
	if s == "" {
		return ""
	}
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		if raw, err := enc.DecodeString(s); err == nil && len(raw) == ed25519.PublicKeySize {
			sum := sha256.Sum256(raw)
			return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])[:16]
		}
	}
	return ""
}

type canonicalSelfPolicyPayload struct {
	NodeID                   string     `json:"nid"`
	AllowHostMetrics         bool       `json:"hm"`
	AllowHostPTY             bool       `json:"hp"`
	AllowHostSSH             bool       `json:"hs,omitempty"`
	HostSSHPort              int        `json:"hsp,omitempty"`
	AllowLocalForwards       bool       `json:"lf,omitempty"`
	LocalForwardPorts        []int      `json:"lfp,omitempty"`
	AllowReadOnlyTriageAgent bool       `json:"ta,omitempty"`
	ActAsConnector           bool       `json:"ac"`
	Mode                     SubnetMode `json:"sm"`
	AllowedRules             []string   `json:"sr,omitempty"`
	SignedAt                 int64      `json:"iat"`
}

func buildSelfPolicySignBytes(nodeID string, p NodeSelfPolicy, signedAt int64) ([]byte, error) {
	if p.HostSSHPort < 0 || p.HostSSHPort > 65535 {
		return nil, fmt.Errorf("invalid hostSSHPort %d", p.HostSSHPort)
	}
	normFwdPorts, err := NormalizeLocalForwardPorts(p.LocalForwardPorts)
	if err != nil {
		return nil, err
	}
	mode := p.SubnetPolicy.Mode
	if mode == "" {
		mode = SubnetNone
	}
	var rules []string
	for _, r := range p.SubnetPolicy.AllowedRules {
		t := strings.TrimSpace(r)
		if t != "" {
			rules = append(rules, t)
		}
	}
	canonHostSSHPort := 0
	if p.AllowHostSSH {
		canonHostSSHPort = NormalizeHostSSHPort(p.HostSSHPort)
	} else if p.HostSSHPort != 0 && p.HostSSHPort != DefaultHostSSHPort {
		canonHostSSHPort = p.HostSSHPort
	}
	raw, err := json.Marshal(canonicalSelfPolicyPayload{
		NodeID:                   strings.TrimSpace(nodeID),
		AllowHostMetrics:         p.AllowHostMetrics,
		AllowHostPTY:             p.AllowHostPTY,
		AllowHostSSH:             p.AllowHostSSH,
		HostSSHPort:              canonHostSSHPort,
		AllowLocalForwards:       p.AllowLocalForwards,
		LocalForwardPorts:        normFwdPorts,
		AllowReadOnlyTriageAgent: p.AllowReadOnlyTriageAgent,
		ActAsConnector:           p.ActAsConnector,
		Mode:                     mode,
		AllowedRules:             rules,
		SignedAt:                 signedAt,
	})
	if err != nil {
		return nil, err
	}
	return append([]byte("sshmon-self-policy-v1:"), raw...), nil
}

// SignNodeSelfPolicy signs a NodeSelfPolicy with the node's own Ed25519 private key so neither a stolen
// web token nor a compromised coordination server can forge a remote AllowHostPTY / ActAsConnector escalation.
func SignNodeSelfPolicy(nodeID string, p NodeSelfPolicy, signedAt int64, priv ed25519.PrivateKey) (NodeSelfPolicy, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return p, errors.New("invalid ed25519 private key")
	}
	if signedAt <= 0 {
		signedAt = time.Now().Unix()
	}
	msg, err := buildSelfPolicySignBytes(nodeID, p, signedAt)
	if err != nil {
		return p, err
	}
	out := p
	out.SignedAt = signedAt
	out.Signature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, msg))
	return out, nil
}

// VerifyNodeSelfPolicy verifies that a NodeSelfPolicy was signed by the node's Ed25519 keypair within ±10 minutes.
func VerifyNodeSelfPolicy(nodeID string, p NodeSelfPolicy, pub ed25519.PublicKey, now time.Time) error {
	if len(pub) != ed25519.PublicKeySize {
		return errors.New("invalid node public key")
	}
	if p.SignedAt <= 0 || strings.TrimSpace(p.Signature) == "" {
		return errors.New("missing node policy signature")
	}
	skew := now.Unix() - p.SignedAt
	if skew < 0 {
		skew = -skew
	}
	if skew > 600 {
		return errors.New("node policy signature expired")
	}
	sig, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(p.Signature))
	if err != nil || len(sig) != ed25519.SignatureSize {
		return errors.New("malformed node policy signature")
	}
	msg, err := buildSelfPolicySignBytes(nodeID, p, p.SignedAt)
	if err != nil {
		return err
	}
	if !ed25519.Verify(pub, msg, sig) {
		return errors.New("node policy signature verification failed")
	}
	return nil
}

type canonicalRegisterNodePayload struct {
	NodeID    string `json:"nid"`
	PublicKey string `json:"pk"`
	SignedAt  int64  `json:"iat"`
}

func buildRegisterNodeSignBytes(nodeID, pubKeyB64 string, signedAt int64) ([]byte, error) {
	raw, err := json.Marshal(canonicalRegisterNodePayload{
		NodeID:    strings.TrimSpace(nodeID),
		PublicKey: strings.TrimSpace(pubKeyB64),
		SignedAt:  signedAt,
	})
	if err != nil {
		return nil, err
	}
	return append([]byte("sshmon-node-pop-v1:"), raw...), nil
}

// SignRegisterNodeRequest attaches an Ed25519 Proof-of-Possession signature to RegisterNodeRequest.
func SignRegisterNodeRequest(req RegisterNodeRequest, signedAt int64, priv ed25519.PrivateKey) (RegisterNodeRequest, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return req, errors.New("invalid ed25519 private key")
	}
	if signedAt <= 0 {
		signedAt = time.Now().Unix()
	}
	msg, err := buildRegisterNodeSignBytes(req.NodeID, req.PublicKey, signedAt)
	if err != nil {
		return req, err
	}
	out := req
	out.SignedAt = signedAt
	out.Signature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, msg))
	return out, nil
}

// VerifyRegisterNodeRequest verifies the Ed25519 Proof-of-Possession signature on RegisterNodeRequest.
func VerifyRegisterNodeRequest(req RegisterNodeRequest, pub ed25519.PublicKey, now time.Time) error {
	if len(pub) != ed25519.PublicKeySize {
		return errors.New("invalid ed25519 public key")
	}
	if req.SignedAt <= 0 || strings.TrimSpace(req.Signature) == "" {
		return errors.New("missing registration proof signature")
	}
	skew := now.Unix() - req.SignedAt
	if skew < 0 {
		skew = -skew
	}
	if skew > 600 {
		return errors.New("registration proof signature expired")
	}
	sig, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(req.Signature))
	if err != nil || len(sig) != ed25519.SignatureSize {
		return errors.New("malformed registration proof signature")
	}
	msg, err := buildRegisterNodeSignBytes(req.NodeID, req.PublicKey, req.SignedAt)
	if err != nil {
		return err
	}
	if !ed25519.Verify(pub, msg, sig) {
		return errors.New("registration proof signature invalid")
	}
	return nil
}

type CreateShareRequest struct {
	NodeID             string       `json:"nodeId"`
	Note               string       `json:"note"`
	AllowHostMetrics   bool         `json:"allowHostMetrics"`
	AllowHostPTY       bool         `json:"allowHostPTY"`
	AllowHostSSH       bool         `json:"allowHostSSH"`
	HostSSHPort        int          `json:"hostSSHPort,omitempty"`
	AllowLocalForwards bool         `json:"allowLocalForwards"`
	LocalForwardPorts  []int        `json:"localForwardPorts,omitempty"`
	SubnetPolicy       SubnetPolicy `json:"subnetPolicy"`
	MaxUses            int          `json:"maxUses"`          // 0 = unlimited redemptions
	MaxSessions        int          `json:"maxSessions"`      // 0 = unlimited connections per grant
	ExpiresInSeconds   int64        `json:"expiresInSeconds"` // 0 = never expires
}

type ShareCodeInfo struct {
	ID                 string       `json:"id"`
	Code               string       `json:"code"`     // e.g. SM-8K2P-9X4A
	ShareURL           string       `json:"shareUrl"` // sshmon://share/SM-8K2P-9X4A?server=...
	NodeID             string       `json:"nodeId"`
	NodeName           string       `json:"nodeName"`
	OwnerUserID        string       `json:"ownerUserId"`
	OwnerUsername      string       `json:"ownerUsername"`
	Note               string       `json:"note"`
	AllowHostMetrics   bool         `json:"allowHostMetrics"`
	AllowHostPTY       bool         `json:"allowHostPTY"`
	AllowHostSSH       bool         `json:"allowHostSSH"`
	HostSSHPort        int          `json:"hostSSHPort,omitempty"`
	AllowLocalForwards bool         `json:"allowLocalForwards"`
	LocalForwardPorts  []int        `json:"localForwardPorts,omitempty"`
	SubnetPolicy       SubnetPolicy `json:"subnetPolicy"`
	MaxUses            int          `json:"maxUses"`
	UsedCount          int          `json:"usedCount"`
	MaxSessions        int          `json:"maxSessions"`
	ExpiresAt          *time.Time   `json:"expiresAt,omitempty"`
	RevokedAt          *time.Time   `json:"revokedAt,omitempty"`
	CreatedAt          time.Time    `json:"createdAt"`
}

type RedeemShareRequest struct {
	Code string `json:"code"`
}

type ShareGrantInfo struct {
	ID                 string       `json:"id"`
	ShareCodeID        string       `json:"shareCodeId"`
	Code               string       `json:"code"`
	NodeID             string       `json:"nodeId"`
	NodeName           string       `json:"nodeName"`
	OwnerUserID        string       `json:"ownerUserId"`
	OwnerUsername      string       `json:"ownerUsername"`
	GranteeUserID      string       `json:"granteeUserId"`
	GranteeUsername    string       `json:"granteeUsername"`
	AllowHostMetrics   bool         `json:"allowHostMetrics"`
	AllowHostPTY       bool         `json:"allowHostPTY"`
	AllowHostSSH       bool         `json:"allowHostSSH"`
	HostSSHPort        int          `json:"hostSSHPort,omitempty"`
	AllowLocalForwards bool         `json:"allowLocalForwards"`
	LocalForwardPorts  []int        `json:"localForwardPorts,omitempty"`
	SubnetPolicy       SubnetPolicy `json:"subnetPolicy"`
	MaxSessions        int          `json:"maxSessions"`
	UsedSessions       int          `json:"usedSessions"`
	ExpiresAt          *time.Time   `json:"expiresAt,omitempty"`
	RevokedAt          *time.Time   `json:"revokedAt,omitempty"`
	GrantTicket        string       `json:"grantTicket,omitempty"`
	CreatedAt          time.Time    `json:"createdAt"`
}

// GrantTicket TTL and revocation retention bounds.
const (
	// DefaultGrantTicketTTL is the default finite lifetime for newly signed offline GrantTickets.
	DefaultGrantTicketTTL = 12 * time.Hour
	// MaxGrantTicketTTL is the hard upper bound for any newly issued GrantTicket lifetime.
	MaxGrantTicketTTL = 24 * time.Hour
	// GrantTicketRefreshLeadTime is how far ahead of expiry an online daemon proactively refreshes
	// shared peer GrantTickets from the coordination server.
	GrantTicketRefreshLeadTime = 2 * time.Hour
	// GrantTicketRevocationSkew tolerates modest server/peer clock skew when pruning server-issued
	// revocation records after MaxGrantTicketTTL has elapsed.
	GrantTicketRevocationSkew = 1 * time.Hour
)

// RevocationRecord carries a revoked grant or share ID and an optional Unix-second expiry
// after which no valid GrantTicket referencing it can verify.
type RevocationRecord struct {
	ID        string `json:"id"`
	ExpiresAt int64  `json:"expiresAt,omitempty"`
}

// RevocationExpiryUnix returns the Unix-second timestamp after which no valid GrantTicket for a
// grant/share revoked at revokedAt can still verify (incorporating MaxGrantTicketTTL and
// GrantTicketRevocationSkew, bounded earlier by grantExpiresAt when non-nil).
func RevocationExpiryUnix(revokedAt time.Time, grantExpiresAt *time.Time) int64 {
	if revokedAt.IsZero() {
		return 0
	}
	horizon := revokedAt.UTC().Add(MaxGrantTicketTTL + GrantTicketRevocationSkew)
	if grantExpiresAt != nil {
		ge := grantExpiresAt.UTC().Add(GrantTicketRevocationSkew)
		if ge.Before(horizon) {
			horizon = ge
		}
	}
	return horizon.Unix()
}

// GrantTicketPayload is cryptographically signed by sshmon-server's Ed25519 private key
// and verified locally by the target peer node on every cross-account stream open.
type GrantTicketPayload struct {
	GrantID            string       `json:"gid"`
	ShareCodeID        string       `json:"sid"`
	TargetNodeID       string       `json:"nid"`
	OwnerUserID        string       `json:"oid"`
	GranteeUserID      string       `json:"uid"`
	AllowedPubKeys     []string     `json:"pks"` // base64 Ed25519 pubkeys of grantee's nodes
	AllowHostMetrics   bool         `json:"hm"`
	AllowHostPTY       bool         `json:"hp"`
	AllowHostSSH       bool         `json:"hs,omitempty"`
	HostSSHPort        int          `json:"hsp,omitempty"`
	AllowLocalForwards bool         `json:"lf,omitempty"`
	LocalForwardPorts  []int        `json:"lfp,omitempty"`
	SubnetPolicy       SubnetPolicy `json:"sp"`
	MaxSessions        int          `json:"ms"`
	IssuedAt           int64        `json:"iat"`
	ExpiresAt          int64        `json:"exp"` // Unix seconds; must be > 0 (finite short TTL)
}

func SignGrantTicket(payload GrantTicketPayload, priv ed25519.PrivateKey) (string, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	sig := ed25519.Sign(priv, raw)
	return base64.RawURLEncoding.EncodeToString(raw) + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

// GrantTicketExpiry parses the Unix-second ExpiresAt claim from a GrantTicket without verifying
// its signature. Intended solely for client-side proactive refresh scheduling; authorization must
// always call VerifyGrantTicket.
func GrantTicketExpiry(ticket string) (int64, error) {
	splitAt := strings.IndexByte(ticket, '.')
	if splitAt <= 0 || splitAt >= len(ticket)-1 {
		return 0, errors.New("malformed grant ticket")
	}
	raw, err := base64.RawURLEncoding.DecodeString(ticket[:splitAt])
	if err != nil {
		return 0, fmt.Errorf("decode ticket payload: %w", err)
	}
	var payload struct {
		ExpiresAt int64 `json:"exp"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return 0, fmt.Errorf("unmarshal ticket payload: %w", err)
	}
	return payload.ExpiresAt, nil
}

// GrantTicketNeedsRefresh reports whether ticket is missing a finite expiry, is already expired,
// or will expire within lead from now.
func GrantTicketNeedsRefresh(ticket string, now time.Time, lead time.Duration) bool {
	if strings.TrimSpace(ticket) == "" {
		return false
	}
	exp, err := GrantTicketExpiry(ticket)
	if err != nil || exp <= 0 {
		return true
	}
	if lead < 0 {
		lead = 0
	}
	return now.Add(lead).Unix() >= exp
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
	if payload.ExpiresAt <= 0 {
		return nil, errors.New("grant ticket missing finite expiry")
	}
	if now.Unix() >= payload.ExpiresAt {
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
	Type             string              `json:"type"` // "hello", "peers_snapshot", "peer_update", "punch_request", "punch_start", "grant_revoked", "policy_updated", "ping", "pong", "metrics", "metrics_rate"
	FromNodeID       string              `json:"fromNodeId,omitempty"`
	ToNodeID         string              `json:"toNodeId,omitempty"`
	NATType          NATType             `json:"natType,omitempty"`
	HomeRelayID      string              `json:"homeRelayId,omitempty"`
	Endpoints        []CandidateEndpoint `json:"endpoints,omitempty"`
	LANSubnets       []string            `json:"lanSubnets,omitempty"`
	Peers            []NodeInfo          `json:"peers,omitempty"`
	Node             *NodeInfo           `json:"node,omitempty"`
	GrantID          string              `json:"grantId,omitempty"`
	ShareID          string              `json:"shareId,omitempty"`
	ShareRevoked     bool                `json:"shareRevoked,omitempty"`     // true on grant_revoked when the share code itself was revoked (not a single-grant revoke)
	RevokedExpiresAt int64               `json:"revokedExpiresAt,omitempty"` // optional Unix-second revocation expiry horizon for live grant_revoked
	RevokedGrants    []RevocationRecord  `json:"revokedGrants,omitempty"`
	RevokedShares    []RevocationRecord  `json:"revokedShares,omitempty"`
	Metrics          *NodeMetricsPayload `json:"metrics,omitempty"`
	IntervalSeconds  int                 `json:"intervalSeconds,omitempty"`
	UDPRelayPort     int                 `json:"udpRelayPort,omitempty"`
	UDPRelayToken    string              `json:"udpRelayToken,omitempty"`
	RelayRegions     []RelayRegion       `json:"relayRegions,omitempty"`
	Timestamp        int64               `json:"timestamp,omitempty"`
}

// StreamOpenRequest is the length-prefixed / newline JSON header sent first on every QUIC stream.
type StreamOpenRequest struct {
	Kind              StreamKind        `json:"kind"`
	Target            string            `json:"target,omitempty"`            // host:port for SUBNET_TCP
	RemotePort        uint16            `json:"remotePort,omitempty"`        // loopback port for STREAM_LOCAL_PORT
	Cols              uint16            `json:"cols,omitempty"`              // initial columns for PEER_PTY
	Rows              uint16            `json:"rows,omitempty"`              // initial rows for PEER_PTY
	Term              string            `json:"term,omitempty"`              // e.g. xterm-256color
	SessionID         string            `json:"sessionId,omitempty"`         // optional persistent resumable PTY/stream session ID
	Resumable         bool              `json:"resumable,omitempty"`         // true when client requests framed ResumableStream layer
	ResumeOffset      uint64            `json:"resumeOffset,omitempty"`      // byte offset already received by client
	GrantTicket       string            `json:"grantTicket,omitempty"`       // required if cross-account
	ClientTime        int64             `json:"clientTime,omitempty"`        // unix nano for PING_DIAG
	Cwd               string            `json:"cwd,omitempty"`               // optional working directory for PEER_PTY
	Command           string            `json:"command,omitempty"`           // optional executable to spawn for PEER_PTY
	Args              []string          `json:"args,omitempty"`              // optional argv for Command
	Env               map[string]string `json:"env,omitempty"`               // optional sanitized env overrides for PEER_PTY
	AttachMode        string            `json:"attachMode,omitempty"`        // create | attach | observe | takeover
	ClientInstanceID  string            `json:"clientInstanceId,omitempty"`  // unique per-client-instance ID for hot-migration leg replacement
	DeviceName        string            `json:"deviceName,omitempty"`        // human-readable caller device label
	Labels            map[string]string `json:"labels,omitempty"`            // optional metadata labels (projectId, workspaceId, agentKind, ...)
	RingCapacityBytes int               `json:"ringCapacityBytes,omitempty"` // optional replay ring buffer size (clamped server-side)
}

type StreamOpenResponse struct {
	OK                   bool     `json:"ok"`
	Error                string   `json:"error,omitempty"`
	LinkType             LinkType `json:"linkType,omitempty"`
	ServerTime           int64    `json:"serverTime,omitempty"`
	Resumable            bool     `json:"resumable,omitempty"`            // true when server accepted framed ResumableStream layer
	Resumed              bool     `json:"resumed,omitempty"`              // true when reattached to an existing live PTY/stream session
	BaseOffset           uint64   `json:"baseOffset,omitempty"`           // earliest offset available in session replay ring
	CurrentOffset        uint64   `json:"currentOffset,omitempty"`        // latest produced byte offset on remote session
	ServerReadOffset     uint64   `json:"serverReadOffset,omitempty"`     // cumulative client->server bytes already committed on server
	AttachmentID         uint64   `json:"attachmentId,omitempty"`         // server-assigned attachment generation ID for PEER_PTY
	Role                 string   `json:"role,omitempty"`                 // controller | observer
	WriteMode            string   `json:"writeMode,omitempty"`            // exclusive | shared
	ControllerDeviceName string   `json:"controllerDeviceName,omitempty"` // current controller device name, if any
	RingCapacityBytes    int      `json:"ringCapacityBytes,omitempty"`    // effective session replay ring capacity in bytes
}

// ResumableStream frame types: 1 byte type + 4 byte big-endian length.
const (
	ResumableFrameData      byte = 1 // raw stream bytes
	ResumableFrameAck       byte = 2 // 8-byte big-endian cumulative received byte offset
	ResumableFrameHalfClose byte = 3 // 8-byte big-endian final byte offset before EOF/CloseWrite
	ResumableFrameClose     byte = 4 // explicit session teardown
	ResumableFramePing      byte = 5 // keepalive probe
	ResumableFramePong      byte = 6 // keepalive ack
	ResumableFrameMigrate   byte = 7 // graceful hot-migration leg switch
)

// PTYFrameHeader frames PEER_PTY stream messages: 1 byte type + 4 byte big-endian length.
const (
	PTYFrameData    byte = 1 // raw terminal bytes
	PTYFrameResize  byte = 2 // JSON {"cols":120,"rows":36}
	PTYFrameExit    byte = 3 // JSON {"exitCode":0}
	PTYFrameClose   byte = 4 // explicit client disconnect -> terminate remote PTY (controller only)
	PTYFramePing    byte = 5 // application-level keepalive probe
	PTYFramePong    byte = 6 // application-level keepalive ack
	PTYFrameMigrate byte = 7 // seamless Relay -> Direct path upgrade hint (0ms reattach)
	PTYFrameControl byte = 8 // JSON PTYControlPayload (claim_control, release_control, presence_update, control_denied, set_write_mode, overflow_reset)
	PTYFrameDetach  byte = 9 // explicit client detach -> detach caller without terminating remote PTY
)

// Multi-attach PTY mode, role, write-arbitration, ownership scope, and control constants.
const (
	PTYAttachCreate   = "create"
	PTYAttachAttach   = "attach"
	PTYAttachObserve  = "observe"
	PTYAttachTakeover = "takeover"

	PTYRoleController = "controller"
	PTYRoleObserver   = "observer"

	PTYWriteModeExclusive = "exclusive"
	PTYWriteModeShared    = "shared"

	PTYShareScopeAccount = "account"
	PTYShareScopeGrant   = "grant"
	PTYShareScopePubKey  = "pubkey"

	PTYControlClaimControl   = "claim_control"
	PTYControlReleaseControl = "release_control"
	PTYControlPresenceUpdate = "presence_update"
	PTYControlDenied         = "control_denied"
	PTYControlSetWriteMode   = "set_write_mode"
	PTYControlOverflowReset  = "overflow_reset"

	PTYCtrlListSessions     = "list_sessions"
	PTYCtrlInspectSession   = "inspect_session"
	PTYCtrlCreateSession    = "create_session"
	PTYCtrlTerminateSession = "terminate_session"
)

type PTYResizePayload struct {
	Cols  uint16 `json:"cols"`
	Rows  uint16 `json:"rows"`
	Force bool   `json:"force,omitempty"`
}

// PTYAttachmentInfo describes one live attachment connected to a managed PTY session.
type PTYAttachmentInfo struct {
	ID               uint64 `json:"id"`
	NodeID           string `json:"nodeId,omitempty"`
	ClientInstanceID string `json:"clientInstanceId,omitempty"`
	DeviceName       string `json:"deviceName,omitempty"`
	Role             string `json:"role"`
	Cols             uint16 `json:"cols,omitempty"`
	Rows             uint16 `json:"rows,omitempty"`
	LastActiveAt     int64  `json:"lastActiveAt,omitempty"`
}

// PTYControlPayload is carried inside PTYFrameControl (type = 8).
type PTYControlPayload struct {
	Action               string              `json:"action"`
	WriteMode            string              `json:"writeMode,omitempty"`
	ControllerID         uint64              `json:"controllerId,omitempty"`
	ControllerNodeID     string              `json:"controllerNodeId,omitempty"`
	ControllerDeviceName string              `json:"controllerDeviceName,omitempty"`
	Reason               string              `json:"reason,omitempty"`
	YourAttachmentID     uint64              `json:"yourAttachmentId,omitempty"`
	YourRole             string              `json:"yourRole,omitempty"`
	Cols                 uint16              `json:"cols,omitempty"`
	Rows                 uint16              `json:"rows,omitempty"`
	BaseOffset           uint64              `json:"baseOffset,omitempty"`
	CurrentOffset        uint64              `json:"currentOffset,omitempty"`
	RecoveryBytes        int                 `json:"recoveryBytes,omitempty"`
	Attachments          []PTYAttachmentInfo `json:"attachments,omitempty"`
}

// PTYCtrlRequest is a newline-delimited JSON request sent on StreamPeerPTYCtrl streams.
type PTYCtrlRequest struct {
	Action            string            `json:"action"` // list_sessions | inspect_session | create_session | terminate_session
	SessionID         string            `json:"sessionId,omitempty"`
	Cols              uint16            `json:"cols,omitempty"`
	Rows              uint16            `json:"rows,omitempty"`
	Term              string            `json:"term,omitempty"`
	Cwd               string            `json:"cwd,omitempty"`
	Command           string            `json:"command,omitempty"`
	Args              []string          `json:"args,omitempty"`
	Env               map[string]string `json:"env,omitempty"`
	Labels            map[string]string `json:"labels,omitempty"`
	RingCapacityBytes int               `json:"ringCapacityBytes,omitempty"`
	WriteMode         string            `json:"writeMode,omitempty"`
}

// ManagedPTYSessionInfo summarizes one managed persistent PTY session returned by PEER_PTY_CTRL.
type ManagedPTYSessionInfo struct {
	SessionID            string              `json:"sessionId"`
	OwnerUserID          string              `json:"ownerUserId,omitempty"`
	ShareScope           string              `json:"shareScope,omitempty"`
	GrantID              string              `json:"grantId,omitempty"`
	Cwd                  string              `json:"cwd,omitempty"`
	Command              string              `json:"command,omitempty"`
	Args                 []string            `json:"args,omitempty"`
	Labels               map[string]string   `json:"labels,omitempty"`
	Cols                 uint16              `json:"cols,omitempty"`
	Rows                 uint16              `json:"rows,omitempty"`
	RingCapacityBytes    int                 `json:"ringCapacityBytes"`
	BaseOffset           uint64              `json:"baseOffset"`
	CurrentOffset        uint64              `json:"currentOffset"`
	WriteMode            string              `json:"writeMode"`
	ControllerID         uint64              `json:"controllerId,omitempty"`
	ControllerDeviceName string              `json:"controllerDeviceName,omitempty"`
	AttachmentCount      int                 `json:"attachmentCount"`
	Attachments          []PTYAttachmentInfo `json:"attachments,omitempty"`
	Exited               bool                `json:"exited"`
	ExitCode             int                 `json:"exitCode,omitempty"`
	CreatedAt            int64               `json:"createdAt"`
	DetachedAt           int64               `json:"detachedAt,omitempty"`
}

// PTYCtrlResponse is the newline-delimited JSON response sent on StreamPeerPTYCtrl streams.
type PTYCtrlResponse struct {
	OK       bool                    `json:"ok"`
	Error    string                  `json:"error,omitempty"`
	Sessions []ManagedPTYSessionInfo `json:"sessions,omitempty"`
	Session  *ManagedPTYSessionInfo  `json:"session,omitempty"`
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
	Node         NodeInfo `json:"node"`
	LinkType     LinkType `json:"linkType"`
	RTTMillis    int64    `json:"rttMillis"`
	RTTUpdatedAt int64    `json:"rttUpdatedAt,omitempty"` // Unix milliseconds of latest RTT sample
	RemoteAddr   string   `json:"remoteAddr,omitempty"`
	LastError    string   `json:"lastError,omitempty"`
	KeyConflict  bool     `json:"keyConflict,omitempty"`
}

type DaemonStatus struct {
	Running         bool                 `json:"running"`
	Hibernated      bool                 `json:"hibernated,omitempty"`
	Version         string               `json:"version,omitempty"`
	PID             int                  `json:"pid,omitempty"`
	LoggedIn        bool                 `json:"loggedIn"`
	ServerURL       string               `json:"serverUrl"`
	SignalConnected bool                 `json:"signalConnected"`
	SelfNodeID      string               `json:"selfNodeId"`
	SelfPublicKey   string               `json:"selfPublicKey"`
	SelfNATType     NATType              `json:"selfNatType"`
	HomeRelayID     string               `json:"homeRelayId,omitempty"`
	RelayRegions    []RelayRegion        `json:"relayRegions,omitempty"`
	SelfPolicy      NodeSelfPolicy       `json:"selfPolicy"`
	NetPrefs        NetPreferences       `json:"netPrefs"`
	PortMapStatus   string               `json:"portMapStatus,omitempty"`
	UDPRelayActive  bool                 `json:"udpRelayActive,omitempty"`
	User            *UserInfo            `json:"user,omitempty"`
	Peers           []PeerRuntimeStatus  `json:"peers"`
	MyShares        []ShareCodeInfo      `json:"myShares"`
	ReceivedGrants  []ShareGrantInfo     `json:"receivedGrants"`
	LocalForwards   []LocalForwardStatus `json:"localForwards,omitempty"`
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
