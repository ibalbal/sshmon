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

type activeForward struct {
	rule        PortForwardRule
	listener    net.Listener
	boundAddr   string
	activeConns atomic.Int64
	state       string
	lastErr     string
	stopOnce    sync.Once
	stopCh      chan struct{}
}

func (f *activeForward) stop() {
	f.stopOnce.Do(func() {
		close(f.stopCh)
		if f.listener != nil {
			_ = f.listener.Close()
		}
	})
}

func (f *activeForward) status() PortForwardStatus {
	return PortForwardStatus{
		RuleID:            f.rule.ID,
		State:             f.state,
		BoundAddress:      f.boundAddr,
		ActiveConnections: int(f.activeConns.Load()),
		Error:             f.lastErr,
	}
}

type serverForwards struct {
	pooled  *PooledClient
	entries map[string]*activeForward // rule.ID -> activeForward
}

// ForwardManager manages Local (-L), Remote (-R), and Dynamic SOCKS5 (-D) tunnels
// multiplexed over pooled *ssh.Client connections.
type ForwardManager struct {
	pool        *Pool
	LocalListen func(network, address string) (net.Listener, error)
	LocalDial   func(ctx context.Context, addr string) (net.Conn, error)

	mu      sync.Mutex
	servers map[string]*serverForwards // serverId -> serverForwards
}

// NewForwardManager creates a ForwardManager backed by pool.
func NewForwardManager(pool *Pool) *ForwardManager {
	return &ForwardManager{
		pool:    pool,
		servers: make(map[string]*serverForwards),
	}
}

func normalizeForwardRule(rule PortForwardRule) (PortForwardRule, error) {
	r := rule
	r.ID = strings.TrimSpace(r.ID)
	r.Label = strings.TrimSpace(r.Label)
	r.Kind = strings.TrimSpace(r.Kind)
	r.BindHost = strings.TrimSpace(r.BindHost)
	r.TargetHost = strings.TrimSpace(r.TargetHost)
	if r.ID == "" {
		return r, errors.New("port forward rule id is required")
	}
	if r.BindHost == "" {
		r.BindHost = "127.0.0.1"
	}
	if r.BindPort < 0 || r.BindPort > 65535 {
		return r, fmt.Errorf("invalid bindPort %d", r.BindPort)
	}
	switch r.Kind {
	case ForwardKindLocal, ForwardKindRemote:
		if r.TargetHost == "" {
			r.TargetHost = "127.0.0.1"
		}
		if r.TargetPort <= 0 || r.TargetPort > 65535 {
			return r, fmt.Errorf("invalid targetPort %d", r.TargetPort)
		}
	case ForwardKindDynamicSOCKS5:
		// TargetHost / TargetPort unused for SOCKS5.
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
		a.TargetPort == b.TargetPort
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

	// Ensure we have a pooled SSH client for this server.
	m.mu.Lock()
	sf := m.servers[sid]
	var existingPooled *PooledClient
	if sf != nil {
		existingPooled = sf.pooled
	}
	m.mu.Unlock()

	var pooled *PooledClient
	if existingPooled != nil && existingPooled.Client() != nil {
		pooled = existingPooled
	} else {
		var err error
		if req != nil && strings.TrimSpace(req.Host) != "" {
			connReq := *req
			if strings.TrimSpace(connReq.ServerID) == "" {
				connReq.ServerID = sid
			}
			pooled, err = m.pool.Acquire(ctx, connReq, opts)
		} else {
			var ok bool
			pooled, ok = m.pool.ActiveClient(sid)
			if !ok {
				err = fmt.Errorf("%w: %s", ErrNotConnected, sid)
			}
		}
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
	}

	m.mu.Lock()
	sf = m.servers[sid]
	if sf == nil {
		sf = &serverForwards{
			pooled:  pooled,
			entries: make(map[string]*activeForward),
		}
		m.servers[sid] = sf
	} else if sf.pooled == nil {
		sf.pooled = pooled
	} else if sf.pooled != pooled {
		// Release duplicate handle if another goroutine initialized sf.pooled concurrently.
		pooled.Release()
		pooled = sf.pooled
	}

	desiredByID := make(map[string]PortForwardRule, len(rules))
	for _, r := range rules {
		desiredByID[strings.TrimSpace(r.ID)] = r
	}

	// Stop removed, disabled, or modified entries.
	var toStop []*activeForward
	for id, existing := range sf.entries {
		want, exists := desiredByID[id]
		if !exists || !want.Enabled {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
			continue
		}
		norm, nerr := normalizeForwardRule(want)
		if nerr != nil || !rulesEquivalent(existing.rule, norm) || existing.state != ForwardStateActive {
			delete(sf.entries, id)
			toStop = append(toStop, existing)
		}
	}
	m.mu.Unlock()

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
			if existing, ok := curSF.entries[rid]; ok && existing.state == ForwardStateActive && rulesEquivalent(existing.rule, norm) {
				st := existing.status()
				m.mu.Unlock()
				statuses = append(statuses, st)
				continue
			}
		}
		m.mu.Unlock()

		af, startErr := m.startForward(pooled.Client(), norm)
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
		for _, af := range sf.entries {
			af.stop()
		}
		if sf.pooled != nil {
			sf.pooled.Release()
		}
	}
}

