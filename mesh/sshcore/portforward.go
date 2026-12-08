package sshcore

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

var defaultForwardBackoffDurations = [...]time.Duration{
	1 * time.Second,
	2 * time.Second,
	4 * time.Second,
	8 * time.Second,
	16 * time.Second,
}

const defaultForwardStableReset = 30 * time.Second

func defaultForwardBackoffDelay(attempt int) time.Duration {
	idx := attempt - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= len(defaultForwardBackoffDurations) {
		idx = len(defaultForwardBackoffDurations) - 1
	}
	return defaultForwardBackoffDurations[idx]
}

// ForwardReconnectPolicy supplies backoff, stable-reset, sleep-pause, and
// wake/networkChanged signaling to ForwardManager (injected from mesh/conn.SessionLifecycle).
type ForwardReconnectPolicy struct {
	// BackoffDelay returns the wait duration for 1-based attempt >= 1.
	// Defaults to frozen 1/2/4/8/16s (and 16s thereafter, no jitter).
	BackoffDelay func(attempt int) time.Duration
	// StableReset resets the backoff attempt counter once a connection stays
	// healthy for at least StableReset (default 30s).
	StableReset time.Duration
	// EnvState returns (sleeping, wakeSeq, envChangedCh). envChangedCh is
	// closed on each sleep/wake/networkChanged transition.
	EnvState func() (sleeping bool, wakeSeq uint64, ch <-chan struct{})
	// Now returns current time (default time.Now).
	Now func() time.Time
}

// ForwardManagerOption configures a ForwardManager created by NewForwardManager.
type ForwardManagerOption func(*ForwardManager)

func normalizeForwardReconnectPolicy(p ForwardReconnectPolicy) ForwardReconnectPolicy {
	if p.BackoffDelay == nil {
		p.BackoffDelay = defaultForwardBackoffDelay
	}
	if p.StableReset <= 0 {
		p.StableReset = defaultForwardStableReset
	}
	if p.Now == nil {
		p.Now = time.Now
	}
	return p
}

// WithForwardReconnectPolicy configures the reconnect policy used by ForwardManager.
// Zero-valued fields fall back to the frozen defaults (1/2/4/8/16s backoff, 30s stable reset, time.Now).
func WithForwardReconnectPolicy(p ForwardReconnectPolicy) ForwardManagerOption {
	return func(m *ForwardManager) {
		m.reconnectPolicy = normalizeForwardReconnectPolicy(p)
	}
}

type activeForward struct {
	mu          sync.Mutex
	rule        PortForwardRule
	listener    net.Listener
	boundAddr   string
	activeConns atomic.Int64
	state       string
	lastErr     string
	ctx         context.Context
	cancel      context.CancelFunc
}

func (f *activeForward) stop() {
	f.cancel()
	f.mu.Lock()
	ln := f.listener
	f.listener = nil
	f.mu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

func (f *activeForward) isStopped() bool {
	return f.ctx.Err() != nil
}

func (f *activeForward) setState(state, errMsg string) {
	f.mu.Lock()
	f.state = state
	f.lastErr = errMsg
	f.mu.Unlock()
}

func (f *activeForward) markActiveIfListening() {
	f.mu.Lock()
	if !f.isStopped() && f.listener != nil {
		f.state = ForwardStateActive
		f.lastErr = ""
	}
	f.mu.Unlock()
}

func (f *activeForward) swapRemoteListener(ln net.Listener, bound string) bool {
	f.mu.Lock()
	if f.isStopped() {
		f.mu.Unlock()
		if ln != nil {
			_ = ln.Close()
		}
		return false
	}
	prev := f.listener
	f.listener = ln
	if bound != "" {
		f.boundAddr = bound
	}
	f.state = ForwardStateActive
	f.lastErr = ""
	f.mu.Unlock()
	if prev != nil && prev != ln {
		_ = prev.Close()
	}
	return true
}

func (f *activeForward) status() PortForwardStatus {
	f.mu.Lock()
	state := f.state
	bound := f.boundAddr
	lastErr := f.lastErr
	f.mu.Unlock()
	return PortForwardStatus{
		RuleID:            f.rule.ID,
		State:             state,
		BoundAddress:      bound,
		ActiveConnections: int(f.activeConns.Load()),
		Error:             lastErr,
	}
}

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

// NewForwardManager creates a ForwardManager backed by pool.
func NewForwardManager(pool *Pool, opts ...ForwardManagerOption) *ForwardManager {
	m := &ForwardManager{
		pool:            pool,
		reconnectPolicy: normalizeForwardReconnectPolicy(ForwardReconnectPolicy{}),
		servers:         make(map[string]*forwardServer),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(m)
		}
	}
	return m
}

