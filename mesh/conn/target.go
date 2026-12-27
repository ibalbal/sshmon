package conn

import (
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

// Pure wire enumerations and route observation types have a single definition in proto.
type (
	RouteKind      = proto.RouteKind
	Engine         = proto.Engine
	BypassOverride = proto.BypassOverride
	PeerService    = proto.PeerService
	RouteInfo      = proto.RouteInfo
	RouteStep      = proto.RouteStep
)

// RoutePlan holds the ordered candidate routes resolved by Planner for Target.
// Defined concretely in conn (no generics) to avoid a proto -> conn -> proto import cycle.
type RoutePlan struct {
	Target        ConnectionTarget           `json:"target"`
	Candidates    []RouteStep                `json:"candidates"` // Ordered; Dialer tries sequentially.
	Reason        string                     `json:"reason"`     // Human-readable explanation for UI and logs.
	EngineReasons []EngineReason             `json:"-"`
	jumpAliases   []string                   `json:"-"`
	egress        *bypass.DialEgressDecision `json:"-"`
}

// OpenSSHJumpAliases returns the ssh_config names of resolved jump hops in
// outermost-first order. Explicit target hops have no associated config names.
func (p RoutePlan) OpenSSHJumpAliases() []string { return append([]string(nil), p.jumpAliases...) }

// EgressDecision returns the immutable HARD-P0-5 DialEgressDecision stamped by Planner
// for this RoutePlan, if present.
func (p RoutePlan) EgressDecision() (bypass.DialEgressDecision, bool) {
	if p.egress == nil {
		return bypass.DialEgressDecision{}, false
	}
	return *p.egress, true
}

// WithEgressDecision returns a shallow copy of p carrying dec as its immutable egress decision.
func (p RoutePlan) WithEgressDecision(dec bypass.DialEgressDecision) RoutePlan {
	cp := p
	decCopy := dec
	cp.egress = &decCopy
	return cp
}

// ExternalKey describes a non-exportable hardware-backed SSH public key whose
// optional certificate is requested from the credential source at authentication.
type ExternalKey struct {
	KeyRef    string `json:"keyRef"`
	PublicKey string `json:"publicKey"`
	// CertificateFingerprint is the SHA256 of the full SSH user certificate
	// bound to this key; required when a certificate is bound (P2-11 B.5).
	CertificateFingerprint string `json:"certificateFingerprint,omitempty"`
}

// ConnectionHop describes a single credential-free bastion hop in a jump chain
// (ordered outermost -> innermost). Every hop MUST carry a non-empty unique ID.
type ConnectionHop struct {
	ID string `json:"id"`
	// CredentialRevision is the opaque revision (canonical random UUID) of this
	// hop's effective authorization source and its material (P2-11 B.21 K1).
	// Required on new-authentication and borrow requests.
	CredentialRevision string          `json:"credentialRevision,omitempty"`
	Host               string          `json:"host"`
	Port               int             `json:"port"`
	Username           string          `json:"username"`
	AuthMethod         string          `json:"authMethod"`
	PrivateKeyPath     string          `json:"privateKeyPath,omitempty"`
	IdentityFiles      []string        `json:"identityFiles,omitempty"`
	CertificatePath    string          `json:"certificatePath,omitempty"`
	IdentityAgent      string          `json:"identityAgent,omitempty"`
	ExternalKeys       []ExternalKey   `json:"externalKeys,omitempty"`
	InlineIdentity     *InlineIdentity `json:"inlineIdentity,omitempty"`
}

// ConnectionTarget describes host identity, non-secret authentication references,
// and high-level routing intent without raw credential material.
//
// Mesh targets are identified by PeerNodeID + PeerService: when PeerService is
// "subnet", Host is the remote subnet address; when PeerService is "hostSSH",
// Host may be empty and host-key trust uses sshcore.HostSSHKnownHostAlias(PeerNodeID).
type ConnectionTarget struct {
	ServerID string `json:"serverId"`
	// CredentialRevision is the opaque revision (canonical random UUID) of the
	// target's effective authorization source and its material (P2-11 B.21 K1).
	// Required on new-authentication and borrow requests; elsewhere ignored.
	CredentialRevision string `json:"credentialRevision,omitempty"`
	// Local selects a PTY on this machine; Host must then be empty.
	Local                 bool             `json:"local,omitempty"`
	Host                  string           `json:"host"`
	Port                  int              `json:"port"`
	Username              string           `json:"username"`
	SSHConfigAlias        string           `json:"sshConfigAlias,omitempty"`
	Engine                EnginePreference `json:"engine,omitempty"`
	AuthMethod            string           `json:"authMethod"`
	PrivateKeyPath        string           `json:"privateKeyPath,omitempty"`
	IdentityFiles         []string         `json:"identityFiles,omitempty"`
	CertificatePath       string           `json:"certificatePath,omitempty"`
	IdentityAgent         string           `json:"identityAgent,omitempty"`
	ExternalKeys          []ExternalKey    `json:"externalKeys,omitempty"`
	InlineIdentity        *InlineIdentity  `json:"inlineIdentity,omitempty"`
	TimeoutSeconds        int              `json:"timeoutSeconds"`
	BypassOverride        BypassOverride   `json:"bypassOverride"`
	PeerNodeID            string           `json:"peerNodeId,omitempty"`
	PeerService           PeerService      `json:"peerService,omitempty"`
	JumpChain             []ConnectionHop  `json:"jumpChain,omitempty"`
	PreferredLocale       string           `json:"preferredLocale,omitempty"`
	PersistentSessionMode string           `json:"persistentSessionMode,omitempty"`
	PersistentSessionName string           `json:"persistentSessionName,omitempty"`

	// Only the planner can attach a local command. It travels with the ticket
	// in memory and is never accepted from or returned to API clients.
	DialCommand string `json:"-"`
}

// RetireRequest orders publications of one saved record. The sequence is not
// a credential revision or part of the transport's authentication identity.
type RetireRequest struct {
	ConnectionTarget
	PublishSeq uint64 `json:"publishSeq"`
}
