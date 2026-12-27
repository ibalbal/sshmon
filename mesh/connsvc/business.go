package connsvc

import (
	"context"
	"crypto/rand"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type accountBinding struct {
	scope string
	gen   uint64
}
type businessRegistry struct {
	mu        sync.Mutex
	account   accountBinding
	providers map[*eventSubscriber]struct{}
	clients   map[string]string
	attempts  map[sshcore.ConnKey]*dialAttempt
}
type dialAttempt struct {
	flight *conn.ProviderFlight
	users  int
}

// AdvanceAccount publishes an account lifecycle event in the same order as
// the host's session writes. The host must run the returned cleanup after
// dropping its state lock, since closing transports can reenter the host.
func (s *Service) AdvanceAccount(userID string) func() {
	scope := strings.TrimSpace(userID)
	if scope == "" {
		scope = "local"
	}
	registry := &s.businesses
	registry.mu.Lock()
	prev := registry.account
	providers := registry.providers
	registry.providers = nil
	registry.account = accountBinding{scope, prev.gen + 1}
	registry.mu.Unlock()
	return func() {
		s.prompts.CancelAccountProviders(s.events.epoch, prev.scope, prev.gen)
		for sub := range providers {
			s.events.disconnect(sub)
		}
		s.pool.DisconnectAccount(prev.scope, prev.gen)
	}
}

// Register under the same lock that publishes account changes. The caller
// policy check in providerKey can race an advance, so bind at registration.
// Track even superseded streams until their HTTP handlers exit.
func (s *Service) registerProvider(key conn.ProviderKey, sub *eventSubscriber, send func(conn.SSEEventType, []byte) bool) (func(), error) {
	registry := &s.businesses
	registry.mu.Lock()
	defer registry.mu.Unlock()
	key.Account, key.Generation = registry.account.scope, registry.account.gen
	stop, err := s.prompts.RegisterProvider(key, send)
	if err != nil {
		return nil, err
	}
	if registry.providers == nil {
		registry.providers = make(map[*eventSubscriber]struct{})
	}
	registry.providers[sub] = struct{}{}
	return func() {
		stop()
		registry.mu.Lock()
		delete(registry.providers, sub)
		registry.mu.Unlock()
	}, nil
}

// requestAccount only reads the published generation. The host hook still
// enforces caller policy, but cannot establish or change account identity.
func (s *Service) requestAccount() (accountBinding, string, error) {
	var node string
	if s.hooks.LocalPTYCaller != nil {
		c, err := s.hooks.LocalPTYCaller()
		if err != nil {
			return accountBinding{}, "", err
		}
		node = strings.TrimSpace(c.NodeID)
	}
	registry := &s.businesses
	registry.mu.Lock()
	current := registry.account
	registry.mu.Unlock()
	caller := current.scope
	if s.hooks.LocalPTYCaller != nil {
		caller += "\x00" + node
	}
	return current, caller, nil
}

// identityContext binds account scope and per-endpoint trust identities.
func (s *Service) identityContext(account accountBinding, target conn.ConnectionTarget) sshcore.IdentityContext {
	return sshcore.IdentityContext{
		AccountScope:      account.scope,
		AccountGeneration: account.gen,
		Trust: func(hop int) sshcore.TrustIdentity {
			var host, scope string
			var port int
			if hop < 0 {
				host, port, scope = conn.TrustName(target)
			} else {
				host, port, scope = conn.TrustNameForHop(target, hop)
			}
			name := conn.CanonicalTrustName(host)
			return sshcore.TrustIdentity{Name: name, Port: port, Scope: scope, Revision: s.trust.Revision(name, port)}
		},
	}
}

// sshBusiness holds declarations and the identity established by the first
// dial. A disconnected transport can be replaced only by Pool.Recover.
type sshBusiness struct {
	owner *sshcore.BusinessOwner
	pool  *sshcore.Pool
	// Public declaration for initial authentication and Pool.Recover.
	// Credentials are pulled per attempt and never stored in this request.
	req             sshcore.ConnectionRequest
	identity        sshcore.IdentityContext
	provider        conn.ProviderKey
	requestID       string
	egressHostKey   string
	egressIsMesh    bool
	egressOverride  proto.BypassOverride
	mu              sync.Mutex
	original        sshcore.AuthIdentity
	recoveryTimeout time.Duration
	recoveryState   func(conn.SessionState, *conn.APIError)
}

func (b *sshBusiness) Close() {
	if b == nil {
		return
	}
	b.owner.Close()
	if b.identity.QuickConnectActionID != "" {
		b.pool.Invalidate(b.owner.Key())
	}
}

func (s *Service) beginSSH(r *http.Request, plan conn.RoutePlan, requestID, actionID string) (*sshBusiness, error) {
	if err := conn.ValidateCredentialRevisions(plan.Target); err != nil {
		return nil, err
	}
	account, _, err := s.requestAccount()
	if err != nil {
		return nil, err
	}
	key := conn.ProviderKey{Epoch: s.events.epoch, Account: account.scope, Generation: account.gen}
	if len(r.Header.Values("AirTTY-Instance")) == 1 {
		key.Instance = strings.TrimSpace(r.Header.Get("AirTTY-Instance"))
	}
	step := plan.Candidates[0]
	req := conn.BuildConnectionRequest(plan, step)
	isMesh := strings.TrimSpace(plan.Target.PeerNodeID) != ""
	hostKey := bypass.CanonicalDirectSSHHostKey(plan.Target.ServerID, plan.Target.Host, plan.Target.Port)
	if !req.EgressMode.Valid() && s.egressPolicy != nil {
		_, dec := s.resolveCurrentBusinessEgress(isMesh, hostKey, plan.Target.BypassOverride)
		req.EgressMode = dec.Mode
		req.AllowPublicDNSFallback = dec.AllowPublicDNSFallback
		req.CanonicalHostKey = dec.CanonicalHostKey
	}
	identity := s.identityContext(account, plan.Target)
	identity.EffectiveEngine = string(step.Engine)
	identity.EffectiveRoutePolicy = string(step.PeerService)
	if req.ServerID == "" {
		if actionID == "" {
			actionID = rand.Text()
		}
		identity.QuickConnectActionID = actionID
		req.ServerID = actionID
	}
	identity.ReuseDomain = s.reuseDomain(key.Instance)
	if identity.ReuseDomain == "" {
		return nil, invalidRequest("unknown client instance")
	}
	if !s.prompts.HasProvider(key) {
		key.Instance = ""
	}
	opts := s.dialOptions(req, "")
	opts.Identity = identity
	owner, err := s.pool.BeginBusiness(req, opts)
	if err != nil {
		return nil, err
	}
	registry := &s.businesses
	registry.mu.Lock()
	current := registry.account
	registry.mu.Unlock()
	if current != account {
		owner.Close()
		return nil, sshcore.ErrScopeInvalidated
	}
	return &sshBusiness{
		owner:          owner,
		pool:           s.pool,
		req:            req,
		identity:       identity,
		provider:       key,
		requestID:      requestID,
		egressHostKey:  bypass.CanonicalDirectSSHHostKey(plan.Target.ServerID, plan.Target.Host, plan.Target.Port),
		egressIsMesh:   strings.TrimSpace(plan.Target.PeerNodeID) != "",
		egressOverride: plan.Target.BypassOverride,
	}, nil
}

func (s *Service) resolveCurrentBusinessEgress(isMesh bool, hostKey string, override proto.BypassOverride) (bypass.EgressPurpose, bypass.DialEgressDecision) {
	if isMesh {
		return bypass.EgressMeshPeer, s.egressPolicy.ResolveDialPolicy(bypass.EgressMeshPeer, "")
	}
	dec := s.egressPolicy.ResolveDialPolicy(bypass.EgressDirectSSH, hostKey)
	return bypass.EgressDirectSSH, bypass.ApplyDirectSSHOverride(dec, s.hooks.Caps.BypassTUN, s.egressPolicy.StrictEgressEnabled(), override)
}

func (s *Service) checkBusinessEgressForDial(b *sshBusiness) error {
	if b == nil || s.egressPolicy == nil {
		return nil
	}
	purpose, expected := s.resolveCurrentBusinessEgress(b.egressIsMesh, b.egressHostKey, b.egressOverride)
	if expected.Mode == bypass.EgressBypassStrict {
		if !s.hooks.Caps.BypassTUN {
			return bypass.RouteUnavailable(purpose, "strict TUN bypass is unsupported on this platform", nil)
		}
		if !b.egressIsMesh && b.req.DialCommand != "" {
			return bypass.RouteUnavailable(bypass.EgressDirectSSH, "ProxyCommand cannot satisfy strict TUN bypass", nil)
		}
	}
	if expected.Mode == b.req.EgressMode && expected.AllowPublicDNSFallback == b.req.AllowPublicDNSFallback {
		return nil
	}
	if b.original.IsZero() {
		b.owner.Close()
		return sshBusinessError(sshcore.ErrScopeInvalidated)
	}
	return sshBusinessError(sshcore.ErrConfigChanged)
}

// validateOpenSSHGrantEgress verifies that the live EgressPolicy still permits the exact
// egress decision bound to grant.plan (and its ControlMaster scopeEpoch). If the policy
// drifted since ticket/master preparation, it fails closed instead of re-planning a
// DirectOS dial inside a Strict master scope.
func (s *Service) validateOpenSSHGrantEgress(plan conn.RoutePlan) error {
	if s.egressPolicy == nil {
		return nil
	}
	isMesh := strings.TrimSpace(plan.Target.PeerNodeID) != ""
	hostKey := bypass.CanonicalDirectSSHHostKey(plan.Target.ServerID, plan.Target.Host, plan.Target.Port)
	purpose, expected := s.resolveCurrentBusinessEgress(isMesh, hostKey, plan.Target.BypassOverride)
	if expected.Mode == bypass.EgressBypassStrict {
		if !s.hooks.Caps.BypassTUN {
			return bypass.RouteUnavailable(purpose, "strict TUN bypass is unsupported on this platform", nil)
		}
		if !isMesh && plan.Target.DialCommand != "" {
			return bypass.RouteUnavailable(bypass.EgressDirectSSH, "ProxyCommand cannot satisfy strict TUN bypass", nil)
		}
	}
	if orig, ok := plan.EgressDecision(); ok {
		if orig.Mode != expected.Mode || orig.AllowPublicDNSFallback != expected.AllowPublicDNSFallback {
			return sshBusinessError(sshcore.ErrScopeInvalidated)
		}
	}
	return nil
}

// Mirror demand for a pool flight only while Authenticate/Recover is running.
// The dial itself and all publication checks stay in sshcore.
func (s *Service) joinAttempt(ctx context.Context, b *sshBusiness) (*conn.ProviderFlight, func()) {
	k := b.owner.Key()
	r := &s.businesses
	r.mu.Lock()
	if r.attempts == nil {
		r.attempts = make(map[sshcore.ConnKey]*dialAttempt)
	}
	a := r.attempts[k]
	if a == nil {
		a = &dialAttempt{flight: s.prompts.NewProviderFlight(rand.Text(), rand.Text())}
		r.attempts[k] = a
	}
	a.users++
	leave := a.flight.Join(b.provider, b.requestID)
	r.mu.Unlock()
	release := sync.OnceFunc(func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		leave()
		a.users--
		if a.users == 0 {
			delete(r.attempts, k)
		}
	})
	stop := context.AfterFunc(ctx, release)
	stopOwner := context.AfterFunc(b.owner.Context(), release)
	return a.flight, func() { stop(); stopOwner(); release() }
}

