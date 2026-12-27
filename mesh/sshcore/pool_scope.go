package sshcore

import (
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"slices"
	"strings"
	"sync"
	"weak"

	"sshmon/mesh/proto"
)

var ErrScopeInvalidated = errors.New("SSH connection scope invalidated")

// ConnKey contains no credentials. The declaration encodes account generation,
// ordered endpoints (including role and record), peer and trust policy.
type ConnKey struct {
	declaration                   [32]byte
	domain, engine, route, action string
	bypass                        bool
	bypassOverride                proto.BypassOverride
	egressMode                    proto.EgressMode
	allowPublicDNS                bool
	isolated                      string
}

func connectionKey(d AuthDeclaration, req ConnectionRequest, id IdentityContext) ConnKey {
	engine := id.EffectiveEngine
	if engine == "" {
		engine = identityEngineSSHCore
	}
	k := ConnKey{
		declaration:    sha256.Sum256(d.enc),
		domain:         id.ReuseDomain,
		engine:         engine,
		route:          id.EffectiveRoutePolicy,
		action:         id.QuickConnectActionID,
		bypass:         req.BypassTUN,
		bypassOverride: req.BypassOverride.Effective(),
		egressMode:     req.EgressMode,
		allowPublicDNS: req.AllowPublicDNSFallback,
	}
	// Without immutable revisions there is no basis for cross-request reuse.
	if !d.Reusable() {
		k.isolated = newTemporaryRecordID()
	}
	return k
}

// EgressScopeInfo describes the immutable HARD-P0-5 egress identity bound to one pool scope.
type EgressScopeInfo struct {
	CanonicalHostKey       string
	IsMesh                 bool
	BypassTUN              bool
	BypassOverride         proto.BypassOverride
	EgressMode             proto.EgressMode
	AllowPublicDNSFallback bool
}

func egressScopeInfoFromRequest(req ConnectionRequest) EgressScopeInfo {
	return EgressScopeInfo{
		CanonicalHostKey:       strings.TrimSpace(req.CanonicalHostKey),
		IsMesh:                 strings.TrimSpace(req.PeerNodeID) != "",
		BypassTUN:              req.BypassTUN,
		BypassOverride:         req.BypassOverride.Effective(),
		EgressMode:             req.EgressMode,
		AllowPublicDNSFallback: req.AllowPublicDNSFallback,
	}
}

type scopeEpoch struct {
	pins           sync.WaitGroup
	external       context.Context
	cancelExternal context.CancelFunc
	pool           *byte
	key            ConnKey
	generation     uint64
	sealed         bool
	decl           AuthDeclaration
	trustHost      string
	trustPort      int
	egress         EgressScopeInfo
}
type connectionScope struct {
	epoch     *scopeEpoch
	entries   map[TransportGen]*poolEntry
	owners    map[*BusinessOwner]struct{}
	flight    *dialFlight
	retired   bool
	retiredCh chan struct{}
}

// BusinessOwner is the single-use lifetime of a ticket, session or operation.
// A caller that supplies one to Authenticate owns its Close.
type BusinessOwner struct {
	pool       *Pool
	scope      *connectionScope
	generation uint64
	ctx        context.Context
	cancel     context.CancelFunc
	pins       sync.WaitGroup
	resources  []*registration
}

func (p *Pool) newOwnerLocked(k ConnKey, d AuthDeclaration, host string, port int, egress EgressScopeInfo) *BusinessOwner {
	s := p.scopes[k]
	if s == nil {
		p.generation++
		s = &connectionScope{
			epoch:   &scopeEpoch{pool: p.poolID, decl: d, trustHost: host, trustPort: port, key: k, generation: p.generation, egress: egress},
			entries: make(map[TransportGen]*poolEntry),
			owners:  make(map[*BusinessOwner]struct{}),
		}
		if old := p.dormant[k].Value(); old != nil {
			s.epoch = old
		}
		delete(p.dormant, k)
		p.scopes[k] = s
	}
	ctx, cancel := context.WithCancel(context.Background())
	o := &BusinessOwner{pool: p, scope: s, generation: s.epoch.generation, ctx: ctx, cancel: cancel}
	s.owners[o] = struct{}{}
	return o
}

