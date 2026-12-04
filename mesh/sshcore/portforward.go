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

const (
	defaultForwardReconnectInitial = 200 * time.Millisecond
	defaultForwardReconnectMax     = 5 * time.Second
)

type activeForward struct {
	mu          sync.Mutex
	rule        PortForwardRule
	listener    net.Listener
	boundAddr   string
	activeConns atomic.Int64
	state       string
	lastErr     string
	stopped     bool
	stopOnce    sync.Once
	stopCh      chan struct{}
}

func (f *activeForward) stop() {
	f.stopOnce.Do(func() {
		close(f.stopCh)
		f.mu.Lock()
		f.stopped = true
		ln := f.listener
		f.listener = nil
		f.mu.Unlock()
		if ln != nil {
			_ = ln.Close()
		}
	})
}

func (f *activeForward) isStopped() bool {
	select {
	case <-f.stopCh:
		return true
	default:
		return false
	}
}

func (f *activeForward) setState(state, errMsg string) {
	f.mu.Lock()
	f.state = state
	f.lastErr = errMsg
	f.mu.Unlock()
}

func (f *activeForward) markActiveIfListening() {
	f.mu.Lock()
	if !f.stopped && f.listener != nil {
		f.state = ForwardStateActive
		f.lastErr = ""
	}
	f.mu.Unlock()
}

