package sshcore

import (
	"slices"
	"strings"
)

type publicationKey struct {
	account    string
	generation uint64
	record     string
}

// Retire stops new business without interrupting active references.
func (p *Pool) Retire(k ConnKey) {
	p.retireMatching(nil, func(e *scopeEpoch) bool { return e.key == k })
}

// RetireRecord applies one published record edit across all reuse domains
// in the current account generation, including downstream users of a jump.
func (p *Pool) RetireRecord(req ConnectionRequest, identity IdentityContext, publishSeq uint64) error {
	id := strings.TrimSpace(req.ServerID)
	if id == "" || publishSeq == 0 {
		return ErrInvalidRequest
	}
	current, err := DeclareAuth(req, identity)
	if err != nil {
		return err
	}
	key := connectionKey(current, req, identity)
	// The same record may also be the final hop in a transit prefix.
	// Its downstream destination's route and engine are independent.
	hops := slices.Clone(current.endpoints)
	hops[len(hops)-1].role = identityRoleTransit
	transit := newAuthDeclaration(current.header, hops)
	publication := publicationKey{account: current.header.accountScope, generation: current.header.accountGeneration, record: id}
	p.retireMatching(func() bool {
		if publishSeq <= p.publications[publication] {
			return false
		}
		if p.publications == nil {
			p.publications = make(map[publicationKey]uint64)
		}
		p.publications[publication] = publishSeq
		return true
	}, func(e *scopeEpoch) bool {
		d := e.decl
		if d.header.accountScope != current.header.accountScope || d.header.accountGeneration != current.header.accountGeneration {
			return false
		}
		for i, ep := range d.endpoints {
			if ep.recordID != id {
				continue
			}
			if ep.role == identityRoleTransit {
				if !newAuthDeclaration(current.header, d.endpoints[:i+1]).Equal(transit) {
					return true
				}
			} else if !d.Equal(current) || e.key.engine != key.engine || e.key.route != key.route || e.key.bypassOverride != key.bypassOverride {
				return true
			}
		}
		return false
	})
	return nil
}

// Match, retire, and detach idle transports in one critical section. Closing a
// transport can release a jump lease and must happen after unlocking.
func (p *Pool) retireMatching(admitLocked func() bool, match func(*scopeEpoch) bool) {
	var idle []*poolEntry
	var external []*scopeEpoch
	p.mu.Lock()
	// Planning can finish out of order. Advance even when no transport
	// exists yet, before examining either dormant or active scopes.
	if admitLocked != nil && !admitLocked() {
		p.mu.Unlock()
		return
	}
	for k, w := range p.dormant {
		if e := w.Value(); e != nil && match(e) {
			e.sealed = true
			delete(p.dormant, k)
			if e.cancelExternal != nil {
				external = append(external, e)
			}
		}
	}
	for _, s := range p.scopes {
		if !match(s.epoch) {
			continue
		}
		if !s.retired && s.retiredCh != nil {
			close(s.retiredCh)
		}
		s.retired = true
		if len(s.owners) == 0 && s.epoch.cancelExternal != nil {
			s.epoch.sealed = true
			external = append(external, s.epoch)
		}
		for _, e := range s.entries {
			e.mu.Lock()
			if e.refCount == 0 {
				p.removeEntryLocked(e)
				idle = append(idle, e)
			}
			e.mu.Unlock()
		}
	}
	p.mu.Unlock()
	for _, e := range external {
		e.cancelExternal()
		e.pins.Wait()
	}
	for _, e := range idle {
		e.closeUnderlying()
	}
}

// Retired wakes recovery waiters without interrupting live transports.
func (o *BusinessOwner) Retired() <-chan struct{} {
	o.pool.mu.Lock()
	defer o.pool.mu.Unlock()
	s := o.scope
	if s.retiredCh == nil {
		s.retiredCh = make(chan struct{})
		if s.retired {
			close(s.retiredCh)
		}
	}
	return s.retiredCh
}