func (p *Pool) BeginBusiness(req ConnectionRequest, opts DialOptions) (*BusinessOwner, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	d, err := DeclareAuth(req, opts.Identity)
	if err != nil {
		return nil, err
	}
	host, port := poolTrustAddress(req, opts)
	k := connectionKey(d, req, opts.Identity)
	egress := egressScopeInfoFromRequest(req)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil, errPoolClosed
	}
	if s := p.scopes[k]; s != nil && s.retired {
		return nil, ErrScopeInvalidated
	}
	return p.newOwnerLocked(k, d, host, port, egress), nil
}

// ExternalScope keeps a dormant epoch reachable while an external master lives.
// Its lifetime spans attachments and ends on invalidation.
func (o *BusinessOwner) ExternalScope() (context.Context, uint64, error) {
	o.pool.mu.Lock()
	defer o.pool.mu.Unlock()
	if !o.liveLocked() {
		return nil, 0, ErrScopeInvalidated
	}
	e := o.scope.epoch
	if e.external == nil {
		type epochKey struct{}
		e.external, e.cancelExternal = context.WithCancel(context.WithValue(context.Background(), epochKey{}, e))
	}
	return e.external, o.generation, nil
}

func (o *BusinessOwner) Context() context.Context { return o.ctx }
func (o *BusinessOwner) Key() ConnKey             { return o.scope.epoch.key }
func (o *BusinessOwner) liveLocked() bool {
	_, ok := o.scope.owners[o]
	return ok && o.generation == o.scope.epoch.generation && !o.scope.epoch.sealed
}

// Enter admits one startup under the same lock that seals the owner.
// Never hold a pin across the lifetime of a process or an accept loop.
func (o *BusinessOwner) Enter() error { return o.enter(nil) }
func (o *BusinessOwner) enter(e *poolEntry) error {
	o.pool.mu.Lock()
	defer o.pool.mu.Unlock()
	if !o.allowsLocked(e) {
		return ErrScopeInvalidated
	}
	o.pins.Add(1)
	o.scope.epoch.pins.Add(1)
	return nil
}
func (o *BusinessOwner) Exit() {
	o.pins.Done()
	o.scope.epoch.pins.Done()
}
func (o *BusinessOwner) allowsLocked(e *poolEntry) bool {
	return o.liveLocked() && (e == nil || e.scope == o.scope && o.pool.isPublishedLocked(e))
}

// Track consumes r on rejection. The returned function unlinks a finished
// resource without closing it. Registrations have identity even for funcs.
type registration struct{ io.Closer }

func (o *BusinessOwner) Track(r io.Closer) (func(), error) { return o.track(nil, r) }
func (o *BusinessOwner) Register(r io.Closer) error        { _, err := o.Track(r); return err }
func (o *BusinessOwner) track(e *poolEntry, r io.Closer) (func(), error) {
	if r == nil {
		return nil, ErrInvalidRequest
	}
	p := o.pool
	p.mu.Lock()
	if !o.allowsLocked(e) {
		p.mu.Unlock()
		_ = r.Close()
		return nil, ErrScopeInvalidated
	}
	item := &registration{r}
	o.resources = append(o.resources, item)
	p.mu.Unlock()
	return func() {
		p.mu.Lock()
		if i := slices.Index(o.resources, item); i >= 0 {
			o.resources = slices.Delete(o.resources, i, i+1)
		}
		p.mu.Unlock()
	}, nil
}
func (o *BusinessOwner) detachLocked() func() {
	delete(o.scope.owners, o)
	rs := o.resources
	o.resources = nil
	return func() {
		o.pins.Wait()
		for i := len(rs) - 1; i >= 0; i-- {
			_ = rs[i].Close()
		}
	}
}
func (o *BusinessOwner) Close() {
	p := o.pool
	p.mu.Lock()
	if !o.liveLocked() {
		p.mu.Unlock()
		return
	}
	closeAll := o.detachLocked()
	var cancel context.CancelFunc
	if o.scope.retired && len(o.scope.owners) == 0 && o.scope.epoch.cancelExternal != nil {
		o.scope.epoch.sealed = true
		cancel = o.scope.epoch.cancelExternal
	}
	p.pruneLocked(o.scope)
	p.mu.Unlock()
	o.cancel()
	if cancel != nil {
		cancel()
		o.scope.epoch.pins.Wait()
	}
	closeAll()
}

