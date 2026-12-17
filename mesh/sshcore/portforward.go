package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"time"
)

type serverForwards struct {
	serverID         string
	pooled           *PooledClient
	connectedAt      time.Time
	reconnectAttempt int
	release          func()
	recover          func(context.Context) (*PooledClient, error)
	entries          map[string]*activeForward // rule.ID -> activeForward
	watchGen         uint64
	reconnecting     bool
	reconnectErr     error
	ctx              context.Context
	cancel           context.CancelFunc
}

// Route replacement stops admission before releasing the old lease. Existing
// streams still inherit server shutdown and owner invalidation.
func (sf *serverForwards) drain(done func()) {
	for _, af := range sf.entries {
		af.stopAccepting()
	}
	finish := func() {
		for _, af := range sf.entries {
			af.streams.Wait()
		}
		sf.stopAll()
		done()
	}
	for _, af := range sf.entries {
		if af.activeConns.Load() != 0 {
			go finish()
			return
		}
	}
	finish()
}

func (sf *serverForwards) Close() error {
	sf.cancel()
	return nil
}

func (sf *serverForwards) stopAll() {
	sf.cancel()
	for _, af := range sf.entries {
		af.stop()
	}
	if sf.pooled != nil {
		sf.pooled.Release()
	}
	if sf.release != nil {
		sf.release()
	}
}

// The server serializes explicit rule updates. Each route owns its listeners,
// accepted streams, and SSH lease.
type forwardServer struct {
	syncGate chan struct{}
	ctx      context.Context
	cancel   context.CancelFunc
	route    *serverForwards
}

// ForwardManager manages self-healing Local (-L), Remote (-R), Dynamic SOCKS5 (-D),
// and Unix Domain Socket (`localUnix` / `remoteUnix`) tunnels over pooled *ssh.Client connections.
type ForwardManager struct {
	pool            *Pool
	LocalListen     func(network, address string) (net.Listener, error)
	LocalDial       func(ctx context.Context, addr string) (net.Conn, error)
	LocalUnixDial   func(ctx context.Context, socketPath string) (net.Conn, error)
	reconnectPolicy ForwardReconnectPolicy

	mu       sync.Mutex
	servers  map[string]*forwardServer // serverId -> forwardServer
	draining map[*serverForwards]struct{}
}

// NewForwardManager creates a ForwardManager backed by pool and panics if the
// caller omits the required backoff function or positive stable reset duration.
func NewForwardManager(pool *Pool, policy ForwardReconnectPolicy) *ForwardManager {
	if policy.BackoffDelay == nil {
		panic("sshcore: ForwardReconnectPolicy.BackoffDelay is required")
	}
	if policy.StableReset <= 0 {
		panic("sshcore: ForwardReconnectPolicy.StableReset must be positive")
	}
	if policy.Now == nil {
		policy.Now = time.Now
	}
	return &ForwardManager{
		pool:            pool,
		reconnectPolicy: policy,
		servers:         make(map[string]*forwardServer),
		draining:        make(map[*serverForwards]struct{}),
	}
}

// detachRouteLocked transfers ownership to the drain set before releasing
// m.mu. Only an explicit shutdown may cancel accepted streams in this set.
// Run the returned function outside the lock to close listeners and leases.
func (m *ForwardManager) detachRouteLocked(server *forwardServer) func() {
	sf := server.route
	if sf == nil {
		return func() {}
	}
	server.route = nil
	m.draining[sf] = struct{}{}
	return func() {
		sf.drain(func() {
			m.mu.Lock()
			delete(m.draining, sf)
			m.mu.Unlock()
		})
	}
}

func (m *ForwardManager) cancelDrainingLocked(sid string) {
	for sf := range m.draining {
		if sid == "" || sf.serverID == sid {
			sf.cancel()
		}
	}
}

// ownsRoute must be called with m.mu held.
func (m *ForwardManager) ownsRoute(sf *serverForwards) bool {
	server := m.servers[sf.serverID]
	return server != nil && server.route == sf && sf.ctx.Err() == nil
}

// ForwardTransport supplies a lease and its owner for a forward route.
type ForwardTransport struct {
	// Release closes the business after the last stream on the route exits.
	Release func()
	Acquire func(ctx context.Context) (*PooledClient, error)
	// Replaces stops admitting streams to the old target even on failure.
	Replaces bool
	// Recover uses the existing business and original transport identity.
	Recover func(ctx context.Context) (*PooledClient, error)
}

