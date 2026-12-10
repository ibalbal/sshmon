package conn

import (
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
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
	Target        Target         `json:"target"`
	Candidates    []RouteStep    `json:"candidates"` // Ordered; Dialer tries sequentially.
	Reason        string         `json:"reason"`     // Human-readable explanation for UI and logs.
	EngineReasons []EngineReason `json:"-"`
	jumpAliases   []string       `json:"-"`
}

// OpenSSHJumpAliases returns the ssh_config names of resolved jump hops in
// outermost-first order. Explicit target hops have no associated config names.
func (p RoutePlan) OpenSSHJumpAliases() []string { return append([]string(nil), p.jumpAliases...) }

// ConnectionRequest resolves a candidate to its dial parameters and SSH config aliases.
func (p RoutePlan) ConnectionRequest(step RouteStep) sshcore.ConnectionRequest {
	r := p.Target.ToConnectionRequest(step)
	r.JumpAliases = p.OpenSSHJumpAliases()
	return r
}

// Target describes host identity, authentication, and high-level routing intent
// without transport implementation details.
//
// Single-hop Jump has been removed; callers normalize legacy single-hop configs
// into JumpChain (ordered outermost -> innermost).
// Mesh targets are identified by PeerNodeID + PeerService: when PeerService is
// "subnet", Host is the remote subnet address; when PeerService is "hostSSH",
// Host may be empty and host-key trust uses sshcore.HostSSHKnownHostAlias(PeerNodeID).
type Target struct {
	ServerID string `json:"serverId"`
	// Local selects a PTY on this machine; Host must then be empty.
	Local                 bool                      `json:"local,omitempty"`
	Host                  string                    `json:"host"`
	Port                  int                       `json:"port"`
	Username              string                    `json:"username"`
	SSHConfigAlias        string                    `json:"sshConfigAlias,omitempty"`
	Engine                EnginePreference          `json:"engine,omitempty"`
	AuthMethod            string                    `json:"authMethod"`
	Password              string                    `json:"password,omitempty"`
	PrivateKeyPath        string                    `json:"privateKeyPath,omitempty"`
	IdentityFiles         []string                  `json:"identityFiles,omitempty"`
	PrivateKeyPEM         string                    `json:"privateKeyPEM,omitempty"`
	Passphrase            string                    `json:"passphrase,omitempty"`
	CertificatePath       string                    `json:"certificatePath,omitempty"`
	CertificatePEM        string                    `json:"certificatePEM,omitempty"`
	IdentityAgent         string                    `json:"identityAgent,omitempty"`
	ExternalKeys          []sshcore.ExternalKeySpec `json:"externalKeys,omitempty"`
	TimeoutSeconds        int                       `json:"timeoutSeconds"`
	BypassOverride        BypassOverride            `json:"bypassOverride"`
	PeerNodeID            string                    `json:"peerNodeId,omitempty"`
	PeerService           PeerService               `json:"peerService,omitempty"`
	JumpChain             []sshcore.JumpConfig      `json:"jumpChain,omitempty"`
	PreferredLocale       string                    `json:"preferredLocale,omitempty"`
	PersistentSessionMode string                    `json:"persistentSessionMode,omitempty"`
	PersistentSessionName string                    `json:"persistentSessionName,omitempty"`

	// Only the planner can attach a local command. It travels with the ticket
	// in memory and is never accepted from or returned to API clients.
	DialCommand string `json:"-"`
}

// ToConnectionRequest is the sole migration adapter to the legacy SSH core.
// The resolved RouteStep supplies BypassTUN (never raw Target.BypassOverride)
// and PeerService -> PeerRoute mapping.
// The connection service supplies host trust through its TrustStore.
func (t Target) ToConnectionRequest(step RouteStep) sshcore.ConnectionRequest {
	r := sshcore.ConnectionRequest{
		ServerID:              t.ServerID,
		Host:                  t.Host,
		Port:                  t.Port,
		Username:              t.Username,
		SSHConfigAlias:        t.SSHConfigAlias,
		AuthMethod:            t.AuthMethod,
		Password:              t.Password,
		PrivateKeyPath:        t.PrivateKeyPath,
		IdentityFiles:         t.IdentityFiles,
		PrivateKeyPEM:         t.PrivateKeyPEM,
		Passphrase:            t.Passphrase,
		CertificatePath:       t.CertificatePath,
		CertificatePEM:        t.CertificatePEM,
		IdentityAgent:         t.IdentityAgent,
		ExternalKeys:          t.ExternalKeys,
		TimeoutSeconds:        t.TimeoutSeconds,
		BypassTUN:             step.BypassTUN,
		PeerNodeID:            t.PeerNodeID,
		JumpChain:             t.JumpChain,
		PreferredLocale:       t.PreferredLocale,
		PersistentSessionMode: t.PersistentSessionMode,
		PersistentSessionName: t.PersistentSessionName,
		DialCommand:           t.DialCommand,
	}
	switch step.PeerService {
	case proto.PeerServiceHostSSH:
		r.PeerRoute = sshcore.PeerRouteHostSSH
	case proto.PeerServiceSubnet:
		r.PeerRoute = sshcore.PeerRouteSubnetTCP
	default:
		if step.Kind == proto.RouteMeshDirect || step.Kind == proto.RouteMeshRelay {
			if t.PeerService == proto.PeerServiceHostSSH {
				r.PeerRoute = sshcore.PeerRouteHostSSH
			} else {
				r.PeerRoute = sshcore.PeerRouteSubnetTCP
			}
		}
	}
	return r
}