func (p *Pool) pruneLocked(s *connectionScope) {
	if len(s.entries) == 0 && len(s.owners) == 0 && s.flight == nil && p.scopes[s.epoch.key] == s {
		delete(p.scopes, s.epoch.key)
		// A recovery identity can outlive its transport. Keep its generation
		// addressable for invalidation without retaining it or its credentials.
		if !s.epoch.sealed {
			p.dormant[s.epoch.key] = weak.Make(s.epoch)
			if len(p.dormant)%128 == 0 {
				for k, w := range p.dormant {
					if w.Value() == nil {
						delete(p.dormant, k)
					}
				}
			}
		}
	}
}

func (p *Pool) Invalidate(k ConnKey) int {
	return p.invalidate(func(s *scopeEpoch) bool { return s.key == k }, false)
}

// PruneIdleEgress closes idle transports and stops dormant external (OpenSSH) masters
// for scopes whose effective egress policy is affected by a preference update, while
// letting active sessions finish naturally and never blocking new sessions under the
// updated policy (distinct ConnKey).
func (p *Pool) PruneIdleEgress(affected func(EgressScopeInfo) bool) {
	if affected == nil {
		return
	}
	var idle []*poolEntry
	var external []*scopeEpoch
	p.mu.Lock()
	for k, w := range p.dormant {
		if e := w.Value(); e != nil && affected(e.egress) {
			e.sealed = true
			delete(p.dormant, k)
			if e.cancelExternal != nil {
				external = append(external, e)
			}
		}
	}
	for _, s := range p.scopes {
		if !affected(s.epoch.egress) {
			continue
		}
		for _, e := range s.entries {
			e.mu.Lock()
			if e.refCount == 0 {
				p.removeEntryLocked(e)
				idle = append(idle, e)
			}
			e.mu.Unlock()
		}
		if len(s.owners) == 0 && s.epoch.cancelExternal != nil {
			s.epoch.sealed = true
			external = append(external, s.epoch)
		}
		p.pruneLocked(s)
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
func (p *Pool) DisconnectAccount(account string, generation uint64) int {
	return p.invalidate(func(s *scopeEpoch) bool {
		return s.decl.header.accountScope == strings.TrimSpace(account) && s.decl.header.accountGeneration == generation
	}, false)
}
func (p *Pool) invalidate(match func(*scopeEpoch) bool, closePool bool) int {
	p.mu.Lock()
	if closePool {
		p.closed = true
	}
	var cancel []context.CancelFunc
	var pending []func()
	var epochs []*scopeEpoch
	var entries []*poolEntry
	for k, w := range p.dormant {
		e := w.Value()
		if e == nil {
			delete(p.dormant, k)
			continue
		}
		if match(e) {
			epochs = append(epochs, e)
			p.generation++
			e.generation = p.generation
			e.sealed = true
			if e.cancelExternal != nil {
				cancel = append(cancel, e.cancelExternal)
			}
			delete(p.dormant, k)
		}
	}
	for k, s := range p.scopes {
		if !match(s.epoch) {
			continue
		}
		p.generation++
		epochs = append(epochs, s.epoch)
		s.epoch.generation = p.generation
		s.epoch.sealed = true
		if s.epoch.cancelExternal != nil {
			cancel = append(cancel, s.epoch.cancelExternal)
		}
		delete(p.scopes, k)
		if f := s.flight; f != nil {
			cancel = append(cancel, f.cancel)
			s.flight = nil
		}
		for o := range s.owners {
			cancel = append(cancel, o.cancel)
			pending = append(pending, o.detachLocked())
		}
		for _, e := range s.entries {
			p.removeEntryLocked(e)
			entries = append(entries, e)
		}
	}
	p.mu.Unlock()
	for _, fn := range cancel {
		fn()
	}
	for _, epoch := range epochs {
		epoch.pins.Wait()
	}
	for _, e := range entries {
		e.closeUnderlying()
	}
	for _, fn := range pending {
		fn()
	}
	return len(entries)
}