func (s *Service) dialBusiness(ctx context.Context, b *sshBusiness, sid string) (*sshcore.PooledClient, error) {
	if b == nil || b.owner.Context().Err() != nil {
		return nil, sshBusinessError(sshcore.ErrScopeInvalidated)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for {
		if !b.original.IsZero() {
			select {
			case <-b.owner.Retired():
				return nil, sshBusinessError(sshcore.ErrConfigChanged)
			default:
			}
		}
		flight, leave := s.joinAttempt(ctx, b)

		opts := s.dialOptions(b.req, "")
		opts.Identity, opts.Owner, opts.CredentialSource = b.identity, b.owner, flight
		if sid != "" {
			opts.PromptSessionID = sid
			opts.Broker = flight
			opts.HostKeyCallback = s.trust.HostKeyCallbackForRequest(b.req, flight, sid, true)
		}

		if b.original.IsZero() {
			defer leave()
			if err := s.checkBusinessEgressForDial(b); err != nil {
				return nil, err
			}
			return s.authenticateBusiness(ctx, b, opts)
		}
		if err := s.checkBusinessEgressForDial(b); err != nil {
			leave()
			return nil, err
		}
		dialCtx := ctx
		var cancel context.CancelFunc
		if b.recoveryTimeout > 0 {
			dialCtx, cancel = context.WithTimeout(ctx, b.recoveryTimeout)
		}
		pc, err := s.pool.Recover(dialCtx, b.original, sshcore.TransportChain{}, b.req, opts)
		if cancel != nil {
			cancel()
		}
		leave()
		// A declined prompt, stale revision or failed identity check is terminal.
		// Only an undeliverable challenge waits, without retaining a dial or prompt.
		if b.recoveryState != nil && b.provider.Instance != "" && b.requestID != "" && flight.Undelivered() && errors.Is(err, sshcore.ErrCredentialsRequired) {
			if err := s.waitForProvider(ctx, b); err != nil {
				return nil, sshBusinessError(err)
			}
			continue
		}
		if errors.Is(err, sshcore.ErrAuthFailed) {
			return nil, conn.AuthRequiredReasonError(conn.AuthRequiredCredentialsRequired)
		}
		return pc, sshBusinessError(err)
	}
}

func (s *Service) waitForProvider(ctx context.Context, b *sshBusiness) error {
	api := conn.AuthRequiredReasonError(conn.AuthRequiredCredentialsRequired)
	b.recoveryState(conn.SessionStateReconnecting, &api)
	for {
		ready, changed := s.prompts.ProviderReady(b.provider)
		if ready {
			b.recoveryState(conn.SessionStateConnecting, nil)
			return nil
		}
		if changed == nil {
			return sshcore.ErrPromptCancelled
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return ctx.Err()
		case <-b.owner.Context().Done():
			return sshcore.ErrScopeInvalidated
		case <-b.owner.Retired():
			return sshcore.ErrConfigChanged
		}
	}
}

func (s *Service) authenticateBusiness(ctx context.Context, b *sshBusiness, opts sshcore.DialOptions) (*sshcore.PooledClient, error) {
	pc, err := s.pool.Authenticate(ctx, b.req, opts)
	if err != nil {
		return nil, sshBusinessError(err)
	}
	b.original = pc.Identity()
	return pc, nil
}

func sshBusinessError(err error) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, sshcore.ErrScopeInvalidated):
		return conn.APIError{Code: conn.ErrCodePolicyDenied, Message: "SSH connection invalidated"}
	case errors.Is(err, sshcore.ErrConfigChanged):
		return conn.AuthRequiredReasonError(conn.AuthRequiredConfigChanged)
	case errors.Is(err, sshcore.ErrPromptCancelled), errors.Is(err, context.Canceled):
		return conn.APIError{Code: conn.ErrCodeCancelled, Message: "SSH authentication cancelled"}
	case errors.Is(err, sshcore.ErrCredentialsRequired):
		return conn.AuthRequiredReasonError(conn.AuthRequiredCredentialsRequired)
	case errors.Is(err, sshcore.ErrAuthRequired):
		return conn.AuthRequiredReasonError(conn.AuthRequiredTransportUnavailable)
	}
	return err
}
