package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
)

// Prompt kinds emitted through PromptBroker.
const (
	PromptHostKeyUnknown = "hostKeyUnknown"
	PromptHostKeyChanged = "hostKeyChanged"
	PromptPassword       = "password"
	PromptPassphrase     = "passphrase"
	PromptOneTimeCode    = "oneTimeCode"
	PromptChallenge      = "challenge"
	PromptExternalSign   = "externalSign"
)

// Port forward kinds.
const (
	ForwardKindLocal         = "local"
	ForwardKindRemote        = "remote"
	ForwardKindDynamicSOCKS5 = "dynamicSOCKS5"
	ForwardKindLocalUnix     = "localUnix"
	ForwardKindRemoteUnix    = "remoteUnix"
)

// Port forward states.
const (
	ForwardStateActive       = "active"
	ForwardStateReconnecting = "reconnecting"
	ForwardStateStopped      = "stopped"
	ForwardStateAuthRequired = "authRequired"
	ForwardStateError        = "error"
)

// Peer routing modes for Mesh-tunneled SSH connections.
const (
	PeerRouteSubnetTCP = "SUBNET_TCP"
	PeerRouteHostSSH   = "HOST_SSH"
)

// Persistent remote session wrapping modes.
const (
	PersistentSessionNone   = "none"
	PersistentSessionTmux   = "tmux"
	PersistentSessionZellij = "zellij"
	PersistentSessionAuto   = "auto"
)

// MaxJumpChainHops caps multi-hop bastion chains against pathological configurations.
const MaxJumpChainHops = 16

// Sentinel errors for structured failure classification across macOS and iOS.
var (
	ErrInvalidRequest     = errors.New("invalid SSH connection request")
	ErrAuthFailed         = errors.New("Authentication failed")
	ErrAuthRequired       = errors.New("SSH authentication required")
	ErrPassphraseRequired = errors.New("SSH private key passphrase required")
	ErrHostKeyUnknown     = errors.New("Host key verification failed: unknown host key")
	ErrHostKeyChanged     = errors.New("REMOTE HOST IDENTIFICATION HAS CHANGED")
	ErrHostKeyRevoked     = errors.New("Host key verification failed: host key revoked")
	ErrHostTrustRejected  = errors.New("Host key verification failed")
	ErrPromptCancelled    = errors.New("interactive SSH prompt cancelled")
	ErrPromptTimedOut     = errors.New("interactive SSH prompt timed out")
	ErrNotConnected       = errors.New("no active SSH connection")
)

// PromptAsker is the minimal interactive prompt contract consumed by sshcore.
// mesh/conn.Broker implements it directly without creating an import cycle.
type PromptAsker interface {
	Ask(ctx context.Context, item PromptItem) (PromptResponse, error)
}

// PromptFunc adapts a plain function to PromptAsker (primarily for unit tests).
type PromptFunc func(ctx context.Context, item PromptItem) (PromptResponse, error)

// Ask invokes f, returning ErrPromptCancelled when f is nil.
func (f PromptFunc) Ask(ctx context.Context, item PromptItem) (PromptResponse, error) {
	if f == nil {
		return PromptResponse{}, ErrPromptCancelled
	}
	return f(ctx, item)
}

// HostKeyCheckInfo carries per-hop identity for host-key verification.
type HostKeyCheckInfo struct {
	ServerID string
	IsJump   bool
	JumpHop  *int // nil = target host; 0..n-1 = index in JumpChain
	Host     string
	Port     int
	Username string
	Hostname string
	Remote   net.Addr
	Key      ssh.PublicKey
}

// HostKeyCallbackFunc verifies one SSH hop's server host key.
// Provided by mesh/conn.FileTrustStore; when nil sshcore fails closed.
type HostKeyCallbackFunc func(ctx context.Context, info HostKeyCheckInfo) error

// ExternalSignFunc performs hardware-bound signing (e.g. Apple Secure Enclave P-256 or FIDO2 sk-*).
type ExternalSignFunc func(
	ctx context.Context,
	keyRef string,
	publicKey ssh.PublicKey,
	data []byte,
	algorithm string,
) (*ssh.Signature, error)

