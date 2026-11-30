package sshcore

import (
	"context"
	"errors"
	"net"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// Prompt kinds emitted through PromptBroker and /v1/ssh/prompts/poll.
const (
	PromptHostKeyUnknown = "hostKeyUnknown"
	PromptHostKeyChanged = "hostKeyChanged"
	PromptPassword       = "password"
	PromptPassphrase     = "passphrase"
	PromptOneTimeCode    = "oneTimeCode"
)

// Port forward kinds.
const (
	ForwardKindLocal         = "local"
	ForwardKindRemote        = "remote"
	ForwardKindDynamicSOCKS5 = "dynamicSOCKS5"
)

// Port forward states.
const (
	ForwardStateActive  = "active"
	ForwardStateStopped = "stopped"
	ForwardStateError   = "error"
)

// Peer routing modes for Mesh-tunneled SSH connections.
const (
	PeerRouteSubnetTCP = "SUBNET_TCP"
	PeerRouteHostSSH   = "HOST_SSH"
)

// Sentinel errors for structured failure classification across macOS and iOS.
var (
	ErrInvalidRequest     = errors.New("invalid SSH connection request")
	ErrAuthFailed         = errors.New("Authentication failed")
	ErrPassphraseRequired = errors.New("SSH private key passphrase required")
	ErrHostKeyUnknown     = errors.New("Host key verification failed: unknown host key")
	ErrHostKeyChanged     = errors.New("REMOTE HOST IDENTIFICATION HAS CHANGED")
	ErrHostTrustRejected  = errors.New("Host key verification failed")
	ErrPromptCancelled    = errors.New("interactive SSH prompt cancelled")
	ErrPromptTimedOut     = errors.New("interactive SSH prompt timed out")
	ErrNotConnected       = errors.New("no active SSH connection")
)

// JumpConfig describes an SSH bastion / jump host hop.
type JumpConfig struct {
	Host           string `json:"host"`
	Port           int    `json:"port"`
	Username       string `json:"username"`
	AuthMethod     string `json:"authMethod"` // "password" | "privateKey" | "agent" | "automatic"
	Password       string `json:"password,omitempty"`
	PrivateKeyPath string `json:"privateKeyPath,omitempty"`
	PrivateKeyPEM  string `json:"privateKeyPEM,omitempty"`
	Passphrase     string `json:"passphrase,omitempty"`
}

// ConnectionRequest is the unified cross-platform SSH connection contract.
type ConnectionRequest struct {
	ServerID       string      `json:"serverId"`
	Host           string      `json:"host"`
	Port           int         `json:"port"`
	Username       string      `json:"username"`
	AuthMethod     string      `json:"authMethod"` // "password" | "privateKey" | "agent" | "automatic"
	Password       string      `json:"password,omitempty"`
	PrivateKeyPath string      `json:"privateKeyPath,omitempty"`
	PrivateKeyPEM  string      `json:"privateKeyPEM,omitempty"`
	Passphrase     string      `json:"passphrase,omitempty"`
	KnownHostsPath string      `json:"knownHostsPath,omitempty"`
	TimeoutSeconds int         `json:"timeoutSeconds"`
	BypassTUN      bool        `json:"bypassTUN"`
	PeerNodeID     string      `json:"peerNodeId,omitempty"`
	PeerRoute      string      `json:"peerRoute,omitempty"` // "" / "SUBNET_TCP" (default) | "HOST_SSH"
	Jump           *JumpConfig `json:"jump,omitempty"`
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

// PortForwardRule defines a Local (-L), Remote (-R), or Dynamic SOCKS5 (-D) tunnel rule.
type PortForwardRule struct {
	ID         string `json:"id"`
	Enabled    bool   `json:"enabled"`
	Label      string `json:"label"`
	Kind       string `json:"kind"` // "local" | "remote" | "dynamicSOCKS5"
	BindHost   string `json:"bindHost"`
	BindPort   int    `json:"bindPort"`
	TargetHost string `json:"targetHost"`
	TargetPort int    `json:"targetPort"`
}

// PortForwardStatus describes live runtime state for one port forward rule.
type PortForwardStatus struct {
	RuleID            string `json:"ruleId"`
	State             string `json:"state"` // "active" | "stopped" | "error"
	BoundAddress      string `json:"boundAddress"`
	ActiveConnections int    `json:"activeConnections"`
	Error             string `json:"error"`
}

// PromptItem is an interactive verification or secret prompt emitted by sshcore.
type PromptItem struct {
	PromptID    string `json:"promptId"`
	SessionID   string `json:"sessionId"`
	Kind        string `json:"kind"` // "hostKeyUnknown" | "hostKeyChanged" | "password" | "passphrase" | "oneTimeCode"
	Host        string `json:"host"`
	Port        int    `json:"port"`
	Username    string `json:"username"`
	Algorithm   string `json:"algorithm"`
	Fingerprint string `json:"fingerprint"`
	Title       string `json:"title"`
	Instruction string `json:"instruction"`
	PromptText  string `json:"promptText"`
	Echo        bool   `json:"echo"`
}

// PromptResponse carries the user's answer to a pending PromptItem.
type PromptResponse struct {
	PromptID string `json:"promptId"`
	Accepted bool   `json:"accepted"`
	Secret   string `json:"secret,omitempty"`
	Remember bool   `json:"remember,omitempty"`
}

// DialOptions injects platform-specific transport dialers, host-key verification, and prompt brokering.
type DialOptions struct {
	// DirectDial dials standard TCP (defaults to net.Dialer).
	DirectDial func(ctx context.Context, addr string) (net.Conn, error)
	// BypassTUNDial dials bypassing proxy TUN interfaces on desktop platforms.
	BypassTUNDial func(ctx context.Context, addr string) (net.Conn, error)
	// MeshSubnetDial opens a fail-closed Mesh SUBNET_TCP stream through peerNodeID.
	MeshSubnetDial func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error)
	// MeshHostSSHDial opens a fail-closed Mesh HOST_SSH stream to peerNodeID's local loopback sshd.
	MeshHostSSHDial func(ctx context.Context, peerNodeID string) (net.Conn, error)
	// CustomHostKeyCallback overrides OpenSSH known_hosts file handling (used by iOS HostKeyTrustStore).
	CustomHostKeyCallback func(isJump bool, host string, port int, hostname string, remote net.Addr, key ssh.PublicKey) error
	// Broker handles interactive host key, passphrase, password, and 2FA/OTP prompts.
	Broker *PromptBroker
	// PromptSessionID routes Broker prompts to a specific caller polling session.
	PromptSessionID string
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
	case "privatekey", "publickey", "key":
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
	if IsHostSSHRoute(req.PeerRoute) {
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
	return validateHostAndUser(req.Host, req.Username)
}

func resolveTargetHostKeyIdentity(req ConnectionRequest) (displayHost string, khHost string, khPort int) {
	if IsHostSSHRoute(req.PeerRoute) && (req.Jump == nil || strings.TrimSpace(req.Jump.Host) == "") {
		display := strings.TrimSpace(req.Host)
		if display == "" {
			display = HostSSHScopeKey(req.PeerNodeID)
		}
		return display, HostSSHKnownHostAlias(req.PeerNodeID), 22
	}
	h := strings.TrimSpace(req.Host)
	return h, h, normalizePort(req.Port)
}