// SyncForwards reconciles the running tunnels for serverID against rules on
// the transport t acquires.
func (m *ForwardManager) SyncForwards(
	ctx context.Context,
	serverID string,
	t ForwardTransport,
	rules []PortForwardRule,
) ([]PortForwardStatus, error) {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return []PortForwardStatus{}, errors.New("serverId is required")
	}
	if t.Acquire == nil {
		return forwardErrorStatuses(rules, ErrAuthRequired), fmt.Errorf("%w: no forward transport", ErrAuthRequired)
	}

	hasEnabled := false
	for _, r := range rules {
		if r.Enabled {
			hasEnabled = true
			break
		}
	}
	if !hasEnabled {
		m.CloseServer(sid)
		return forwardErrorStatuses(rules, nil), nil
	}

	m.mu.Lock()
	server := m.servers[sid]
	if server == nil {
		serverCtx, cancelServer := context.WithCancel(context.Background())
		server = &forwardServer{syncGate: make(chan struct{}, 1), ctx: serverCtx, cancel: cancelServer}
		m.servers[sid] = server
	}
	m.mu.Unlock()

	select {
	case server.syncGate <- struct{}{}:
		defer func() { <-server.syncGate }()
	case <-ctx.Done():
		return forwardErrorStatuses(rules, ctx.Err()), ctx.Err()
	case <-server.ctx.Done():
		return forwardErrorStatuses(rules, ErrNotConnected), ErrNotConnected
	}

	// Stop admission before dialing. Incoming clients must never reach the
	// old target while replacement authentication waits for a provider.
	if t.Replaces {
		m.mu.Lock()
		if m.servers[sid] != server {
			m.mu.Unlock()
			return forwardErrorStatuses(rules, ErrNotConnected), ErrNotConnected
		}
		drain := m.detachRouteLocked(server)
		m.mu.Unlock()
		drain()
	}

	// Closing the server cancels an in-flight authentication.
	acqCtx, cancelAcq := context.WithCancel(ctx)
	stopAcq := context.AfterFunc(server.ctx, cancelAcq)
	acquired, err := t.Acquire(acqCtx)
	stopAcq()
	cancelAcq()
	if err != nil {
		return forwardErrorStatuses(rules, err), err
	}

	m.mu.Lock()
	if m.servers[sid] != server || ctx.Err() != nil {
		m.mu.Unlock()
		acquired.Release()
		err := ctx.Err()
		if err == nil {
			err = ErrNotConnected
		}
		return forwardErrorStatuses(rules, err), err
	}

	sf := server.route
	var drain func()
	// A new business owns its listeners even when it shares a transport.
	if sf == nil || t.Release != nil || (acquired != nil && (sf.pooled == nil || sf.pooled.entry != acquired.entry)) {
		drain = m.detachRouteLocked(server)
		// server.ctx controls pending acquisitions. A retired route outlives it.
		routeCtx, cancelRoute := context.WithCancel(context.Background())
		sf = &serverForwards{
			serverID: sid,
			release:  t.Release,
			entries:  make(map[string]*activeForward),
			ctx:      routeCtx,
			cancel:   cancelRoute,
		}
		if acquired != nil && !acquired.ownsOwner {
			if err := acquired.Register(sf); err != nil {
				m.mu.Unlock()
				cancelRoute()
				acquired.Release()
				drain()
				return forwardErrorStatuses(rules, err), err
			}
		}
		server.route = sf
	}
	sf.recover = t.Recover
	m.mu.Unlock()

	if drain != nil {
		drain()
	}
	dialCtx, cancelDial := context.WithCancel(ctx)
	defer cancelDial()
	stopCancel := context.AfterFunc(sf.ctx, cancelDial)
	defer stopCancel()

	m.mu.Lock()
	if !m.ownsRoute(sf) || dialCtx.Err() != nil {
		m.mu.Unlock()
		acquired.Release()
		err := dialCtx.Err()
		if err == nil {
			err = ErrNotConnected
		}
		return forwardErrorStatuses(rules, err), err
	}
	var replaced *PooledClient
	startWatch := false
	if !sf.pooled.IsAlive() && acquired != nil {
		now := m.now()
		m.resetReconnectAttemptIfStableLocked(sf, now)
		replaced = sf.pooled
		sf.pooled = acquired
		sf.connectedAt = now
		sf.reconnectErr = nil
		sf.watchGen++
		startWatch = true
		acquired = nil
	}
	pooled := sf.pooled
	watchGen := sf.watchGen
	if startWatch {
		defer func() { go m.watchServerConnection(sf, pooled, watchGen) }()
	}
	if !pooled.IsAlive() {
		m.mu.Unlock()
		acquired.Release()
		replaced.Release()
		return forwardErrorStatuses(rules, ErrNotConnected), ErrNotConnected
	}

	desiredByID := make(map[string]PortForwardRule, len(rules))
	for _, r := range rules {
		desiredByID[strings.TrimSpace(r.ID)] = r
	}
	var toStop []*activeForward
	for id, existing := range sf.entries {
		want, exists := desiredByID[id]
		if !exists || !want.Enabled {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
			continue
		}
		norm, err := NormalizeForwardRule(want)
		if err != nil || !ForwardRulesEquivalent(existing.rule, norm) ||
			existing.status().State != ForwardStateActive || (startWatch && isRemoteBoundRule(norm)) {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
		}
	}
	m.mu.Unlock()
	acquired.Release()
	replaced.Release()

	for _, f := range toStop {
		f.stop()
	}

	statuses := make([]PortForwardStatus, 0, len(rules))
	for _, rawRule := range rules {
		rid := strings.TrimSpace(rawRule.ID)
		if !rawRule.Enabled {
			statuses = append(statuses, PortForwardStatus{RuleID: rid, State: ForwardStateStopped})
			continue
		}
		if err := dialCtx.Err(); err != nil {
			return forwardErrorStatuses(rules, err), err
		}

		m.mu.Lock()
		if !m.ownsRoute(sf) {
			m.mu.Unlock()
			return forwardErrorStatuses(rules, ErrNotConnected), ErrNotConnected
		}
		existing := sf.entries[rid]
		m.mu.Unlock()
		norm, ruleErr := NormalizeForwardRule(rawRule)
		if ruleErr == nil && existing != nil && existing.status().State == ForwardStateActive && ForwardRulesEquivalent(existing.rule, norm) {
			statuses = append(statuses, existing.status())
			continue
		}

		var af *activeForward
		if ruleErr == nil {
			af, ruleErr = m.startForward(sf, pooled, norm)
			if errors.Is(ruleErr, ErrScopeInvalidated) {
				return forwardErrorStatuses(rules, ruleErr), ruleErr
			}
		}
		if ruleErr != nil {
			af = newActiveForward(sf.ctx, norm, nil, "")
			af.setState(ForwardStateError, ruleErr.Error())
		}
		m.mu.Lock()
		if !m.ownsRoute(sf) {
			m.mu.Unlock()
			af.stop()
			return forwardErrorStatuses(rules, ErrNotConnected), ErrNotConnected
		}
		if err := dialCtx.Err(); err != nil {
			m.mu.Unlock()
			af.stop()
			return forwardErrorStatuses(rules, err), err
		}
		previous := sf.entries[rid]
		sf.entries[rid] = af
		m.mu.Unlock()
		if ruleErr == nil {
			m.serveForward(sf, af)
		}
		if previous != nil {
			previous.stop()
		}
		statuses = append(statuses, af.status())
	}

	return statuses, nil
}

