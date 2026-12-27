package sshcore

import (
	"context"
	"log"
	"time"
)

type dialPlan struct {
	req      ConnectionRequest
	opts     DialOptions
	decl     AuthDeclaration
	want     AuthIdentity
	origin   TransportChain
	hops     []JumpConfig
	serverID string
	hop      *int
	parent   *dialFlight
}

type participant struct {
	ctx    context.Context
	owner  *BusinessOwner
	want   AuthIdentity
	parent *dialFlight
}

type dialFlight struct {
	scope        *connectionScope
	generation   uint64
	ctx          context.Context
	cancel       context.CancelFunc
	participants map[*participant]struct{}
	done         chan struct{}
	entry        *poolEntry // one publication reference until all participants leave
	outcome      []EndpointAuthResult
	err          error
}

// A recovery-only flight can narrow candidates. Once new business joins,
// allow normal negotiation and prove each recovery separately at commit.
func (p *Pool) hasFreshDemand(f *dialFlight) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return f.freshLocked()
}
func (f *dialFlight) freshLocked() bool {
	for w := range f.participants {
		if w.ctx.Err() != nil || !w.owner.liveLocked() {
			continue
		}
		if w.parent != nil {
			if w.parent.freshLocked() {
				return true
			}
		} else if w.want.IsZero() {
			return true
		}
	}
	return false
}

// Prefix demand is inherited from the downstream flight, not its initiator.
// Called only with the pool lock held. Each edge strictly reduces hop count.
func (f *dialFlight) demandLocked(id AuthIdentity) bool {
	if f.scope.flight != f || f.ctx.Err() != nil {
		return false
	}
	for w := range f.participants {
		if w.ctx.Err() != nil || !w.owner.liveLocked() {
			continue
		}
		if w.parent != nil && !w.parent.demandLocked(AuthIdentity{}) {
			continue
		}
		if id.IsZero() || w.want.IsZero() || w.want.Equal(id) {
			return true
		}
	}
	return false
}

func (p *Pool) join(ctx context.Context, a dialPlan) (pc *PooledClient, err error) {
	if err = ctx.Err(); err != nil {
		return nil, err
	}
	k := connectionKey(a.decl, a.req, a.opts.Identity)
	host, port := poolTrustAddress(a.req, a.opts)
	o := a.opts.Owner
	own := o == nil
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, errPoolClosed
	}
	if a.parent != nil && !a.parent.demandLocked(AuthIdentity{}) {
		p.mu.Unlock()
		return nil, ErrScopeInvalidated
	}
	if epoch := a.want.epoch; epoch != nil {
		k.isolated = epoch.key.isolated
		if epoch.sealed || epoch.key != k || epoch.pool != p.poolID {
			p.mu.Unlock()
			return nil, ErrScopeInvalidated
		}
	}
	if o != nil {
		if o.pool != p || !o.liveLocked() || (o.scope.retired && a.want.IsZero()) {
			p.mu.Unlock()
			return nil, ErrScopeInvalidated
		}
		k.isolated = o.Key().isolated
		if k != o.Key() {
			p.mu.Unlock()
			return nil, ErrScopeInvalidated
		}
	} else {
		if s := p.scopes[k]; s != nil && s.retired && a.want.IsZero() {
			p.mu.Unlock()
			return nil, ErrScopeInvalidated
		}
		o = p.newOwnerLocked(k, a.decl, host, port, egressScopeInfoFromRequest(a.req))
		defer func() {
			if pc == nil {
				o.Close()
			}
		}()
	}
	s := o.scope
	meta := pooledClientMetaFromRequest(a.req)
	for _, e := range s.entries {
		if !a.want.IsZero() && !e.identity.Equal(a.want) {
			continue
		}
		if a.hop != nil && a.want.IsZero() && (!e.identity.Provable() || !transitCertificatesAgree(e.identity.endpoints)) {
			continue
		}
		if _, refErr := p.refGenLocked(e.gen); refErr != nil {
			continue
		}
		p.mu.Unlock()
		if _, err = p.verifyLive(ctx, e); err != nil {
			p.releaseEntry(e)
			if err == ErrTransportGone {
				a.opts.Owner = o
				retry, retryErr := p.join(ctx, a)
				if retry != nil {
					retry.ownsOwner = own
				}
				return retry, retryErr
			}
			return nil, err
		}
		p.mu.Lock()
		ok := o.liveLocked() && p.isPublishedLocked(e) && ctx.Err() == nil
		p.mu.Unlock()
		if !ok {
			p.releaseEntry(e)
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			return nil, ErrScopeInvalidated
		}
		return &PooledClient{pool: p, entry: e, owner: o, ownsOwner: own, meta: meta}, nil
	}

	return p.waitFlight(ctx, a, o, own, meta)
}