func (m *ForwardManager) now() time.Time {
	if m.reconnectPolicy.Now != nil {
		return m.reconnectPolicy.Now()
	}
	return time.Now()
}

func (m *ForwardManager) stableReset() time.Duration {
	if m.reconnectPolicy.StableReset > 0 {
		return m.reconnectPolicy.StableReset
	}
	return defaultForwardStableReset
}

func (m *ForwardManager) backoffDelay(attempt int) time.Duration {
	fn := m.reconnectPolicy.BackoffDelay
	if fn == nil {
		fn = defaultForwardBackoffDelay
	}
	d := fn(attempt)
	if d < 0 {
		return 0
	}
	return d
}

func (m *ForwardManager) envState() (sleeping bool, wakeSeq uint64, ch <-chan struct{}) {
	if m.reconnectPolicy.EnvState == nil {
		return false, 0, nil
	}
	return m.reconnectPolicy.EnvState()
}

// resetReconnectAttemptIfStableLocked resets sf.reconnectAttempt when the prior
// connection stayed healthy for at least StableReset. Caller must hold m.mu.
func (m *ForwardManager) resetReconnectAttemptIfStableLocked(sf *serverForwards, now time.Time) {
	if !sf.connectedAt.IsZero() && now.Sub(sf.connectedAt) >= m.stableReset() {
		sf.reconnectAttempt = 0
	}
}

func sanitizeBackgroundDialOptions(opts DialOptions) DialOptions {
	out := opts
	// A background reconnect has no active UI prompt session.
	out.Broker = nil
	out.PromptSessionID = ""
	return out
}