// ExternalKeySpec describes a non-exportable hardware-backed SSH public key (and optional certificate)
// whose private key never enters Go memory.
type ExternalKeySpec struct {
	KeyRef    string `json:"keyRef"`
	PublicKey string `json:"publicKey"`
	// CertificateFingerprint is the declared SHA256 of the full SSH user
	// certificate blob bound to this key (P2-11 B.5 revision).
	CertificateFingerprint string `json:"-"`
}

// JumpConfig describes an SSH bastion / jump host hop.
type JumpConfig struct {
	ID                       string            `json:"id,omitempty"`
	Host                     string            `json:"host"`
	Port                     int               `json:"port"`
	Username                 string            `json:"username"`
	AuthMethod               string            `json:"authMethod"` // "password" | "privateKey" | "agent" | "automatic"
	PrivateKeyPath           string            `json:"privateKeyPath,omitempty"`
	IdentityFiles            []string          `json:"identityFiles,omitempty"`
	CertificatePath          string            `json:"certificatePath,omitempty"`
	IdentityAgent            string            `json:"identityAgent,omitempty"`
	ExternalKeys             []ExternalKeySpec `json:"externalKeys,omitempty"`
	ExpectedPublicKey        string            `json:"-"`
	RequireInlinePrivateKey  bool              `json:"-"`
	RequireInlineCertificate bool              `json:"-"`
	// ExpectedCertificateFingerprint is the declared SHA256 of the full user
	// certificate blob (inlineIdentity.certificateFingerprint).
	ExpectedCertificateFingerprint string `json:"-"`
	// CredentialRevision is the hop's authorization-source revision (B.21 K1).
	CredentialRevision string `json:"-"`
}

// ConnectionRequest is the unified cross-platform SSH connection contract.
type ConnectionRequest struct {
	ServerID              string            `json:"serverId"`
	Host                  string            `json:"host"`
	Port                  int               `json:"port"`
	Username              string            `json:"username"`
	AuthMethod            string            `json:"authMethod"` // "password" | "privateKey" | "agent" | "automatic"
	PrivateKeyPath        string            `json:"privateKeyPath,omitempty"`
	IdentityFiles         []string          `json:"identityFiles,omitempty"`
	CertificatePath       string            `json:"certificatePath,omitempty"`
	IdentityAgent         string            `json:"identityAgent,omitempty"`
	ExternalKeys          []ExternalKeySpec `json:"externalKeys,omitempty"`
	KnownHostsPath        string            `json:"knownHostsPath,omitempty"`
	TimeoutSeconds        int               `json:"timeoutSeconds"`
	BypassTUN             bool              `json:"bypassTUN"`
	PeerNodeID            string            `json:"peerNodeId,omitempty"`
	PeerRoute             string            `json:"peerRoute,omitempty"` // "" / "SUBNET_TCP" (default) | "HOST_SSH"
	Jump                  *JumpConfig       `json:"jump,omitempty"`
	JumpChain             []JumpConfig      `json:"jumpChain,omitempty"` // Ordered outermost hop -> innermost hop
	PreferredLocale       string            `json:"preferredLocale,omitempty"`
	PersistentSessionMode string            `json:"persistentSessionMode,omitempty"` // "none" | "tmux" | "zellij" | "auto"
	PersistentSessionName string            `json:"persistentSessionName,omitempty"`
	// SSH config aliases identify configuration used by OpenSSH.
	SSHConfigAlias string   `json:"-"`
	JumpAliases    []string `json:"-"`

	// DialCommand is injected by the local route planner. Only its Transport
	// consumes it. It is outside the connection request wire format.
	DialCommand string `json:"-"`
	// CanonicalHostKey identifies this target for EgressPolicy lookup (ACC-00-interface.md §4.3:
	// ServerID when present, otherwise normalized host:port). Outside wire JSON.
	CanonicalHostKey string `json:"-"`
	// EgressMode, AllowPublicDNSFallback, and BypassOverride carry resolved HARD-P0-5
	// egress policy metadata outside the wire format so sshcore isolates pool keys and
	// propagates strict semantics without duplicating policy evaluation.
	EgressMode             proto.EgressMode     `json:"-"`
	AllowPublicDNSFallback bool                 `json:"-"`
	BypassOverride         proto.BypassOverride `json:"-"`
	// ExpectedPublicKey carries declared non-secret inlineIdentity.publicKey so
	// auth can verify legacy encrypted PEMs after passphrase decryption (B.9-3).
	ExpectedPublicKey string `json:"-"`
	// Non-secret identity requirements preserved across credential-free reconnects (B2).
	RequireInlinePrivateKey  bool `json:"-"`
	RequireInlineCertificate bool `json:"-"`
	// ExpectedCertificateFingerprint is the declared SHA256 of the full user
	// certificate blob (inlineIdentity.certificateFingerprint).
	ExpectedCertificateFingerprint string `json:"-"`
	// CredentialRevision is the target's authorization-source revision (B.21 K1).
	CredentialRevision string `json:"-"`
}

