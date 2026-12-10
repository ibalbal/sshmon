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
	p.mu.Lock()
	var retired []*poolEntry
	for _, entry := range p.entries {
		dialed := entry.dialed
		if dialed != nil && dialed.trustPort == port && strings.EqualFold(strings.Trim(dialed.trustHost, "[]"), host) {
			p.removeEntryLocked(entry)
			retired = append(retired, entry)
		}
	}
	p.mu.Unlock()
	for _, entry := range retired {
		entry.closeUnderlying()
	}
}