// waitFlight enters with p.mu held, registers demand before launching the
// worker, then gives each waiter its own reference to the committed result.
func (p *Pool) waitFlight(ctx context.Context, a dialPlan, o *BusinessOwner, own bool, meta PooledClientMeta) (pc *PooledClient, err error) {
	s := o.scope
	w := &participant{ctx: ctx, owner: o, want: a.want, parent: a.parent}
	f := s.flight
	var abandon context.CancelFunc
	if f != nil && !f.demandLocked(AuthIdentity{}) {
		abandon = f.cancel
		f = nil
	}
	leader := f == nil
	if leader {
		budget := normalizeTimeout(a.req.TimeoutSeconds)
		if a.opts.Broker != nil {
			budget = 3 * time.Minute
		}
		if a.parent != nil {
			if deadline, ok := a.parent.ctx.Deadline(); ok {
				budget = time.Until(deadline)
			}
		}
		flightCtx, cancel := context.WithTimeout(context.Background(), budget)
		f = &dialFlight{scope: s, generation: o.generation, ctx: flightCtx, cancel: cancel, participants: make(map[*participant]struct{}), done: make(chan struct{})}
		s.flight = f
	}
	f.participants[w] = struct{}{}
	participants := len(f.participants)
	p.mu.Unlock()
	// Observe coalescing at admission, before a prompt can settle the flight.
	// No host, account, session identifier or credential enters the daemon log.
	if !leader {
		log.Printf("sshcore: shared dial participants=%d", participants)
	}
	if abandon != nil {
		abandon()
	}
	if leader {
		go p.runFlight(f, a)
	}
	select {
	case <-ctx.Done():
	case <-o.ctx.Done():
	case <-f.ctx.Done():
	case <-f.done:
	}
	p.mu.Lock()
	delete(f.participants, w)
	last := len(f.participants) == 0
	if last && s.flight == f {
		s.flight = nil
	}
	switch {
	case !o.liveLocked():
		err = ErrScopeInvalidated
	case ctx.Err() != nil:
		err = ctx.Err()
	case f.err != nil:
		err = f.err
	case f.entry == nil:
		err = f.ctx.Err()
		if err == nil {
			err = ErrScopeInvalidated
		}
	case !w.want.IsZero() && !w.want.Equal(f.entry.identity):
		err = ErrAuthRequired
	default:
		var e *poolEntry
		e, err = p.refGenLocked(f.entry.gen)
		if err == nil {
			pc = &PooledClient{pool: p, entry: e, owner: o, ownsOwner: own, meta: meta, fresh: leader}
			// A shared transit flight must only pass its prompt IDs up
			// the chain that supplied them. A borrowed hop has no results.
			// Provider confirmation runs once at the destination commit.
			if (a.parent == nil && w.want.IsZero()) || (a.parent != nil && leader && a.parent.freshLocked()) {
				pc.auth, f.outcome = f.outcome, nil
			}
		}
	}
	entry := f.entry
	p.mu.Unlock()
	if last {
		f.cancel()
		if entry != nil {
			p.releaseEntry(entry)
		}
	}
	if pc != nil && a.opts.OnAuthDone != nil {
		a.opts.OnAuthDone()
	}
	return pc, err
}

func (p *Pool) runFlight(f *dialFlight, a dialPlan) {
	e, out, err := p.establish(f, a)
	p.mu.Lock()
	f.entry, f.outcome, f.err = e, out, err
	if f.scope.flight == f {
		f.scope.flight = nil
	}
	abandoned := len(f.participants) == 0
	close(f.done)
	p.pruneLocked(f.scope)
	p.mu.Unlock()
	f.cancel()
	if abandoned && e != nil {
		p.releaseEntry(e)
	}
}
