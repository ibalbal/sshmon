package sshcore

import "strings"

func poolTrustAddress(req ConnectionRequest, opts DialOptions) (string, int) {
	if opts.TrustAddress != nil {
		return opts.TrustAddress(req)
	}
	_, host, port := resolveTargetHostKeyIdentity(req)
	return host, port
}

// DisconnectTrust invalidates shared transports that verified the reset pin.
// It matches the canonical address independently of aliases and credentials.
func (p *Pool) DisconnectTrust(host string, port int) {
	host = strings.Trim(host, "[]")
	matches := func(h string, n int) bool { return n == port && strings.EqualFold(strings.Trim(h, "[]"), host) }
	p.invalidate(func(s *scopeEpoch) bool {
		if matches(s.trustHost, s.trustPort) {
			return true
		}
		for _, e := range s.decl.endpoints {
			if matches(e.trust.Name, e.trust.Port) || matches(e.host, e.port) {
				return true
			}
		}
		return false
	}, false)
}
