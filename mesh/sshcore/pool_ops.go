package sshcore

import (
	"context"
	"errors"
	"slices"
	"strings"

	"golang.org/x/crypto/ssh"
)

var errPoolClosed = errors.New("SSH connection pool is closed")

func (p *Pool) Authenticate(ctx context.Context, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	return p.acquire(ctx, req, opts, AuthIdentity{}, TransportChain{})
}

func (p *Pool) Recover(ctx context.Context, want AuthIdentity, origin TransportChain, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	if !want.Provable() || want.epoch == nil || want.IsTransit() {
		return nil, ErrAuthRequired
	}
	if strings.TrimSpace(req.ServerID) == "" {
		req.ServerID = want.RecordID()
	}
	return p.acquire(ctx, req, opts, want, origin)
}

func (p *Pool) acquire(ctx context.Context, req ConnectionRequest, opts DialOptions, want AuthIdentity, origin TransportChain) (*PooledClient, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	d, err := DeclareAuth(req, opts.Identity)
	if err != nil {
		return nil, err
	}
	if !want.IsZero() && !d.Equal(want.Declaration()) {
		return nil, ErrAuthRequired
	}
	hops, _ := EffectiveJumpChain(req)
	a := dialPlan{req: req, opts: opts, decl: d, want: want, origin: origin, hops: hops, serverID: strings.TrimSpace(req.ServerID)}
	return p.join(ctx, a)
}

func handshakeSlotKey(req ConnectionRequest) string {
	return canonicalEndpointKey(canonicalHost(req.Host), req.Port, req.Username, "")
}

func (p *Pool) establish(f *dialFlight, a dialPlan) (*poolEntry, []EndpointAuthResult, error) {
	ctx := f.ctx
	attempt := newAuthAttempt(ctx)
	if err := attempt.advance(attemptResolving); err != nil {
		return nil, nil, err
	}
	decl := slices.Clone(a.decl.endpoints)
	d := &chainDial{pool: p, attempt: attempt, opts: a.opts, header: a.decl.header, decl: decl, want: a.want, origin: a.origin, hops: a.hops, flight: f}
	release, err := p.acquireHandshakeSlot(ctx, handshakeSlotKey(a.req))
	if err != nil {
		attempt.release(err)
		return nil, nil, err
	}
	dialed, err := d.dial(ctx, a.req, len(decl)-1, a.hop, a.serverID)
	release()
	if err != nil {
		attempt.release(err)
		return nil, nil, err
	}
	if err := attempt.advance(attemptAuthenticated); err != nil {
		dialed.closeAll()
		return nil, nil, classifyHandshakeError(err)
	}
	identity := newAuthIdentity(d.header, d.decl)
	identity.epoch = f.scope.epoch
	target := newPoolEntry(dialed, identity)
	target.scope = f.scope
	var confirm bool
	err = attempt.commit(func() error {
		p.mu.Lock()
		defer p.mu.Unlock()
		s := f.scope
		if s.flight != f || s.epoch.sealed || s.epoch.generation != f.generation || ctx.Err() != nil {
			return ErrScopeInvalidated
		}
		if !identity.Declaration().Equal(s.epoch.decl) {
			return ErrScopeInvalidated
		}
		if trust := a.opts.Identity.Trust; trust != nil {
			for i, e := range d.decl {
				idx := i
				if e.role == identityRoleTarget {
					idx = -1
				}
				if trust(idx) != e.trust {
					return ErrScopeInvalidated
				}
			}
		}
		if up := dialed.jumpPooled; up != nil && !p.isPublishedLocked(up.entry) {
			return ErrTransportGone
		}
		if !f.demandLocked(identity) {
			return ErrAuthRequired
		}
		s.entries[target.gen] = target
		p.publishEntryLocked(target)
		// Prefix results are collected by the destination flight. Only a
		// committed chain with live new business can confirm a password.
		confirm = a.parent == nil && f.freshLocked()
		return nil
	})
	if err != nil {
		target.closeUnderlying()
		return nil, nil, err
	}
	// Report directly to the source of this dial, outside the pool lock.
	// The initiating waiter may already have left.
	if source, ok := a.opts.CredentialSource.(interface{ Authenticated([]EndpointAuthResult) }); ok && confirm {
		source.Authenticated(d.results)
	}
	p.startEntries([]*poolEntry{target})
	return target, d.results, nil
}

func (p *Pool) startEntries(entries []*poolEntry) {
	p.mu.Lock()
	kaInterval, kaTimeout, kaMaxMissed, seq := p.keepaliveInterval, p.keepaliveTimeout, p.keepaliveMaxMissed, p.probeSeq
	p.mu.Unlock()
	for _, entry := range entries {
		// Evict immediately when the SSH mux closes so IsAlive() and Done() are real-time.
		go func(e *poolEntry, c *ssh.Client) {
			if c != nil {
				_ = c.Wait()
			}
			p.evictEntry(e)
		}(entry, entry.dialed.client)
		go p.keepaliveLoop(entry, kaInterval, kaTimeout, kaMaxMissed, seq)
	}
}
