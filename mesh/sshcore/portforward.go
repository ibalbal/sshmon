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

func isRemoteBoundRule(rule PortForwardRule) bool {
	return rule.Kind == ForwardKindRemote || rule.Kind == ForwardKindRemoteUnix
}

type serverForwards struct {
	serverID         string
	fingerprint      string
	pooled           *PooledClient
	connectedAt      time.Time
	reconnectAttempt int
	connReq          *ConnectionRequest
	dialOpts         DialOptions
	entries          map[string]*activeForward // rule.ID -> activeForward
	watchGen         uint64
	reconnecting     bool
	reconnectErr     error
	ctx              context.Context
	cancel           context.CancelFunc
}

func (sf *serverForwards) stopAll() {
	sf.cancel()
	for _, af := range sf.entries {
		af.stop()
	}
	if sf.pooled != nil {
		sf.pooled.Release()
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

	mu      sync.Mutex
	servers map[string]*forwardServer // serverId -> forwardServer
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
	}
}

// NormalizeForwardRule validates a rule and applies the shared forwarding defaults.
func NormalizeForwardRule(rule PortForwardRule) (PortForwardRule, error) {
	r := rule
	r.ID = strings.TrimSpace(r.ID)
	r.Label = strings.TrimSpace(r.Label)
	r.Kind = strings.TrimSpace(r.Kind)
	r.BindHost = strings.TrimSpace(r.BindHost)
	r.TargetHost = strings.TrimSpace(r.TargetHost)
	r.BindSocketPath = strings.TrimSpace(r.BindSocketPath)
	r.TargetSocketPath = strings.TrimSpace(r.TargetSocketPath)

	if r.ID == "" {
		return r, errors.New("port forward rule id is required")
	}

	// Auto-promote local/remote rules when BindSocketPath is specified.
	if r.Kind == ForwardKindLocal && r.BindSocketPath != "" {
		r.Kind = ForwardKindLocalUnix
	}
	if r.Kind == ForwardKindRemote && r.BindSocketPath != "" {
		r.Kind = ForwardKindRemoteUnix
	}

	switch r.Kind {
	case ForwardKindLocal, ForwardKindRemote:
		if r.BindHost == "" {
			r.BindHost = "127.0.0.1"
		}
		if r.BindPort < 0 || r.BindPort > 65535 {
			return r, fmt.Errorf("invalid bindPort %d", r.BindPort)
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, fmt.Errorf("invalid targetPort %d", r.TargetPort)
			}
		}

	case ForwardKindLocalUnix:
		if r.BindSocketPath == "" || strings.ContainsAny(r.BindSocketPath, "\x00\r\n") {
			return r, errors.New("localUnix rule requires a valid bindSocketPath")
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, errors.New("localUnix rule requires targetSocketPath or targetHost:targetPort")
			}
		}

	case ForwardKindRemoteUnix:
		if r.BindSocketPath == "" || strings.ContainsAny(r.BindSocketPath, "\x00\r\n") {
			return r, errors.New("remoteUnix rule requires a valid bindSocketPath")
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, errors.New("remoteUnix rule requires targetSocketPath or targetHost:targetPort")
			}
		}

	case ForwardKindDynamicSOCKS5:
		if r.BindHost == "" {
			r.BindHost = "127.0.0.1"
		}
		if r.BindPort < 0 || r.BindPort > 65535 {
			return r, fmt.Errorf("invalid bindPort %d", r.BindPort)
		}

	default:
		return r, fmt.Errorf("unsupported port forward kind %q", r.Kind)
	}
	return r, nil
}

// ForwardRulesEquivalent compares the listener and destination of normalized rules.
func ForwardRulesEquivalent(a, b PortForwardRule) bool {
	return a.ID == b.ID &&
		a.Kind == b.Kind &&
		a.BindHost == b.BindHost &&
		a.BindPort == b.BindPort &&
		a.TargetHost == b.TargetHost &&
		a.TargetPort == b.TargetPort &&
		a.BindSocketPath == b.BindSocketPath &&
		a.TargetSocketPath == b.TargetSocketPath
}

func cloneConnectionRequestWithServerID(req *ConnectionRequest, sid string) *ConnectionRequest {
	if req == nil {
		return nil
	}
	cp := *req
	cp.ServerID = sid
	if len(req.IdentityFiles) > 0 {
		cp.IdentityFiles = append([]string(nil), req.IdentityFiles...)
	}
	if len(req.ExternalKeys) > 0 {
		cp.ExternalKeys = append([]ExternalKeySpec(nil), req.ExternalKeys...)
	}
	if req.Jump != nil {
		j := *req.Jump
		cp.Jump = &j
	}
	if len(req.JumpChain) > 0 {
		cp.JumpChain = append([]JumpConfig(nil), req.JumpChain...)
	}
	return &cp
}

