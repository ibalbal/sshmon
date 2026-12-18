package openssh

import (
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func masterKey(opts Options) (string, string, error) {
	declarationKey := strings.TrimSpace(opts.DeclarationKey)
	if declarationKey == "" {
		var err error
		declarationKey, err = masterDeclarationKey(opts.Target, opts.JumpAliases)
		if err != nil {
			return "", "", err
		}
	}
	if !isHex(declarationKey, 64) {
		return "", "", conn.ErrInvalidTarget
	}
	return opts.ScopeKey + ":" + declarationKey, declarationKey, nil
}

// ForwardDeclarationKey identifies the public declaration, independent of the
// current master generation and any authentication material.
func ForwardDeclarationKey(target conn.ConnectionTarget, jumpAliases []string) (string, error) {
	return masterDeclarationKey(resolveIdentityAgents(target), jumpAliases)
}

func masterDeclarationKey(target conn.ConnectionTarget, jumpAliases []string) (string, error) {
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