// ProbeStage records one step of a multi-stage SSH connectivity probe.
type ProbeStage struct {
	Name       string `json:"name"`
	Label      string `json:"label"`
	Status     string `json:"status"` // "ok" | "failed" | "skipped"
	DurationMs int64  `json:"durationMs"`
	Detail     string `json:"detail"`
}

// ProbeReport summarizes an end-to-end SSH connection test.
type ProbeReport struct {
	OK                   bool         `json:"ok"`
	TCPConnectMs         int64        `json:"tcpConnectMs"`
	JumpConnectMs        int64        `json:"jumpConnectMs"`
	SSHHandshakeMs       int64        `json:"sshHandshakeMs"`
	TotalMs              int64        `json:"totalMs"`
	ServerVersion        string       `json:"serverVersion"`
	HostKeyAlgorithm     string       `json:"hostKeyAlgorithm"`
	HostKeyFingerprint   string       `json:"hostKeyFingerprint"`
	AvailableAuthMethods []string     `json:"availableAuthMethods"`
	Authenticated        bool         `json:"authenticated"`
	RemoteSystemSummary  string       `json:"remoteSystemSummary"`
	FailedStage          string       `json:"failedStage"`
	Error                string       `json:"error"`
	Stages               []ProbeStage `json:"stages"`
}

// GeneratedKeyPair contains a freshly generated Ed25519 key pair in OpenSSH format.
type GeneratedKeyPair struct {
	PublicKey      string `json:"publicKey"`
	PrivateKeyPEM  string `json:"privateKeyPEM"`
	PrivateKeyPath string `json:"privateKeyPath"`
	PublicKeyPath  string `json:"publicKeyPath"`
	Fingerprint    string `json:"fingerprint"`
	Comment        string `json:"comment"`
}

// DeployKeyResult reports the outcome of idempotent authorized_keys deployment.
type DeployKeyResult struct {
	OK               bool   `json:"ok"`
	AlreadyInstalled bool   `json:"alreadyInstalled"`
	Fingerprint      string `json:"fingerprint"`
	Message          string `json:"message"`
}

// PortForwardRule defines a Local (-L), Remote (-R), Dynamic SOCKS5 (-D), or Unix Socket tunnel rule.
type PortForwardRule struct {
	ID               string `json:"id"`
	Enabled          bool   `json:"enabled"`
	Label            string `json:"label"`
	Kind             string `json:"kind"` // "local" | "remote" | "dynamicSOCKS5" | "localUnix" | "remoteUnix"
	BindHost         string `json:"bindHost"`
	BindPort         int    `json:"bindPort"`
	TargetHost       string `json:"targetHost"`
	TargetPort       int    `json:"targetPort"`
	BindSocketPath   string `json:"bindSocketPath,omitempty"`
	TargetSocketPath string `json:"targetSocketPath,omitempty"`
}

// PortForwardStatus describes live runtime state for one port forward rule.
type PortForwardStatus struct {
	RuleID            string `json:"ruleId"`
	State             string `json:"state"` // "active" | "reconnecting" | "stopped" | "error"
	BoundAddress      string `json:"boundAddress"`
	ActiveConnections int    `json:"activeConnections"`
	Error             string `json:"error"`
}