func (m *ForwardManager) startForward(client *ssh.Client, rule PortForwardRule) (*activeForward, error) {
	if client == nil {
		return nil, ErrNotConnected
	}
	bindAddr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))

	listenLocal := net.Listen
	if m.LocalListen != nil {
		listenLocal = m.LocalListen
	}

	switch rule.Kind {
	case ForwardKindLocal:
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
		targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
		go m.serveLocalForward(af, client, targetAddr)
		return af, nil

	case ForwardKindRemote:
		ln, err := client.Listen("tcp", bindAddr)
		if err != nil {
			return nil, fmt.Errorf("listen remote %s: %w", bindAddr, err)
		}
		bound := bindAddr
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
		targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
		go m.serveRemoteForward(af, targetAddr)
		return af, nil

	case ForwardKindDynamicSOCKS5:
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
		go m.serveSOCKS5Forward(af, client)
		return af, nil

	default:
		return nil, fmt.Errorf("unsupported forward kind %q", rule.Kind)
	}
}

func (m *ForwardManager) serveLocalForward(af *activeForward, client *ssh.Client, targetAddr string) {
	for {
		conn, err := af.listener.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(localConn net.Conn) {
			defer af.activeConns.Add(-1)
			defer localConn.Close()
			remoteConn, derr := client.Dial("tcp", targetAddr)
			if derr != nil {
				return
			}
			defer remoteConn.Close()
			proxyConns(localConn, remoteConn)
		}(conn)
	}
}

func (m *ForwardManager) serveRemoteForward(af *activeForward, targetAddr string) {
	for {
		remoteConn, err := af.listener.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(rc net.Conn) {
			defer af.activeConns.Add(-1)
			defer rc.Close()
			dialCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			var localConn net.Conn
			var derr error
			if m.LocalDial != nil {
				localConn, derr = m.LocalDial(dialCtx, targetAddr)
			} else {
				d := &net.Dialer{Timeout: 10 * time.Second}
				localConn, derr = d.DialContext(dialCtx, "tcp", targetAddr)
			}
			cancel()
			if derr != nil {
				return
			}
			defer localConn.Close()
			proxyConns(rc, localConn)
		}(remoteConn)
	}
}

func (m *ForwardManager) serveSOCKS5Forward(af *activeForward, client *ssh.Client) {
	for {
		conn, err := af.listener.Accept()
		if err != nil {
			return
		}
		af.activeConns.Add(1)
		go func(c net.Conn) {
			defer af.activeConns.Add(-1)
			defer c.Close()
			handleSOCKS5Conn(c, client)
		}(conn)
	}
}

// handleSOCKS5Conn implements RFC 1928 NO AUTHENTICATION (0x00) + CONNECT (0x01)
// for IPv4 (0x01), Domain (0x03), and IPv6 (0x04), dialing through sshClient.Dial.
func handleSOCKS5Conn(conn net.Conn, client *ssh.Client) {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))

	// 1. Greeting: VER(1) | NMETHODS(1) | METHODS(1..255)
	var hdr [2]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return
	}
	if hdr[0] != 0x05 {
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
	for _, m := range methods {
		if m == 0x00 {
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

	// 2. Request: VER(1) | CMD(1) | RSV(1) | ATYP(1) | DST.ADDR | DST.PORT(2)
	var reqHdr [4]byte
	if _, err := io.ReadFull(conn, reqHdr[:]); err != nil {
		return
	}
	if reqHdr[0] != 0x05 {
		return
	}
	if reqHdr[1] != 0x01 { // Only CONNECT supported
		_, _ = conn.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var host string
	switch reqHdr[3] {
	case 0x01: // IPv4
		var ip [4]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03: // Domain
		var lenBuf [1]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return
		}
		domain := make([]byte, int(lenBuf[0]))
		if _, err := io.ReadFull(conn, domain); err != nil {
			return
		}
		host = string(domain)
	case 0x04: // IPv6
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

	remoteConn, err := client.Dial("tcp", targetAddr)
	if err != nil {
		_, _ = conn.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer remoteConn.Close()

	// Success reply
	if _, err := conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	proxyConns(conn, remoteConn)
}

func proxyConns(a, b net.Conn) {
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		buf := make([]byte, 32*1024)
		_, _ = io.CopyBuffer(dst, src, buf)
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	_ = a.Close()
	_ = b.Close()
	<-done
}