func (f *activeForward) swapRemoteListener(ln net.Listener, bound string) bool {
	f.mu.Lock()
	if f.stopped {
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
	serverID     string
	pooled       *PooledClient
	connReq      *ConnectionRequest
	dialOpts     DialOptions
	entries      map[string]*activeForward // rule.ID -> activeForward
	watchGen     uint64
	reconnecting bool
	stopCh       chan struct{}
	stopOnce     sync.Once
}

func (sf *serverForwards) stopAll() {
	sf.stopOnce.Do(func() {
		close(sf.stopCh)
	})
}

// ForwardManager manages self-healing Local (-L), Remote (-R), Dynamic SOCKS5 (-D),
// and Unix Domain Socket (`localUnix` / `remoteUnix`) tunnels over pooled *ssh.Client connections.
type ForwardManager struct {
	pool                  *Pool
	LocalListen           func(network, address string) (net.Listener, error)
	LocalDial             func(ctx context.Context, addr string) (net.Conn, error)
	LocalUnixDial         func(ctx context.Context, socketPath string) (net.Conn, error)
	ReconnectInitialDelay time.Duration
	ReconnectMaxDelay     time.Duration

	mu      sync.Mutex
	servers map[string]*serverForwards // serverId -> serverForwards
}

// NewForwardManager creates a ForwardManager backed by pool.
func NewForwardManager(pool *Pool) *ForwardManager {
	return &ForwardManager{
		pool:                  pool,
		servers:               make(map[string]*serverForwards),
		ReconnectInitialDelay: defaultForwardReconnectInitial,
		ReconnectMaxDelay:     defaultForwardReconnectMax,
	}
}

func sanitizeBackgroundDialOptions(opts DialOptions) DialOptions {
	out := opts
	// Clear ephemeral HTTP request prompt session IDs for background self-healing reconnects.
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
	if strings.TrimSpace(cp.ServerID) == "" {
		cp.ServerID = sid
	}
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
	opts DialOptions,
) (*PooledClient, error) {
	if m.pool == nil {
		return nil, errors.New("SSH connection pool is nil")
	}
	if req != nil {
		connReq := *cloneConnectionRequestWithServerID(req, sid)
		if validateConnectionRequest(connReq) == nil {
			return m.pool.Acquire(ctx, connReq, opts)
		}
	}
	if pc, ok := m.pool.ActiveClient(sid); ok && pc.IsAlive() {
		return pc, nil
	}
	return nil, fmt.Errorf("%w: %s", ErrNotConnected, sid)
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
		statuses := make([]PortForwardStatus, 0, len(rules))
		for _, r := range rules {
			statuses = append(statuses, PortForwardStatus{
				RuleID: r.ID,
				State:  ForwardStateStopped,
			})
		}
		return statuses, nil
	}

	var storedReq *ConnectionRequest
	if req != nil && validateConnectionRequest(*cloneConnectionRequestWithServerID(req, sid)) == nil {
		storedReq = cloneConnectionRequestWithServerID(req, sid)
	}

	// Ensure we have a genuinely live pooled SSH client for this server.
	m.mu.Lock()
	sf := m.servers[sid]
	var existingPooled *PooledClient
	if sf != nil {
		if storedReq != nil {
			sf.connReq = storedReq
			sf.dialOpts = sanitizeBackgroundDialOptions(opts)
		}
		if sf.pooled != nil {
			if sf.pooled.IsAlive() {
				existingPooled = sf.pooled
			} else {
				stale := sf.pooled
				sf.pooled = nil
				go stale.Invalidate()
			}
		}
	}
	m.mu.Unlock()

	var pooled *PooledClient
	freshlyAcquired := false
	if existingPooled != nil && existingPooled.IsAlive() {
		pooled = existingPooled
	} else {
		effectiveReq := storedReq
		if effectiveReq == nil {
			m.mu.Lock()
			if cur := m.servers[sid]; cur != nil && cur.connReq != nil {
				effectiveReq = cur.connReq
			}
			m.mu.Unlock()
		}
		var err error
		pooled, err = m.acquireClient(ctx, sid, effectiveReq, opts)
		if err != nil {
			statuses := make([]PortForwardStatus, 0, len(rules))
			for _, r := range rules {
				st := ForwardStateStopped
				errMsg := ""
				if r.Enabled {
					st = ForwardStateError
					errMsg = err.Error()
				}
				statuses = append(statuses, PortForwardStatus{
					RuleID: r.ID,
					State:  st,
					Error:  errMsg,
				})
			}
			return statuses, err
		}
		freshlyAcquired = true
	}

	m.mu.Lock()
	sf = m.servers[sid]
	startWatch := false
	var watchGen uint64
	if sf == nil {
		sf = &serverForwards{
			serverID: sid,
			pooled:   pooled,
			connReq:  storedReq,
			dialOpts: sanitizeBackgroundDialOptions(opts),
			entries:  make(map[string]*activeForward),
			watchGen: 1,
			stopCh:   make(chan struct{}),
		}
		m.servers[sid] = sf
		startWatch = true
		watchGen = sf.watchGen
	} else {
		if storedReq != nil {
			sf.connReq = storedReq
			sf.dialOpts = sanitizeBackgroundDialOptions(opts)
		}
		if sf.pooled == nil || !sf.pooled.IsAlive() {
			if sf.pooled != nil && sf.pooled != pooled {
				sf.pooled.Release()
			}
			sf.pooled = pooled
			sf.watchGen++
			watchGen = sf.watchGen
			startWatch = true
		} else if sf.pooled != pooled {
			if freshlyAcquired {
				pooled.Release()
			}
			pooled = sf.pooled
		}
	}

	desiredByID := make(map[string]PortForwardRule, len(rules))
	for _, r := range rules {
		desiredByID[strings.TrimSpace(r.ID)] = r
	}

	// Stop removed, disabled, or modified entries (or remote entries that dropped while disconnected).
	var toStop []*activeForward
	for id, existing := range sf.entries {
		want, exists := desiredByID[id]
		if !exists || !want.Enabled {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
			continue
		}
		norm, nerr := normalizeForwardRule(want)
		st := existing.status().State
		if nerr != nil || !rulesEquivalent(existing.rule, norm) || st != ForwardStateActive || (freshlyAcquired && isRemoteBoundRule(norm)) {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
		}
	}
	m.mu.Unlock()

	if startWatch {
		go m.watchServerConnection(sid, sf, pooled, watchGen)
	}

	for _, f := range toStop {
		f.stop()
	}

	// Start newly enabled or updated rules.
	statuses := make([]PortForwardStatus, 0, len(rules))
	for _, rawRule := range rules {
		rid := strings.TrimSpace(rawRule.ID)
		if !rawRule.Enabled {
			statuses = append(statuses, PortForwardStatus{
				RuleID: rid,
				State:  ForwardStateStopped,
			})
			continue
		}

		norm, err := normalizeForwardRule(rawRule)
		if err != nil {
			af := &activeForward{
				rule:    rawRule,
				state:   ForwardStateError,
				lastErr: err.Error(),
				stopCh:  make(chan struct{}),
			}
			m.mu.Lock()
			if curSF := m.servers[sid]; curSF != nil {
				curSF.entries[rid] = af
			}
			m.mu.Unlock()
			statuses = append(statuses, af.status())
			continue
		}

		m.mu.Lock()
		curSF := m.servers[sid]
		if curSF != nil {
			if existing, ok := curSF.entries[rid]; ok && existing.status().State == ForwardStateActive && rulesEquivalent(existing.rule, norm) {
				st := existing.status()
				m.mu.Unlock()
				statuses = append(statuses, st)
				continue
			}
		}
		m.mu.Unlock()

		af, startErr := m.startForward(sid, pooled.Client(), norm)
		if startErr != nil {
			af = &activeForward{
				rule:    norm,
				state:   ForwardStateError,
				lastErr: startErr.Error(),
				stopCh:  make(chan struct{}),
			}
		}
		m.mu.Lock()
		if curSF := m.servers[sid]; curSF != nil {
			if prev, ok := curSF.entries[rid]; ok {
				prev.stop()
			}
			curSF.entries[rid] = af
		} else {
			af.stop()
		}
		m.mu.Unlock()
		statuses = append(statuses, af.status())
	}

	return statuses, nil
}