// DialOptions injects platform-specific transport dialers, host-key verification, external signers, and prompt brokering.
type DialOptions struct {
	CredentialSource CredentialSource
	// Transport opens the first-hop stream for each SSH hop. Provided by
	// mesh/conn.NetDialer; when nil only plain direct TCP works and Mesh routes fail closed.
	Transport TransportFunc
	// HostKeyCallback verifies each hop's server host key. Provided by
	// mesh/conn.FileTrustStore; when nil sshcore fails closed with ErrHostKeyUnknown.
	HostKeyCallback HostKeyCallbackFunc
	// BackgroundHostKeyCallback is an independent non-interactive host-key verifier
	// (no Broker or PromptSessionID captured) used by background forward recovery (B5).
	BackgroundHostKeyCallback HostKeyCallbackFunc
	// TrustAddress identifies the pin checked by HostKeyCallback for this connection.
	TrustAddress func(ConnectionRequest) (host string, port int)
	// ExternalSign invokes platform hardware crypto (e.g. Apple Secure Enclave or FIDO2 bridge).
	ExternalSign ExternalSignFunc
	// Broker handles interactive passphrase, password, 2FA/OTP, challenge, and externalSign prompts.
	// mesh/conn.Broker satisfies PromptAsker directly.
	Broker PromptAsker
	// PromptSessionID routes Broker prompts to a specific caller session.
	PromptSessionID string
	// Identity carries the account scope and trust identities bound into the
	// AuthIdentity of every transport this dial authenticates (P2-11 B.11).
	Identity IdentityContext
	// Owner binds an operation to an existing scope (e.g. a pending ticket).
	Owner *BusinessOwner
	// OnAuthDone is invoked as soon as an authentication commits (before
	// Authenticate / Recover return),
	// allowing callers to clear request/credential copies before post-auth work.
	OnAuthDone func()
}

func normalizePort(port int) int {
	if port <= 0 || port > 65535 {
		return 22
	}
	return port
}

func normalizeTimeout(sec int) time.Duration {
	if sec <= 0 {
		return 15 * time.Second
	}
	if sec < 3 {
		return 3 * time.Second
	}
	if sec > 300 {
		return 300 * time.Second
	}
	return time.Duration(sec) * time.Second
}

func normalizeAuthMethod(m string) string {
	switch strings.ToLower(strings.TrimSpace(m)) {
	case "password":
		return "password"
	case "privatekey", "publickey", "key", "secureenclave", "fido2":
		return "privateKey"
	case "agent":
		return "agent"
	default:
		return "automatic"
	}
}

func NormalizePeerRoute(route string) string {
	switch strings.ToUpper(strings.TrimSpace(route)) {
	case PeerRouteHostSSH, "MESH_HOST_SSH":
		return PeerRouteHostSSH
	default:
		return PeerRouteSubnetTCP
	}
}

func IsHostSSHRoute(route string) bool {
	return NormalizePeerRoute(route) == PeerRouteHostSSH
}

// HostSSHKnownHostAlias returns a lowercased, OpenSSH-safe synthetic hostname scoped to one Mesh peer
// so distinct peers' loopback sshd host keys never collide on 127.0.0.1:22.
func HostSSHKnownHostAlias(peerNodeID string) string {
	return "mesh-host-ssh-" + strings.ToLower(strings.TrimSpace(peerNodeID))
}

// HostSSHScopeKey returns the canonical TrustStore scope key for a peer's HOST_SSH tunnel.
func HostSSHScopeKey(peerNodeID string) string {
	return "mesh-host-ssh:" + strings.ToLower(strings.TrimSpace(peerNodeID))
}

