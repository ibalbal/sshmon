package sshcore

import (
	"context"
	"slices"
	"strings"
)

// reuseOriginHop leases hop idx of a lost chain by its generation when that
// transport is still live and is exactly want's prefix (Recover, K8-5/K8-7).
func (p *Pool) reuseOriginHop(ctx context.Context, want AuthIdentity, origin TransportChain, idx int) *PooledClient {
	prefix, ok := want.prefix(idx)
	if !ok || idx >= len(origin.Hops) {
		return nil
	}
	pc, err := p.leaseGeneration(ctx, origin.Hops[idx], PooledClientMeta{})
	if err != nil {
		return nil
	}
	if !pc.Identity().Equal(prefix) {
		pc.Release()
		return nil
	}

	return pc
}

// A transit prefix must have used the declared certificate, not just the
// same underlying key. No private input is consulted for a live transport.
func transitCertificatesAgree(endpoints []endpointIdentity) bool {
	for _, e := range endpoints {
		if e.agentServed && e.expectedKeyFP == "" && e.certFP == "" && len(e.fileCerts) == 0 {
			return false
		}
		matched := false
		for _, f := range e.factors {
			if f.method != "publickey" {
				continue
			}
			if e.expectedKeyFP != "" && f.keyFP != e.expectedKeyFP {
				return false
			}
			if e.certFP != "" && e.certFP != f.certFP {
				return false
			}
			if e.certPath != "" && !slices.Contains(e.fileCerts, f.certFP) {
				return false
			}
			bound := e.certFP != "" || slices.Contains(e.fileCerts, f.certFP)
			for _, k := range e.externalKeys {
				ref, rest, _ := strings.Cut(k, "\x00")
				key, fp, _ := strings.Cut(rest, "\x00")
				if f.keyRef == ref && key == f.keyFP {
					if fp != f.certFP {
						return false
					}
					bound = true
				}
			}
			if f.certFP != "" && !bound {
				return false
			}
			matched = true
		}
		if (e.requireCert || e.certFP != "" || e.certPath != "" || e.expectedKeyFP != "") && !matched {
			return false
		}
	}
	return true
}
