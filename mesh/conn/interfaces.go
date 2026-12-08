package conn

import (
	"context"
	"errors"
	"fmt"
	"net"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

// Frozen behavioral contract constants from P1-00 §7.
const (
	DefaultPromptTimeout    = 120 * time.Second
	PromptSubscriberBuffer  = 64
	SSEReplayCapacity       = 256
	RouteRTTRefreshInterval = 10 * time.Second

	// ReasonOpenSSHUnsupported is the user-facing reason returned when a target
	// requires system OpenSSH on a platform whose PlatformCaps.OpenSSH is false.
	ReasonOpenSSHUnsupported = "此主机需要系统 OpenSSH（ProxyCommand/FIDO2…），当前平台不支持"
)

// Sentinel errors shared across Planner, Dialer, TrustStore, and PromptBroker.
var (
	// ErrNotDialable is returned by Dialer for RouteLocal (handled directly by
	// netd local PTY) and EngineOpenSSH (spawned by netd PTY manager, using
	// `netd direct-dial` which calls Dialer for the underlying network leg).
	ErrNotDialable = errors.New("route candidate is not dialable by sshcore")

	// ErrOpenSSHUnsupported is returned by Planner when a host requires system
	// OpenSSH (ProxyCommand, FIDO2/sk- keys, GSSAPI, PKCS11) but PlatformCaps.OpenSSH is false.
	ErrOpenSSHUnsupported = errors.New(ReasonOpenSSHUnsupported)

	// ErrPromptTimedOut aliases sshcore.ErrPromptTimedOut for the 120s default timeout.
	ErrPromptTimedOut = sshcore.ErrPromptTimedOut

	// ErrPromptAlreadyAnswered is returned when Respond is called more than once (HTTP 409).
	ErrPromptAlreadyAnswered = errors.New("prompt already answered")

	// ErrPromptNotFound is returned when Respond references an unknown prompt id.
	ErrPromptNotFound = errors.New("prompt not found")

	// ErrPromptIDMismatch is returned when body promptId disagrees with path {id} (HTTP 400).
	ErrPromptIDMismatch = errors.New("promptId in request body does not match path id")

	// ErrInvalidPromptReason is returned when a prompt answer carries an unsupported reason.
	ErrInvalidPromptReason = errors.New("invalid prompt reason")

	// ErrTrustHostChanged aliases sshcore.ErrHostKeyChanged when Accept sees a changed key with replace=false.
	ErrTrustHostChanged = sshcore.ErrHostKeyChanged

	// ErrHostKeyRevoked aliases sshcore.ErrHostKeyRevoked when a presented host key or cert key is revoked.
	ErrHostKeyRevoked = sshcore.ErrHostKeyRevoked

	// ErrTrustReadOnly is returned when attempting to reset a read-only user known_hosts entry.
	ErrTrustReadOnly = errors.New("user known_hosts entry is read-only")

	// ErrTrustHashed is returned when attempting to delete a hashed known_hosts entry (listed read-only per P1-00 §8 Q14).
	ErrTrustHashed = errors.New("hashed known_hosts entry cannot be deleted")

	// ErrInvalidTarget is returned by Planner when Target fails validation (HTTP 400).
	ErrInvalidTarget = errors.New("invalid connection target")

	// ErrRouteUnavailable is returned by Planner when a Mesh peer is offline or has no reachable path.
	ErrRouteUnavailable = errors.New("mesh peer offline or no route available")
)

// SSHConfigResult captures the effective OpenSSH client directives resolved
// for a host or Target.SSHConfigAlias (for example via `ssh -G` on macOS).
type SSHConfigResult struct {
	Hostname             string   `json:"hostname,omitempty"`
	Port                 int      `json:"port,omitempty"`
	User                 string   `json:"user,omitempty"`
	ProxyCommand         string   `json:"proxyCommand,omitempty"`
	ProxyJump            string   `json:"proxyJump,omitempty"`
	IdentityFiles        []string `json:"identityFiles,omitempty"`
	IdentityAgent        string   `json:"identityAgent,omitempty"`
	SecurityKeyProvider  string   `json:"securityKeyProvider,omitempty"`
	PKCS11Provider       string   `json:"pkcs11Provider,omitempty"`
	GSSAPIAuthentication bool     `json:"gssapiAuthentication,omitempty"`
}

// SSHConfigResolver resolves effective ssh_config directives for Planner.
// Injected into Planner: macOS supplies an `ssh -G` implementation; iOS/MAS pass nil.
type SSHConfigResolver interface {
	Resolve(ctx context.Context, host string, username string) (SSHConfigResult, error)
}

// PlatformCaps declares runtime platform capabilities injected into Planner.
type PlatformCaps struct {
	OpenSSH   bool `json:"openSSH"`
	BypassTUN bool `json:"bypassTUN"`
}

// Planner produces an ordered RoutePlan for Target, resolving BypassOverride
// precedence (Target.BypassOverride -> preferences.perHost[serverId] -> preferences.bypassTUN)
// and optional OpenSSH fallback using injected SSHConfigResolver and PlatformCaps.
// Plan is equivalent to PlanFor(ctx, t, StreamKindPTY) per P1-00 §8 Q1.
type Planner interface {
	Plan(ctx context.Context, t Target) (RoutePlan, error)
	PlanFor(ctx context.Context, t Target, kind StreamKind) (RoutePlan, error)
}

// Dialer dials only EngineSSHCore network candidates from a RoutePlan.
// RouteLocal (empty Engine) and EngineOpenSSH candidates return ErrNotDialable.
type Dialer interface {
	Dial(ctx context.Context, p RoutePlan, lane Lane) (net.Conn, RouteInfo, error)
}

// Lane isolates interactive traffic from bulk transfers.
type Lane string

const (
	LaneInteractive Lane = sshcore.PoolLaneInteractive
	LaneBulk        Lane = sshcore.PoolLaneBulk
)

// TrustResult classifies a server host key against known_hosts stores.
type TrustResult string

const (
	TrustKnown   TrustResult = "known"
	TrustUnknown TrustResult = "unknown"
	TrustChanged TrustResult = "changed"
	TrustRevoked TrustResult = "revoked"
)

// Valid reports whether r is one of known/unknown/changed/revoked.
func (r TrustResult) Valid() bool {
	switch r {
	case TrustKnown, TrustUnknown, TrustChanged, TrustRevoked:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into TrustResult.
func (r *TrustResult) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "trustResult")
	if err != nil {
		return err
	}
	v := TrustResult(s)
	if !v.Valid() {
		return fmt.Errorf("invalid trustResult %q", s)
	}
	*r = v
	return nil
}

// TrustSource identifies which known_hosts file owns a TrustEntry.
// Entries from TrustSourceUser (~/.ssh/known_hosts) are read-only and cannot be reset.
type TrustSource string

const (
	TrustSourceApp  TrustSource = "app"
	TrustSourceUser TrustSource = "user"
)

// Valid reports whether s is "app" or "user".
func (s TrustSource) Valid() bool {
	return s == TrustSourceApp || s == TrustSourceUser
}

// UnmarshalJSON decodes a strict JSON string into TrustSource.
func (s *TrustSource) UnmarshalJSON(data []byte) error {
	raw, err := unmarshalStrictString(data, "trust source")
	if err != nil {
		return err
	}
	v := TrustSource(raw)
	if !v.Valid() {
		return fmt.Errorf("invalid trust source %q", raw)
	}
	*s = v
	return nil
}

// TrustEntry is one host-key record returned by TrustStore.List and GET /v1/conn/trust.
// PublicKey uses OpenSSH authorized_keys text encoding.
type TrustEntry struct {
	Host              string      `json:"host"`
	Port              int         `json:"port"`
	Algorithm         string      `json:"algorithm"`
	FingerprintSHA256 string      `json:"fingerprintSHA256"`
	PublicKey         string      `json:"publicKey"`
	Source            TrustSource `json:"source"`
	AddedAt           time.Time   `json:"addedAt"`
	// Scope names the jump chain / Mesh peer a scoped trust name belongs to (display only).
	Scope string `json:"scope,omitempty"`
	// Hashed entries are listed but cannot be deleted; Host is then "(hashed)".
	Hashed bool `json:"hashed,omitempty"`
}

// TrustStore manages host-key verification and pinning.
// Implementations preserve knownhosts_ops CA, @revoked, and hashed-hostname behavior.
// Accept with replace=false MUST fail with ErrTrustHostChanged when the key changed;
// Reset MUST reject entries owned solely by TrustSourceUser (~/.ssh/known_hosts).
type TrustStore interface {
	Check(host string, port int, key ssh.PublicKey) (TrustResult, error)
	Accept(host string, port int, key ssh.PublicKey, replace bool) error
	Reset(host string, port int) error
	List() ([]TrustEntry, error)
	Path() string
}

// Prompt and PromptAnswer retain sshcore's prompt fields, including base64-encoded
// externalSign challenge (PromptText) and signature (Secret). Prompt always carries SessionID.
type Prompt = sshcore.PromptItem
type PromptAnswer = sshcore.PromptResponse

// PromptBroker mediates interactive host-key, secret, OTP, and externalSign prompts.
// Ask blocks until answered, cancelled (including session close), or timed out
// (default 120s -> ErrPromptTimedOut).
// Subscribe broadcasts to all subscribers with a 64-message buffer per subscriber;
// slow subscribers whose buffer fills are disconnected and must re-subscribe.
// Newly created subscriptions immediately receive all currently pending prompts.
type PromptBroker interface {
	Ask(ctx context.Context, p Prompt) (PromptAnswer, error)
	Subscribe() (<-chan Prompt, func())
	Respond(id string, a PromptAnswer) error
}

// EnvEvent reports host power or network transitions to Lifecycle.
// Sleep pauses keepalives; wake triggers immediate liveness probing.
type EnvEvent string

const (
	EnvWake           EnvEvent = "wake"
	EnvNetworkChanged EnvEvent = "networkChanged"
	EnvSleep          EnvEvent = "sleep"
)

// Valid reports whether e is wake, networkChanged, or sleep.
func (e EnvEvent) Valid() bool {
	switch e {
	case EnvWake, EnvNetworkChanged, EnvSleep:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into EnvEvent.
func (e *EnvEvent) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictString(data, "event")
	if err != nil {
		return err
	}
	v := EnvEvent(s)
	if !v.Valid() {
		return fmt.Errorf("invalid event %q", s)
	}
	*e = v
	return nil
}

// ErrorClass identifies error categories used by Lifecycle for retry decisions.
// Auth and hostIdentity errors are never retried automatically.
type ErrorClass string

const (
	ErrorClassTransient    ErrorClass = "transient"
	ErrorClassAuth         ErrorClass = "auth"
	ErrorClassHostIdentity ErrorClass = "hostIdentity"
)

// ReconnectPolicy encodes the reconnection schedule on the wire in whole seconds.
// Auth and host-identity errors are excluded from retries by Lifecycle classification.
type ReconnectPolicy struct {
	BackoffSeconds     []int `json:"backoffSeconds"`
	StableResetSeconds int   `json:"stableResetSeconds"`
}

// DefaultReconnectPolicy returns the frozen default policy (1,2,4,8,16s; reset after 30s).
func DefaultReconnectPolicy() ReconnectPolicy {
	return ReconnectPolicy{
		BackoffSeconds:     []int{1, 2, 4, 8, 16},
		StableResetSeconds: 30,
	}
}

// BackoffDurations converts BackoffSeconds into Go time.Duration values.
func (p ReconnectPolicy) BackoffDurations() []time.Duration {
	out := make([]time.Duration, len(p.BackoffSeconds))
	for i, s := range p.BackoffSeconds {
		out[i] = time.Duration(s) * time.Second
	}
	return out
}

// StableResetDuration converts StableResetSeconds into a Go time.Duration.
func (p ReconnectPolicy) StableResetDuration() time.Duration {
	return time.Duration(p.StableResetSeconds) * time.Second
}

// Lifecycle exposes reconnection policy, power/network transition hooks, and
// per-session RouteInfo updates (including 10s RTT refreshes).
type Lifecycle interface {
	Policy() ReconnectPolicy
	NotifyEnvironment(ev EnvEvent)
	Routes(sessionID string) (<-chan RouteInfo, func())
}