func (m *ForwardManager) acquireClient(
	ctx context.Context,
	sid string,
	req *ConnectionRequest,
	fingerprint string,
	opts DialOptions,
) (*PooledClient, error) {
	if m.pool == nil {
		return nil, errors.New("SSH connection pool is nil")
	}
	if req != nil {
		return m.pool.Acquire(ctx, *req, opts)
	}
	if pc, ok := m.pool.activeClientWithFingerprint(fingerprint); ok {
		if pc.IsAlive() {
			return pc, nil
		}
		pc.Release()
	}
	return nil, fmt.Errorf("%w: %s", ErrNotConnected, sid)
}

// ownsRoute must be called with m.mu held.
func (m *ForwardManager) ownsRoute(sf *serverForwards) bool {
	server := m.servers[sf.serverID]
	return server != nil && server.route == sf
}

// SyncForwards reconciles the running tunnels for serverID against the desired rules slice.
func (m *ForwardManager) SyncForwards(
	ctx context.Context,
	serverID string,
	req *ConnectionRequest,
	rules []PortForwardRule,
	opts DialOptions,
) ([]PortForwardStatus, error) {
	sid := strings.TrimSpace(serverID)
	if sid == "" && req != nil {
		sid = normalizedServerKey(*req)
	}
	if sid == "" {
		return []PortForwardStatus{}, errors.New("serverId is required")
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

	storedReq := cloneConnectionRequestWithServerID(req, sid)
	var fingerprint string
	var validationErr error
	if storedReq != nil {
		validationErr = validateConnectionRequest(*storedReq)
		if validationErr == nil {
			fingerprint = ConnectionFingerprint(*storedReq)
		}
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

	m.mu.Lock()
	if m.servers[sid] != server || ctx.Err() != nil {
		m.mu.Unlock()
		err := ctx.Err()
		if err == nil {
			err = ErrNotConnected
		}
		return forwardErrorStatuses(rules, err), err
	}

	sf := server.route
	if validationErr != nil {
		server.route = nil
		m.mu.Unlock()
		if sf != nil {
			sf.stopAll()
		}
		return forwardErrorStatuses(rules, validationErr), validationErr
	}

	var retired *serverForwards
	if sf == nil || (storedReq != nil && sf.fingerprint != fingerprint) {
		retired = sf
		routeCtx, cancelRoute := context.WithCancel(server.ctx)
		sf = &serverForwards{
			serverID:    sid,
			fingerprint: fingerprint,
			entries:     make(map[string]*activeForward),
			ctx:         routeCtx,
			cancel:      cancelRoute,
		}
		server.route = sf
	}
	if storedReq != nil {
		sf.connReq = storedReq
		sf.dialOpts = sanitizeBackgroundDialOptions(opts)
	} else if sf.connReq != nil {
		storedReq = sf.connReq
		opts = sf.dialOpts
	}
	fingerprint = sf.fingerprint
	pooled := sf.pooled
	m.mu.Unlock()

	// Replacing a route retires its listeners and streams before any new dial,
	// including when the new endpoint cannot connect.
	if retired != nil {
		retired.stopAll()
	}
	dialCtx, cancelDial := context.WithCancel(ctx)
	defer cancelDial()
	stopCancel := context.AfterFunc(sf.ctx, cancelDial)
	defer stopCancel()

	var acquired *PooledClient
	if !pooled.IsAlive() {
		var err error
		acquired, err = m.acquireClient(dialCtx, sid, storedReq, fingerprint, opts)
		if err != nil {
			return forwardErrorStatuses(rules, err), err
		}
	}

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
		sf.fingerprint = acquired.entry.fingerprint
		sf.reconnectErr = nil
		sf.watchGen++
		startWatch = true
		acquired = nil
	}
	pooled = sf.pooled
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
			af, ruleErr = m.startForward(sf, pooled.Client(), norm)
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
		if previous != nil {
			previous.stop()
		}
		statuses = append(statuses, af.status())
	}

	return statuses, nil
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
	m.mu.Unlock()

	for _, server := range all {
		server.cancel()
		if server.route != nil {
			server.route.stopAll()
		}
	}
}