// DrainServer removes the route before stopping admission. Its lease is
// released by the last stream, just as for an in-engine route replacement.
func (m *ForwardManager) DrainServer(serverID string) {
	sid := strings.TrimSpace(serverID)
	m.mu.Lock()
	server := m.servers[sid]
	if server == nil {
		m.mu.Unlock()
		return
	}
	delete(m.servers, sid)
	drain := m.detachRouteLocked(server)
	m.mu.Unlock()
	server.cancel()
	drain()
}

// CloseServer stops all active port forwards and releases the pooled SSH client for serverID.
func (m *ForwardManager) CloseServer(serverID string) {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return
	}
	m.mu.Lock()
	server := m.servers[sid]
	delete(m.servers, sid)
	m.cancelDrainingLocked(sid)
	m.mu.Unlock()

	if server != nil {
		server.cancel()
		if server.route != nil {
			server.route.stopAll()
		}
	}
}

// CloseAll stops every active port forward across all servers.
func (m *ForwardManager) CloseAll() {
	m.mu.Lock()
	all := m.servers
	m.servers = make(map[string]*forwardServer)
	m.cancelDrainingLocked("")
	m.mu.Unlock()

	for _, server := range all {
		server.cancel()
		if server.route != nil {
			server.route.stopAll()
		}
	}
}