func (m *ForwardManager) watchServerConnection(sid string, sf *serverForwards, watched *PooledClient, gen uint64) {
	if watched == nil {
		return
	}
	select {
	case <-sf.stopCh:
		return
	case <-watched.Done():
	}

	m.mu.Lock()
	curSF := m.servers[sid]
	if curSF != sf || sf.watchGen != gen {
		m.mu.Unlock()
		return
	}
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

	delay := m.ReconnectInitialDelay
	if delay <= 0 {
		delay = defaultForwardReconnectInitial
	}
	maxDelay := m.ReconnectMaxDelay
	if maxDelay < delay {
		maxDelay = defaultForwardReconnectMax
	}

	for {
		timer := time.NewTimer(delay)
		select {
		case <-sf.stopCh:
			timer.Stop()
			return
		case <-timer.C:
		}

		reconnCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		reconnDone := make(chan struct{})
		go func() {
			select {
			case <-sf.stopCh:
				cancel()
			case <-reconnDone:
			}
		}()
		_, err := m.ensureLiveClient(reconnCtx, sid)
		close(reconnDone)
		cancel()
		if err == nil {
			return
		}

		delay *= 2
		if delay > maxDelay {
			delay = maxDelay
		}
	}
}

func (m *ForwardManager) ensureLiveClient(ctx context.Context, sid string) (*ssh.Client, error) {
	m.mu.Lock()
	sf := m.servers[sid]
	if sf == nil {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	if sf.pooled != nil && sf.pooled.IsAlive() {
		c := sf.pooled.Client()
		m.mu.Unlock()
		return c, nil
	}
	if sf.reconnecting {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	sf.reconnecting = true
	connReq := sf.connReq
	dialOpts := sf.dialOpts
	m.mu.Unlock()

	newPooled, err := m.acquireClient(ctx, sid, connReq, dialOpts)

	m.mu.Lock()
	curSF := m.servers[sid]
	if curSF != sf {
		m.mu.Unlock()
		if newPooled != nil {
			newPooled.Release()
		}
		return nil, ErrNotConnected
	}
	sf.reconnecting = false
	if err != nil {
		m.mu.Unlock()
		return nil, err
	}
	if sf.pooled != nil && sf.pooled.IsAlive() && sf.pooled != newPooled {
		c := sf.pooled.Client()
		m.mu.Unlock()
		newPooled.Release()
		return c, nil
	}
	if sf.pooled != nil && sf.pooled != newPooled {
		sf.pooled.Release()
	}
	sf.pooled = newPooled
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
			go m.serveRemoteForward(af)
		}
	}

	go m.watchServerConnection(sid, sf, newPooled, gen)
	return client, nil
}

