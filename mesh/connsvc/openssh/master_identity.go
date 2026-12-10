package openssh

import (
	"path/filepath"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func (m *MasterManager) controlPath(opts Options) string {
	return filepath.Join(m.dir, masterFingerprint(opts.Target, opts.JumpAliases)[:controlHashBytes])
}

// ForwardIdentity uses the same resolved host credentials as a ControlPath.
func ForwardIdentity(target conn.Target, jumpAliases []string) string {
	return masterFingerprint(resolveIdentityAgents(target), jumpAliases)
}

func masterFingerprint(target conn.Target, jumpAliases []string) string {
	req := target.ToConnectionRequest(conn.RouteStep{PeerService: target.PeerService})
	req.JumpAliases = jumpAliases
	return sshcore.ConnectionFingerprint(req)
}

type trustEndpoint struct {
	host string
	port int
}

func canonicalTrustEndpoint(host string, port int) trustEndpoint {
	return trustEndpoint{host: strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]")), port: port}
}

func targetTrustEndpoints(target conn.Target) map[trustEndpoint]struct{} {
	host, port, _ := conn.TrustName(target)
	names := map[trustEndpoint]struct{}{canonicalTrustEndpoint(host, port): {}}
	for i := range target.JumpChain {
		host, port, _ := conn.TrustNameForHop(target, i)
		names[canonicalTrustEndpoint(host, port)] = struct{}{}
	}
	return names
}