func normalizeForwardRule(rule PortForwardRule) (PortForwardRule, error) {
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

func rulesEquivalent(a, b PortForwardRule) bool {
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
	if pc, ok := m.pool.activeClientWithFingerprint(sid, fingerprint); ok {
		if pc.IsAlive() {
			return pc, nil
		}
		pc.Release()
	}
	return nil, fmt.Errorf("%w: %s", ErrNotConnected, sid)
}

func forwardErrorStatuses(rules []PortForwardRule, err error) []PortForwardStatus {
	statuses := make([]PortForwardStatus, 0, len(rules))
	for _, rule := range rules {
		status := PortForwardStatus{RuleID: rule.ID, State: ForwardStateStopped}
		if err != nil && rule.Enabled {
			status.State = ForwardStateError
			status.Error = err.Error()
		}
		statuses = append(statuses, status)
	}
	return statuses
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
		norm, err := normalizeForwardRule(want)
		if err != nil || !rulesEquivalent(existing.rule, norm) ||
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
		norm, ruleErr := normalizeForwardRule(rawRule)
		if ruleErr == nil && existing != nil && existing.status().State == ForwardStateActive && rulesEquivalent(existing.rule, norm) {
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

func (m *ForwardManager) watchServerConnection(sf *serverForwards, watched *PooledClient, gen uint64) {
	if watched == nil {
		return
	}
	select {
	case <-sf.ctx.Done():
		return
	case <-watched.Done():
	}

	m.mu.Lock()
	if !m.ownsRoute(sf) || sf.watchGen != gen {
		m.mu.Unlock()
		return
	}
	m.resetReconnectAttemptIfStableLocked(sf, m.now())
	sf.connectedAt = time.Time{}
	// Mark active rules as reconnecting while keeping local TCP/Unix listeners bound!
	hasRules := len(sf.entries) > 0
	for _, af := range sf.entries {
		if af.status().State == ForwardStateActive {
			af.setState(ForwardStateReconnecting, "SSH 连接已断开，正在自动重连…")
		}
	}
	if sf.pooled == watched {
		sf.pooled = nil
	}
	m.mu.Unlock()
	watched.Release()

	if !hasRules {
		return
	}

	_, seenWake, _ := m.envState()
	for {
		woken, ok := m.waitForwardBackoff(sf.ctx, 0, &seenWake)
		if !ok {
			return
		}

		m.mu.Lock()
		if !m.ownsRoute(sf) || sf.watchGen != gen {
			m.mu.Unlock()
			return
		}
		sf.reconnectAttempt++
		attempt := sf.reconnectAttempt
		m.mu.Unlock()

		delay := m.backoffDelay(attempt)
		if !woken {
			if _, ok := m.waitForwardBackoff(sf.ctx, delay, &seenWake); !ok {
				return
			}
		}

		m.mu.Lock()
		stillWatching := m.ownsRoute(sf) && sf.watchGen == gen
		m.mu.Unlock()
		if !stillWatching {
			return
		}

		reconnCtx, cancel := context.WithTimeout(sf.ctx, 15*time.Second)
		_, err := m.ensureLiveClient(reconnCtx, sf)
		cancel()
		if err == nil || isForwardTrustFailure(err) {
			return
		}
	}
}

func (m *ForwardManager) waitForwardBackoff(ctx context.Context, delay time.Duration, seenWake *uint64) (woken bool, ok bool) {
	for rem := delay; ; {
		if ctx.Err() != nil {
			return false, false
		}
		sleeping, wakeSeq, envCh := m.envState()
		if !sleeping && wakeSeq != *seenWake {
			*seenWake = wakeSeq
			return true, true
		}
		if !sleeping && rem <= 0 {
			return false, true
		}
		var timer *time.Timer
		var tc <-chan time.Time
		start := m.now()
		if !sleeping {
			timer = time.NewTimer(rem)
			tc = timer.C
		}
		select {
		case <-ctx.Done():
			stopForwardTimer(timer)
			return false, false
		case <-envCh:
			stopForwardTimer(timer)
			if !sleeping {
				if elapsed := m.now().Sub(start); elapsed > 0 {
					rem -= elapsed
				}
			}
		case <-tc:
			stillSleeping, curWake, _ := m.envState()
			if !stillSleeping {
				if curWake != *seenWake {
					*seenWake = curWake
					return true, true
				}
				return false, true
			}
			rem = 0
		}
	}
}

func stopForwardTimer(t *time.Timer) {
	if t != nil && !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
}

func isForwardTrustFailure(err error) bool {
	return errors.Is(err, ErrHostTrustRejected) ||
		errors.Is(err, ErrHostKeyChanged) ||
		errors.Is(err, ErrHostKeyUnknown) ||
		errors.Is(err, ErrHostKeyRevoked) ||
		errors.Is(err, ErrAuthFailed) ||
		errors.Is(err, ErrPassphraseRequired)
}

func (m *ForwardManager) ensureLiveClient(ctx context.Context, sf *serverForwards) (*ssh.Client, error) {
	m.mu.Lock()
	if !m.ownsRoute(sf) || ctx.Err() != nil {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	if sf.pooled != nil && sf.pooled.IsAlive() {
		c := sf.pooled.Client()
		m.mu.Unlock()
		return c, nil
	}
	if sf.reconnectErr != nil {
		err := sf.reconnectErr
		m.mu.Unlock()
		return nil, err
	}
	if sf.reconnecting {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	sf.reconnecting = true
	connReq := sf.connReq
	dialOpts := sf.dialOpts
	fingerprint := sf.fingerprint
	startedGen := sf.watchGen
	m.mu.Unlock()

	newPooled, err := m.acquireClient(ctx, sf.serverID, connReq, fingerprint, dialOpts)

	m.mu.Lock()
	if !m.ownsRoute(sf) {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ErrNotConnected
	}
	sf.reconnecting = false
	if ctx.Err() != nil {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ctx.Err()
	}
	if sf.pooled.IsAlive() {
		client := sf.pooled.Client()
		m.mu.Unlock()
		newPooled.Release()
		return client, nil
	}
	if sf.watchGen != startedGen {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ErrNotConnected
	}
	if err != nil {
		if isForwardTrustFailure(err) {
			sf.reconnectErr = err
			for _, af := range sf.entries {
				af.setState(ForwardStateError, err.Error())
			}
		}
		m.mu.Unlock()
		return nil, err
	}
	now := m.now()
	m.resetReconnectAttemptIfStableLocked(sf, now)
	previous := sf.pooled
	sf.pooled = newPooled
	sf.connectedAt = now
	sf.watchGen++
	gen := sf.watchGen

	var remoteEntries []*activeForward
	for _, af := range sf.entries {
		if isRemoteBoundRule(af.rule) {
			remoteEntries = append(remoteEntries, af)
		} else {
			af.markActiveIfListening()
		}
	}
	m.mu.Unlock()
	previous.Release()

	client := newPooled.Client()
	for _, af := range remoteEntries {
		if af.isStopped() {
			continue
		}
		ln, bound, rerr := m.openRemoteListener(client, af.rule)
		if rerr != nil {
			af.setState(ForwardStateError, rerr.Error())
			continue
		}
		if af.swapRemoteListener(ln, bound) {
			go m.serveRemoteForward(af, ln)
		}
	}

	go m.watchServerConnection(sf, newPooled, gen)
	return client, nil
}

// ListForwards returns current statuses for serverID (or all servers when serverID is empty).
func (m *ForwardManager) ListForwards(serverID string) []PortForwardStatus {
	sid := strings.TrimSpace(serverID)
	m.mu.Lock()
	defer m.mu.Unlock()

	out := make([]PortForwardStatus, 0)
	if sid != "" {
		if server := m.servers[sid]; server != nil && server.route != nil {
			for _, af := range server.route.entries {
				out = append(out, af.status())
			}
		}
	} else {
		for _, server := range m.servers {
			if server.route != nil {
				for _, af := range server.route.entries {
					out = append(out, af.status())
				}
			}
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].RuleID < out[j].RuleID
	})
	return out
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

func (m *ForwardManager) openRemoteListener(client *ssh.Client, rule PortForwardRule) (net.Listener, string, error) {
	if client == nil {
		return nil, "", ErrNotConnected
	}
	if rule.Kind == ForwardKindRemoteUnix {
		ln, err := ListenStreamLocal(client, rule.BindSocketPath)
		if err != nil {
			return nil, "", err
		}
		return ln, rule.BindSocketPath, nil
	}
	bindAddr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
	ln, err := client.Listen("tcp", bindAddr)
	if err != nil {
		return nil, "", fmt.Errorf("listen remote %s: %w", bindAddr, err)
	}
	bound := bindAddr
	if ln.Addr() != nil && ln.Addr().String() != "" {
		bound = ln.Addr().String()
	}
	return ln, bound, nil
}

func newActiveForward(ctx context.Context, rule PortForwardRule, ln net.Listener, bound string) *activeForward {
	ctx, cancel := context.WithCancel(ctx)
	return &activeForward{
		rule:      rule,
		listener:  ln,
		boundAddr: bound,
		state:     ForwardStateActive,
		ctx:       ctx,
		cancel:    cancel,
	}
}

func (m *ForwardManager) startForward(sf *serverForwards, client *ssh.Client, rule PortForwardRule) (*activeForward, error) {
	if client == nil {
		return nil, ErrNotConnected
	}

	var ln net.Listener
	var bound string
	var err error
	switch rule.Kind {
	case ForwardKindLocal, ForwardKindDynamicSOCKS5:
		listenLocal := net.Listen
		if m.LocalListen != nil {
			listenLocal = m.LocalListen
		}
		addr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
		ln, err = listenLocal("tcp", addr)
		if err == nil {
			bound = ln.Addr().String()
		} else {
			err = fmt.Errorf("listen local %s: %w", addr, err)
		}

	case ForwardKindLocalUnix:
		ln, err = listenLocalUnixSocket(m.LocalListen, rule.BindSocketPath)
		if err == nil {
			bound = ExpandPath(rule.BindSocketPath)
			if ln.Addr() != nil && ln.Addr().String() != "" {
				bound = ln.Addr().String()
			}
		}

	case ForwardKindRemote, ForwardKindRemoteUnix:
		ln, bound, err = m.openRemoteListener(client, rule)
	default:
		return nil, fmt.Errorf("unsupported port forward kind %q", rule.Kind)
	}
	if err != nil {
		return nil, err
	}

	af := newActiveForward(sf.ctx, rule, ln, bound)
	switch rule.Kind {
	case ForwardKindRemote, ForwardKindRemoteUnix:
		go m.serveRemoteForward(af, ln)
	case ForwardKindDynamicSOCKS5:
		go af.serve(ln, func(conn net.Conn) {
			m.handleSOCKS5Conn(sf, af, conn)
		})
	default:
		go m.serveLocalForward(sf, af, ln)
	}
	return af, nil
}

func (m *ForwardManager) dialRemoteTarget(ctx context.Context, sf *serverForwards, rule PortForwardRule) (net.Conn, error) {
	client, err := m.ensureLiveClient(ctx, sf)
	if err != nil {
		return nil, err
	}
	if rule.TargetSocketPath != "" {
		return DialStreamLocal(ctx, client, rule.TargetSocketPath)
	}
	targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
	return client.DialContext(ctx, "tcp", targetAddr)
}

func (m *ForwardManager) dialLocalTarget(ctx context.Context, rule PortForwardRule) (net.Conn, error) {
	if rule.TargetSocketPath != "" {
		sock := ExpandPath(rule.TargetSocketPath)
		if m.LocalUnixDial != nil {
			return m.LocalUnixDial(ctx, sock)
		}
		d := &net.Dialer{Timeout: 10 * time.Second}
		return d.DialContext(ctx, "unix", sock)
	}
	targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
	if m.LocalDial != nil {
		return m.LocalDial(ctx, targetAddr)
	}
	d := &net.Dialer{Timeout: 10 * time.Second}
	return d.DialContext(ctx, "tcp", targetAddr)
}

func (f *activeForward) serve(ln net.Listener, handle func(net.Conn)) {
	for !f.isStopped() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		f.activeConns.Add(1)
		go func(conn net.Conn) {
			defer f.activeConns.Add(-1)
			defer conn.Close()
			stopClose := context.AfterFunc(f.ctx, func() { _ = conn.Close() })
			defer stopClose()
			if !f.isStopped() {
				handle(conn)
			}
		}(conn)
	}
}

func (f *activeForward) proxy(conn, target net.Conn) {
	stopClose := context.AfterFunc(f.ctx, func() { _ = target.Close() })
	defer stopClose()
	if !f.isStopped() {
		proxyConns(conn, target)
	}
}

func (m *ForwardManager) serveLocalForward(sf *serverForwards, af *activeForward, ln net.Listener) {
	af.serve(ln, func(localConn net.Conn) {
		dialCtx, cancel := context.WithTimeout(af.ctx, 15*time.Second)
		remoteConn, err := m.dialRemoteTarget(dialCtx, sf, af.rule)
		cancel()
		if err != nil {
			return
		}
		defer remoteConn.Close()
		af.proxy(localConn, remoteConn)
	})
}

func (m *ForwardManager) serveRemoteForward(af *activeForward, ln net.Listener) {
	af.serve(ln, func(remoteConn net.Conn) {
		dialCtx, cancel := context.WithTimeout(af.ctx, 10*time.Second)
		localConn, err := m.dialLocalTarget(dialCtx, af.rule)
		cancel()
		if err != nil {
			return
		}
		defer localConn.Close()
		af.proxy(remoteConn, localConn)
	})
}

func (m *ForwardManager) handleSOCKS5Conn(sf *serverForwards, af *activeForward, conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))

	var hdr [2]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	nMethods := int(hdr[1])
	if nMethods == 0 {
		_, _ = conn.Write([]byte{0x05, 0xFF})
		return
	}
	methods := make([]byte, nMethods)
	if _, err := io.ReadFull(conn, methods); err != nil {
		return
	}
	supportsNoAuth := false
	for _, mth := range methods {
		if mth == 0x00 {
			supportsNoAuth = true
			break
		}
	}
	if !supportsNoAuth {
		_, _ = conn.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := conn.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	var reqHdr [4]byte
	if _, err := io.ReadFull(conn, reqHdr[:]); err != nil || reqHdr[0] != 0x05 {
		return
	}
	if reqHdr[1] != 0x01 {
		_, _ = conn.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var host string
	switch reqHdr[3] {
	case 0x01:
		var ip [4]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03:
		var lenBuf [1]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return
		}
		domain := make([]byte, int(lenBuf[0]))
		if _, err := io.ReadFull(conn, domain); err != nil {
			return
		}
		host = string(domain)
	case 0x04:
		var ip [16]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = conn.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(conn, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	targetAddr := net.JoinHostPort(host, strconv.Itoa(port))

	_ = conn.SetDeadline(time.Time{})

	dialCtx, cancel := context.WithTimeout(af.ctx, 15*time.Second)
	client, err := m.ensureLiveClient(dialCtx, sf)
	var remoteConn net.Conn
	if err == nil {
		remoteConn, err = client.DialContext(dialCtx, "tcp", targetAddr)
	}
	cancel()
	if err != nil {
		_, _ = conn.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer remoteConn.Close()

	if _, err := conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	af.proxy(conn, remoteConn)
}

func proxyConns(a, b net.Conn) {
	type copyDone struct {
		halfClosed bool
		err        error
	}
	done := make(chan copyDone, 2)
	cp := func(dst, src net.Conn) {
		buf := make([]byte, 32*1024)
		_, err := io.CopyBuffer(dst, src, buf)
		halfClosed := false
		if err == nil {
			if cw, ok := dst.(interface{ CloseWrite() error }); ok {
				if cw.CloseWrite() == nil {
					halfClosed = true
				}
			}
		}
		done <- copyDone{halfClosed: halfClosed, err: err}
	}
	go cp(a, b)
	go cp(b, a)

	first := <-done
	if !first.halfClosed || first.err != nil {
		_ = a.Close()
		_ = b.Close()
		<-done
		return
	}
	// First direction cleanly half-closed dst; allow the reverse direction to flush its reply!
	<-done
	_ = a.Close()
	_ = b.Close()
}