// ListForwards returns current statuses for serverID (or all servers when serverID is empty).
func (m *ForwardManager) ListForwards(serverID string) []PortForwardStatus {
	sid := strings.TrimSpace(serverID)
	m.mu.Lock()
	defer m.mu.Unlock()

	out := make([]PortForwardStatus, 0)
	if sid != "" {
		sf := m.servers[sid]
		if sf == nil {
			return out
		}
		for _, af := range sf.entries {
			out = append(out, af.status())
		}
	} else {
		for _, sf := range m.servers {
			for _, af := range sf.entries {
				out = append(out, af.status())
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
	sf := m.servers[sid]
	delete(m.servers, sid)
	m.mu.Unlock()

	if sf == nil {
		return
	}
	sf.stopAll()
	for _, af := range sf.entries {
		af.stop()
	}
	if sf.pooled != nil {
		sf.pooled.Release()
	}
}

// CloseAll stops every active port forward across all servers.
func (m *ForwardManager) CloseAll() {
	m.mu.Lock()
	all := m.servers
	m.servers = make(map[string]*serverForwards)
	m.mu.Unlock()

	for _, sf := range all {
		sf.stopAll()
		for _, af := range sf.entries {
			af.stop()
		}
		if sf.pooled != nil {
			sf.pooled.Release()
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

func (m *ForwardManager) startForward(sid string, client *ssh.Client, rule PortForwardRule) (*activeForward, error) {
	if client == nil {
		return nil, ErrNotConnected
	}

	listenLocal := net.Listen
	if m.LocalListen != nil {
		listenLocal = m.LocalListen
	}

	switch rule.Kind {
	case ForwardKindLocal:
		bindAddr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
		ln, err := listenLocal("tcp", bindAddr)
		if err != nil {
			return nil, fmt.Errorf("listen local %s: %w", bindAddr, err)
		}
		af := &activeForward{
			rule:      rule,
			listener:  ln,
			boundAddr: ln.Addr().String(),
			state:     ForwardStateActive,
			stopCh:    make(chan struct{}),
		}
		go m.serveLocalForward(sid, af)
		return af, nil

	case ForwardKindLocalUnix:
		ln, err := listenLocalUnixSocket(m.LocalListen, rule.BindSocketPath)
		if err != nil {
			return nil, err
		}
		bound := ExpandPath(rule.BindSocketPath)
		if ln.Addr() != nil && ln.Addr().String() != "" {
			bound = ln.Addr().String()
		}
		af := &activeForward{
			rule:      rule,
			listener:  ln,
			boundAddr: bound,
			state:     ForwardStateActive,
			stopCh:    make(chan struct{}),
		}
		go m.serveLocalForward(sid, af)
		return af, nil

	case ForwardKindRemote, ForwardKindRemoteUnix:
		ln, bound, err := m.openRemoteListener(client, rule)
		if err != nil {
			return nil, err
		}
		af := &activeForward{
			rule:      rule,
			listener:  ln,
			boundAddr: bound,
			state:     ForwardStateActive,
			stopCh:    make(chan struct{}),
		}
		go m.serveRemoteForward(af)
		return af, nil

	case ForwardKindDynamicSOCKS5:
		bindAddr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
		ln, err := listenLocal("tcp", bindAddr)
		if err != nil {
			return nil, fmt.Errorf("listen socks5 %s: %w", bindAddr, err)
		}
		af := &activeForward{
			rule:      rule,
			listener:  ln,
			boundAddr: ln.Addr().String(),
			state:     ForwardStateActive,
			stopCh:    make(chan struct{}),
		}
		go m.serveSOCKS5Forward(sid, af)
		return af, nil

	default:
		return nil, fmt.Errorf("unsupported forward kind %q", rule.Kind)
	}
}

func (m *ForwardManager) dialRemoteTarget(ctx context.Context, sid string, rule PortForwardRule) (net.Conn, error) {
	client, err := m.ensureLiveClient(ctx, sid)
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

func (m *ForwardManager) serveLocalForward(sid string, af *activeForward) {
	af.mu.Lock()
	ln := af.listener
	af.mu.Unlock()
	if ln == nil {
		return
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(localConn net.Conn) {
			defer af.activeConns.Add(-1)
			defer localConn.Close()
			dialCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			remoteConn, derr := m.dialRemoteTarget(dialCtx, sid, af.rule)
			cancel()
			if derr != nil {
				return
			}
			defer remoteConn.Close()
			proxyConns(localConn, remoteConn)
		}(conn)
	}
}

func (m *ForwardManager) serveRemoteForward(af *activeForward) {
	af.mu.Lock()
	ln := af.listener
	af.mu.Unlock()
	if ln == nil {
		return
	}
	for {
		remoteConn, err := ln.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(rc net.Conn) {
			defer af.activeConns.Add(-1)
			defer rc.Close()
			dialCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			localConn, derr := m.dialLocalTarget(dialCtx, af.rule)
			cancel()
			if derr != nil {
				return
			}
			defer localConn.Close()
			proxyConns(rc, localConn)
		}(remoteConn)
	}
}

func (m *ForwardManager) serveSOCKS5Forward(sid string, af *activeForward) {
	af.mu.Lock()
	ln := af.listener
	af.mu.Unlock()
	if ln == nil {
		return
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(c net.Conn) {
			defer af.activeConns.Add(-1)
			defer c.Close()
			m.handleSOCKS5Conn(sid, c)
		}(conn)
	}
}

func (m *ForwardManager) handleSOCKS5Conn(sid string, conn net.Conn) {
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

	dialCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	client, err := m.ensureLiveClient(dialCtx, sid)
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
	proxyConns(conn, remoteConn)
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