// EffectiveJumpChain returns the ordered outermost-to-innermost jump chain for req,
// validating hop fields, maximum depth, and absence of cycles.
func EffectiveJumpChain(req ConnectionRequest) ([]JumpConfig, error) {
	var chain []JumpConfig
	if len(req.JumpChain) > 0 {
		chain = append([]JumpConfig(nil), req.JumpChain...)
	} else if req.Jump != nil {
		chain = []JumpConfig{*req.Jump}
	}

	if len(chain) == 0 {
		return nil, nil
	}
	if len(chain) > MaxJumpChainHops {
		return nil, fmt.Errorf("%w: jump chain exceeds %d hops", ErrInvalidRequest, MaxJumpChainHops)
	}

	seen := make(map[string]struct{}, len(chain)+1)
	for idx, hop := range chain {
		if idx == 0 && IsHostSSHRoute(req.PeerRoute) && strings.TrimSpace(req.PeerNodeID) != "" && strings.TrimSpace(hop.Host) == "" {
			chain[idx].Host = "127.0.0.1"
			hop = chain[idx]
		}
		if err := validateHostAndUser(hop.Host, hop.Username); err != nil {
			return nil, fmt.Errorf("jump hop %d invalid: %w", idx+1, err)
		}
		hopKey := canonicalEndpointKey(hop.Host, hop.Port, hop.Username, hop.ID)
		if _, dup := seen[hopKey]; dup {
			return nil, fmt.Errorf("%w: jump chain cycle detected at %s", ErrInvalidRequest, net.JoinHostPort(strings.TrimSpace(hop.Host), strconv.Itoa(normalizePort(hop.Port))))
		}
		seen[hopKey] = struct{}{}
	}

	if strings.TrimSpace(req.Host) != "" {
		targetEndpoint := canonicalEndpointKey(req.Host, req.Port, req.Username, "")
		serverID := strings.TrimSpace(req.ServerID)
		// Reject direct endpoint self-loop even when hops carry mandatory IDs.
		for idx, hop := range chain {
			hopID := strings.TrimSpace(hop.ID)
			sameEndpoint := canonicalEndpointKey(hop.Host, hop.Port, hop.Username, "") == targetEndpoint
			sameServerID := hopID != "" && serverID != "" && strings.EqualFold(hopID, serverID)
			if sameEndpoint && (hopID == "" || idx == len(chain)-1 || sameServerID) {
				return nil, fmt.Errorf("%w: jump chain loops back to target %s", ErrInvalidRequest, net.JoinHostPort(strings.TrimSpace(req.Host), strconv.Itoa(normalizePort(req.Port))))
			}
		}
	}

	return chain, nil
}

func canonicalEndpointKey(host string, port int, user string, channelID string) string {
	if id := strings.ToLower(strings.TrimSpace(channelID)); id != "" {
		return "id:" + id
	}
	return fmt.Sprintf(
		"%s@%s:%d",
		strings.TrimSpace(user),
		strings.ToLower(strings.TrimSpace(host)),
		normalizePort(port),
	)
}

func hasAnyJumpHop(req ConnectionRequest) bool {
	return len(req.JumpChain) > 0 || req.Jump != nil
}

func validateHostAndUser(host, user string) error {
	h := strings.TrimSpace(host)
	u := strings.TrimSpace(user)
	if h == "" || strings.HasPrefix(h, "-") || strings.ContainsAny(h, "\r\n\x00") {
		return ErrInvalidRequest
	}
	if u == "" || strings.HasPrefix(u, "-") || strings.ContainsAny(u, "\r\n\x00") {
		return ErrInvalidRequest
	}
	return nil
}

func validateConnectionRequest(req ConnectionRequest) error {
	if _, err := EffectiveJumpChain(req); err != nil {
		return err
	}
	hasJump := hasAnyJumpHop(req)
	if IsHostSSHRoute(req.PeerRoute) && !hasJump {
		peerID := strings.TrimSpace(req.PeerNodeID)
		if peerID == "" || strings.HasPrefix(peerID, "-") || strings.ContainsAny(peerID, "\r\n\x00 \t") {
			return ErrInvalidRequest
		}
		u := strings.TrimSpace(req.Username)
		if u == "" || strings.HasPrefix(u, "-") || strings.ContainsAny(u, "\r\n\x00") {
			return ErrInvalidRequest
		}
		h := strings.TrimSpace(req.Host)
		if h != "" && (strings.HasPrefix(h, "-") || strings.ContainsAny(h, "\r\n\x00")) {
			return ErrInvalidRequest
		}
		return nil
	}
	if IsHostSSHRoute(req.PeerRoute) && hasJump {
		peerID := strings.TrimSpace(req.PeerNodeID)
		if peerID == "" || strings.HasPrefix(peerID, "-") || strings.ContainsAny(peerID, "\r\n\x00 \t") {
			return ErrInvalidRequest
		}
	}
	return validateHostAndUser(req.Host, req.Username)
}

func resolveTargetHostKeyIdentity(req ConnectionRequest) (displayHost string, khHost string, khPort int) {
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		display := strings.TrimSpace(req.Host)
		if display == "" {
			display = HostSSHScopeKey(req.PeerNodeID)
		}
		return display, HostSSHKnownHostAlias(req.PeerNodeID), 22
	}
	h := strings.TrimSpace(req.Host)
	return h, h, normalizePort(req.Port)
}
