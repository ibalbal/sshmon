package openssh

import (
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func masterKey(opts Options) (string, string, error) {
	fp := strings.TrimSpace(opts.Fingerprint)
	if fp == "" {
		var err error
		fp, err = masterFingerprint(opts.Target, opts.JumpAliases)
		if err != nil {
			return "", "", err
		}
	}
	if !isHex(fp, 64) {
		return "", "", conn.ErrInvalidTarget
	}
	return opts.ScopeKey + ":" + fp, fp, nil
}

// ForwardIdentity identifies the public declaration, independent of the
// current master generation and any authentication material.
func ForwardIdentity(target conn.ConnectionTarget, jumpAliases []string) (string, error) {
	return masterFingerprint(resolveIdentityAgents(target), jumpAliases)
}

func masterFingerprint(target conn.ConnectionTarget, jumpAliases []string) (string, error) {
	step := conn.RouteStep{PeerService: target.PeerService}
	plan := conn.RoutePlan{Target: target}
	req := conn.BuildConnectionRequest(plan, step)
	req.JumpAliases = jumpAliases
	return sshcore.OpenSSHMasterKey(req, sshcore.IdentityContext{})
}

type trustEndpoint struct {
	host string
	port int
}

func canonicalTrustEndpoint(host string, port int) trustEndpoint {
	return trustEndpoint{host: strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]")), port: port}
}

func targetTrustEndpoints(target conn.ConnectionTarget) map[trustEndpoint]struct{} {
	host, port, _ := conn.TrustName(target)
	names := map[trustEndpoint]struct{}{canonicalTrustEndpoint(host, port): {}}
	for i := range target.JumpChain {
		host, port, _ := conn.TrustNameForHop(target, i)
		names[canonicalTrustEndpoint(host, port)] = struct{}{}
	}
	return names
}
