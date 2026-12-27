package conn

import (
	"strings"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// BuildReconnectRequest uses the same declarations for recovery and new dials.
func BuildReconnectRequest(plan RoutePlan, step RouteStep) sshcore.ConnectionRequest {
	return BuildConnectionRequest(plan, step)
}

// BuildConnectionRequest constructs a declaration-only request. Authentication
// material is pulled by sshcore only for endpoints that actually authenticate.
func BuildConnectionRequest(plan RoutePlan, step RouteStep) sshcore.ConnectionRequest {
	t := plan.Target
	r := sshcore.ConnectionRequest{
		ServerID:           t.ServerID,
		CredentialRevision: t.CredentialRevision,
		Host:               t.Host,
		Port:               t.Port,
		Username:           t.Username,
		SSHConfigAlias:     t.SSHConfigAlias,
		AuthMethod:         t.AuthMethod,

		PrivateKeyPath: t.PrivateKeyPath,
		IdentityFiles:  append([]string(nil), t.IdentityFiles...),

		CertificatePath: t.CertificatePath,

		IdentityAgent:                  t.IdentityAgent,
		ExternalKeys:                   assembleExternalKeys(t.ExternalKeys),
		TimeoutSeconds:                 t.TimeoutSeconds,
		BypassTUN:                      step.BypassTUN,
		BypassOverride:                 t.BypassOverride.Effective(),
		PeerNodeID:                     t.PeerNodeID,
		JumpChain:                      assembleJumpChain(t.JumpChain),
		JumpAliases:                    plan.OpenSSHJumpAliases(),
		PreferredLocale:                t.PreferredLocale,
		PersistentSessionMode:          t.PersistentSessionMode,
		PersistentSessionName:          t.PersistentSessionName,
		DialCommand:                    t.DialCommand,
		ExpectedPublicKey:              inlinePublicKey(t.InlineIdentity),
		RequireInlinePrivateKey:        t.InlineIdentity != nil && t.InlineIdentity.HasPrivateKey(),
		RequireInlineCertificate:       t.InlineIdentity != nil && t.InlineIdentity.HasCertificate,
		ExpectedCertificateFingerprint: inlineCertificateFingerprint(t.InlineIdentity),
	}
	if dec, ok := plan.EgressDecision(); ok {
		r.EgressMode = dec.Mode
		r.AllowPublicDNSFallback = dec.AllowPublicDNSFallback
		r.CanonicalHostKey = dec.CanonicalHostKey
	} else if t.PeerNodeID == "" {
		// Leave EgressMode unset when no Planner decision was stamped so NetDialer
		// consults the single injected EgressPolicy rather than synthesizing best-effort
		// from the legacy step.BypassTUN boolean.
		r.CanonicalHostKey = bypass.CanonicalDirectSSHHostKey(t.ServerID, t.Host, t.Port)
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

func assembleExternalKeys(keys []ExternalKey) []sshcore.ExternalKeySpec {
	if len(keys) == 0 {
		return nil
	}
	out := make([]sshcore.ExternalKeySpec, len(keys))
	for i, k := range keys {
		out[i] = sshcore.ExternalKeySpec{
			KeyRef:    k.KeyRef,
			PublicKey: k.PublicKey,

			CertificateFingerprint: k.CertificateFingerprint,
		}
	}
	return out
}

func assembleJumpChain(hops []ConnectionHop) []sshcore.JumpConfig {
	if len(hops) == 0 {
		return nil
	}
	out := make([]sshcore.JumpConfig, len(hops))
	for i, hop := range hops {
		out[i] = sshcore.JumpConfig{
			ID:                 hop.ID,
			CredentialRevision: hop.CredentialRevision,
			Host:               hop.Host,
			Port:               hop.Port,
			Username:           hop.Username,
			AuthMethod:         hop.AuthMethod,

			PrivateKeyPath: hop.PrivateKeyPath,
			IdentityFiles:  append([]string(nil), hop.IdentityFiles...),

			CertificatePath: hop.CertificatePath,

			IdentityAgent:                  hop.IdentityAgent,
			ExternalKeys:                   assembleExternalKeys(hop.ExternalKeys),
			ExpectedPublicKey:              inlinePublicKey(hop.InlineIdentity),
			RequireInlinePrivateKey:        hop.InlineIdentity != nil && hop.InlineIdentity.HasPrivateKey(),
			RequireInlineCertificate:       hop.InlineIdentity != nil && hop.InlineIdentity.HasCertificate,
			ExpectedCertificateFingerprint: inlineCertificateFingerprint(hop.InlineIdentity),
		}
	}
	return out
}

func inlinePublicKey(id *InlineIdentity) string {
	if id == nil {
		return ""
	}
	return strings.TrimSpace(id.PublicKey)
}

func inlineCertificateFingerprint(id *InlineIdentity) string {
	if id == nil || !id.HasCertificate {
		return ""
	}
	return strings.TrimSpace(id.CertificateFingerprint)
}
