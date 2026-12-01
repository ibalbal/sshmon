package sshcore

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	defaultPoolIdleTTL           = 60 * time.Second
	defaultPoolKeepaliveInterval = 15 * time.Second
	defaultKeepaliveTimeout      = 10 * time.Second
	defaultKeepaliveMaxMissed    = 6 // ~90s grace across transient stalls / heavy interactive AI output
)

// bannerSniffConn wraps a net.Conn to capture the server's SSH version banner line (SSH-2.0-...)
// during initial reads without consuming bytes from ssh.NewClientConn.
type bannerSniffConn struct {
	net.Conn
	mu          sync.Mutex
	buf         []byte
	done        bool
	version     string
	clearOnLine bool
}

func newBannerSniffConn(c net.Conn, clearDeadlineOnBanner bool) *bannerSniffConn {
	return &bannerSniffConn{
		Conn:        c,
		clearOnLine: clearDeadlineOnBanner,
	}
}

func (b *bannerSniffConn) Read(p []byte) (int, error) {
	n, err := b.Conn.Read(p)
	if n > 0 {
		b.mu.Lock()
		if !b.done {
			for i := 0; i < n; i++ {
				ch := p[i]
				if ch == '\n' {
					line := strings.TrimSpace(string(b.buf))
					if strings.HasPrefix(line, "SSH-") {
						b.version = line
						b.done = true
						if b.clearOnLine {
							_ = b.Conn.SetDeadline(time.Time{})
						}
						break
					}
					b.buf = b.buf[:0]
				} else if len(b.buf) < 512 {
					b.buf = append(b.buf, ch)
				}
			}
		}
		b.mu.Unlock()
	}
	return n, err
}

func (b *bannerSniffConn) ServerVersion() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.version
}

type dialedSSH struct {
	client             *ssh.Client
	rawConn            net.Conn
	jumpClient         *ssh.Client
	jumpConn           net.Conn
	serverVersion      string
	hostKeyAlgorithm   string
	hostKeyFingerprint string
}

func (d *dialedSSH) closeAll() {
	if d == nil {
		return
	}
	if d.client != nil {
		_ = d.client.Close()
	}
	if d.rawConn != nil {
		_ = d.rawConn.Close()
	}
	if d.jumpClient != nil {
		_ = d.jumpClient.Close()
	}
	if d.jumpConn != nil {
		_ = d.jumpConn.Close()
	}
}

func dialTransport(ctx context.Context, addr string, timeout time.Duration, bypassTUN bool, peerNodeID string, peerRoute string, opts DialOptions) (net.Conn, error) {
	peerID := strings.TrimSpace(peerNodeID)
	if IsHostSSHRoute(peerRoute) {
		if peerID == "" {
			return nil, errors.New("peerNodeId is required for HOST_SSH route")
		}
		if opts.MeshHostSSHDial == nil {
			return nil, errors.New("mesh host SSH dialer is not configured")
		}
		// Fail-closed: NEVER use addr or fall back to SUBNET_TCP / direct TCP for HOST_SSH.
		return opts.MeshHostSSHDial(ctx, peerID)
	}
	if peerID != "" {
		if opts.MeshSubnetDial == nil {
			return nil, errors.New("mesh subnet dialer is not configured")
		}
		// Fail-closed: never fall back to local TCP when peerNodeId is specified.
		return opts.MeshSubnetDial(ctx, peerID, addr)
	}
	if bypassTUN && opts.BypassTUNDial != nil {
		return opts.BypassTUNDial(ctx, addr)
	}
	if opts.DirectDial != nil {
		return opts.DirectDial(ctx, addr)
	}
	dialer := &net.Dialer{
		Timeout:   timeout,
		KeepAlive: 15 * time.Second,
	}
	return dialer.DialContext(ctx, "tcp", addr)
}

func handshakeSSH(
	ctx context.Context,
	rawConn net.Conn,
	addr string,
	username string,
	authMethods []ssh.AuthMethod,
	hkCallback ssh.HostKeyCallback,
	timeout time.Duration,
	hasInteractiveBroker bool,
) (*ssh.Client, string, error) {
	sniffer := newBannerSniffConn(rawConn, hasInteractiveBroker)
	if dl, ok := ctx.Deadline(); ok {
		_ = rawConn.SetDeadline(dl)
	} else {
		_ = rawConn.SetDeadline(time.Now().Add(timeout))
	}

	sshTimeout := timeout
	if hasInteractiveBroker && sshTimeout < 3*time.Minute {
		sshTimeout = 3 * time.Minute
	}
	sshCfg := &ssh.ClientConfig{
		User:            strings.TrimSpace(username),
		Auth:            authMethods,
		HostKeyCallback: hkCallback,
		Timeout:         sshTimeout,
	}

	type hsResult struct {
		client *ssh.Client
		err    error
	}
	ch := make(chan hsResult, 1)
	go func() {
		cc, chans, reqs, err := ssh.NewClientConn(sniffer, addr, sshCfg)
		if err != nil {
			ch <- hsResult{err: err}
			return
		}
		_ = rawConn.SetDeadline(time.Time{})
		ch <- hsResult{client: ssh.NewClient(cc, chans, reqs)}
	}()

	select {
	case <-ctx.Done():
		_ = rawConn.Close()
		return nil, sniffer.ServerVersion(), ctx.Err()
	case res := <-ch:
		ver := sniffer.ServerVersion()
		if res.err != nil {
			_ = rawConn.Close()
			return nil, ver, classifyHandshakeError(res.err)
		}
		if ver == "" && res.client != nil {
			ver = string(res.client.ServerVersion())
		}
		return res.client, ver, nil
	}
}

func classifyHandshakeError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, ErrHostKeyChanged) ||
		errors.Is(err, ErrHostKeyUnknown) ||
		errors.Is(err, ErrHostTrustRejected) ||
		errors.Is(err, ErrPassphraseRequired) ||
		errors.Is(err, ErrPromptCancelled) ||
		errors.Is(err, ErrPromptTimedOut) ||
		errors.Is(err, ErrAuthFailed) {
		return err
	}
	msg := err.Error()
	if strings.Contains(msg, "unable to authenticate") || strings.Contains(msg, "no supported methods remain") {
		return fmt.Errorf("%w: %v", ErrAuthFailed, err)
	}
	return err
}

func dialSSHClient(ctx context.Context, req ConnectionRequest, opts DialOptions) (*dialedSSH, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	isHostSSH := IsHostSSHRoute(req.PeerRoute)
	displayHost, khHost, khPort := resolveTargetHostKeyIdentity(req)
	port := normalizePort(req.Port)
	user := strings.TrimSpace(req.Username)
	timeout := normalizeTimeout(req.TimeoutSeconds)
	targetAddr := net.JoinHostPort(displayHost, strconv.Itoa(port))
	handshakeAddr := net.JoinHostPort(khHost, strconv.Itoa(khPort))

	targetAuth, cleanupTargetAuth, err := buildAuthMethods(ctx, authSpec{
		Host:           displayHost,
		Port:           port,
		Username:       user,
		AuthMethod:     req.AuthMethod,
		Password:       req.Password,
		PrivateKeyPath: req.PrivateKeyPath,
		PrivateKeyPEM:  req.PrivateKeyPEM,
		Passphrase:     req.Passphrase,
	}, opts.Broker, opts.PromptSessionID, nil, false)
	if err != nil {
		return nil, err
	}
	defer cleanupTargetAuth()

	var (
		rawConn    net.Conn
		jumpConn   net.Conn
		jumpClient *ssh.Client
	)

	dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
	defer cancelDial()

	if req.Jump != nil && strings.TrimSpace(req.Jump.Host) != "" {
		if err := validateHostAndUser(req.Jump.Host, req.Jump.Username); err != nil {
			return nil, fmt.Errorf("jump host invalid: %w", err)
		}
		jHost := strings.TrimSpace(req.Jump.Host)
		jPort := normalizePort(req.Jump.Port)
		jUser := strings.TrimSpace(req.Jump.Username)
		jAddr := net.JoinHostPort(jHost, strconv.Itoa(jPort))
		jKHHost, jKHPort := jHost, jPort
		if isHostSSH {
			jKHHost = HostSSHKnownHostAlias(req.PeerNodeID)
			jKHPort = 22
		}
		jHandshakeAddr := net.JoinHostPort(jKHHost, strconv.Itoa(jKHPort))

		jAuth, cleanupJAuth, jErr := buildAuthMethods(ctx, authSpec{
			Host:           jHost,
			Port:           jPort,
			Username:       jUser,
			AuthMethod:     req.Jump.AuthMethod,
			Password:       req.Jump.Password,
			PrivateKeyPath: req.Jump.PrivateKeyPath,
			PrivateKeyPEM:  req.Jump.PrivateKeyPEM,
			Passphrase:     req.Jump.Passphrase,
		}, opts.Broker, opts.PromptSessionID, nil, false)
		if jErr != nil {
			return nil, fmt.Errorf("jump auth setup: %w", jErr)
		}
		defer cleanupJAuth()

		jumpConn, err = dialTransport(dialCtx, jAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, opts)
		if err != nil {
			return nil, fmt.Errorf("dial jump host %s: %w", jAddr, err)
		}

		jHK := buildHostKeyCallback(ctx, true, jKHHost, jKHPort, jUser, req.KnownHostsPath, opts, nil)
		hsCtx := ctx
		var cancelJHS context.CancelFunc
		if opts.Broker == nil {
			hsCtx, cancelJHS = context.WithTimeout(ctx, timeout)
		} else {
			hsCtx, cancelJHS = context.WithTimeout(ctx, 3*time.Minute)
		}
		jumpClient, _, err = handshakeSSH(hsCtx, jumpConn, jHandshakeAddr, jUser, jAuth, jHK, timeout, opts.Broker != nil)
		cancelJHS()
		if err != nil {
			_ = jumpConn.Close()
			return nil, fmt.Errorf("jump host handshake %s: %w", jAddr, err)
		}

		// Fail-closed tunnel through jump host; never falls back to local network.
		tunnelCtx, cancelTunnel := context.WithTimeout(ctx, timeout)
		rawConn, err = jumpClient.DialContext(tunnelCtx, "tcp", targetAddr)
		cancelTunnel()
		if err != nil {
			_ = jumpClient.Close()
			return nil, fmt.Errorf("jump tunnel to %s: %w", targetAddr, err)
		}
	} else {
		rawConn, err = dialTransport(dialCtx, targetAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, opts)
		if err != nil {
			if isHostSSH {
				return nil, fmt.Errorf("dial host SSH peer %s: %w", strings.TrimSpace(req.PeerNodeID), err)
			}
			return nil, fmt.Errorf("dial %s: %w", targetAddr, err)
		}
	}

	var seenAlgo, seenFP string
	targetHK := buildHostKeyCallback(ctx, false, khHost, khPort, user, req.KnownHostsPath, opts, func(algo, fp string) {
		seenAlgo = algo
		seenFP = fp
	})

	hsCtx := ctx
	var cancelHS context.CancelFunc
	if opts.Broker == nil {
		hsCtx, cancelHS = context.WithTimeout(ctx, timeout)
	} else {
		hsCtx, cancelHS = context.WithTimeout(ctx, 3*time.Minute)
	}
	client, serverVer, err := handshakeSSH(hsCtx, rawConn, handshakeAddr, user, targetAuth, targetHK, timeout, opts.Broker != nil)
	cancelHS()
	if err != nil {
		if jumpClient != nil {
			_ = jumpClient.Close()
		}
		return nil, err
	}

	return &dialedSSH{
		client:             client,
		rawConn:            rawConn,
		jumpClient:         jumpClient,
		jumpConn:           jumpConn,
		serverVersion:      serverVer,
		hostKeyAlgorithm:   seenAlgo,
		hostKeyFingerprint: seenFP,
	}, nil
}

// hashSecret returns a short SHA-256 hex digest so pool fingerprints distinguish credentials without retaining plaintext.
func hashSecret(s string) string {
	if s == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:12])
}

func normalizedServerKey(req ConnectionRequest) string {
	if sid := strings.TrimSpace(req.ServerID); sid != "" {
		return sid
	}
	if IsHostSSHRoute(req.PeerRoute) && (req.Jump == nil || strings.TrimSpace(req.Jump.Host) == "") {
		return fmt.Sprintf("%s@%s", strings.TrimSpace(req.Username), HostSSHScopeKey(req.PeerNodeID))
	}
	return fmt.Sprintf("%s@%s:%d", strings.TrimSpace(req.Username), strings.ToLower(strings.TrimSpace(req.Host)), normalizePort(req.Port))
}

// ConnectionFingerprint returns a normalized deterministic key identifying one multiplexed SSH transport.
func ConnectionFingerprint(req ConnectionRequest) string {
	_, khHost, khPort := resolveTargetHostKeyIdentity(req)
	fpHost := strings.ToLower(strings.TrimSpace(req.Host))
	fpPort := normalizePort(req.Port)
	if IsHostSSHRoute(req.PeerRoute) && (req.Jump == nil || strings.TrimSpace(req.Jump.Host) == "") {
		fpHost = khHost
		fpPort = khPort
	}
	var parts []string
	parts = append(parts,
		"srv="+strings.TrimSpace(req.ServerID),
		"host="+fpHost,
		"port="+strconv.Itoa(fpPort),
		"user="+strings.TrimSpace(req.Username),
		"auth="+normalizeAuthMethod(req.AuthMethod),
		"kp="+ExpandPath(req.PrivateKeyPath),
		"kpem="+hashSecret(strings.TrimSpace(req.PrivateKeyPEM)),
		"pw="+hashSecret(req.Password),
		"kh="+ExpandPath(req.KnownHostsPath),
		"bypass="+strconv.FormatBool(req.BypassTUN),
		"peer="+strings.TrimSpace(req.PeerNodeID),
		"proute="+NormalizePeerRoute(req.PeerRoute),
	)
	if req.Jump != nil && strings.TrimSpace(req.Jump.Host) != "" {
		parts = append(parts,
			"jhost="+strings.ToLower(strings.TrimSpace(req.Jump.Host)),
			"jport="+strconv.Itoa(normalizePort(req.Jump.Port)),
			"juser="+strings.TrimSpace(req.Jump.Username),
			"jauth="+normalizeAuthMethod(req.Jump.AuthMethod),
			"jkp="+ExpandPath(req.Jump.PrivateKeyPath),
			"jkpem="+hashSecret(strings.TrimSpace(req.Jump.PrivateKeyPEM)),
			"jpw="+hashSecret(req.Jump.Password),
		)
	}
	sum := sha256.Sum256([]byte(strings.Join(parts, "|")))
	return hex.EncodeToString(sum[:])
}

type keepaliveProbe struct {
	start time.Time
	done  chan struct{}
	rttMs int64
	err   error
}

type poolEntry struct {
	fingerprint string
	serverKey   string
	dialed      *dialedSSH

	mu          sync.Mutex
	refCount    int
	idleTimer   *time.Timer
	activeProbe *keepaliveProbe
	closed      bool
	lastAliveNs atomic.Int64
	stopKeep    chan struct{}
	closeOnce   sync.Once
}

func (e *poolEntry) markAlive() {
	e.lastAliveNs.Store(time.Now().UnixNano())
}

func (e *poolEntry) lastAlive() time.Time {
	ns := e.lastAliveNs.Load()
	if ns == 0 {
		return time.Time{}
	}
	return time.Unix(0, ns)
}

func (e *poolEntry) closeUnderlying() {
	e.closeOnce.Do(func() {
		e.mu.Lock()
		e.closed = true
		if e.idleTimer != nil {
			e.idleTimer.Stop()
			e.idleTimer = nil
		}
		e.mu.Unlock()
		close(e.stopKeep)
		e.dialed.closeAll()
	})
}

// probeAlive runs or coalesces onto a single-flight keepalive@openssh.com probe for this entry.
// At most one SendRequest goroutine is active per pooled connection at a time, eliminating
// goroutine leaks on repeated probe timeouts. transportDead is true only when the underlying
// ssh.Client transport itself failed (or the entry is closed), never on caller cancellation or timeout.
func (e *poolEntry) probeAlive(ctx context.Context, timeout time.Duration) (rttMs int64, transportDead bool, err error) {
	if ctxErr := ctx.Err(); ctxErr != nil {
		return 0, false, ctxErr
	}
	if timeout <= 0 {
		timeout = defaultKeepaliveTimeout
	}
	checkCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	e.mu.Lock()
	if e.closed || e.dialed == nil || e.dialed.client == nil {
		e.mu.Unlock()
		return 0, true, net.ErrClosed
	}
	probe := e.activeProbe
	if probe == nil {
		probe = &keepaliveProbe{
			start: time.Now(),
			done:  make(chan struct{}),
		}
		e.activeProbe = probe
		client := e.dialed.client
		go func(p *keepaliveProbe) {
			_, _, sendErr := client.SendRequest("keepalive@openssh.com", true, nil)
			if sendErr == nil {
				p.rttMs = time.Since(p.start).Milliseconds()
				e.markAlive()
			} else {
				p.err = sendErr
			}
			e.mu.Lock()
			if e.activeProbe == p {
				e.activeProbe = nil
			}
			e.mu.Unlock()
			close(p.done)
		}(probe)
	}
	e.mu.Unlock()

	select {
	case <-probe.done:
		if probe.err != nil {
			return 0, true, probe.err
		}
		return probe.rttMs, false, nil
	case <-e.stopKeep:
		return 0, true, net.ErrClosed
	case <-checkCtx.Done():
		return 0, false, checkCtx.Err()
	}
}

func (e *poolEntry) checkAlive(ctx context.Context, timeout time.Duration) (int64, error) {
	rttMs, _, err := e.probeAlive(ctx, timeout)
	return rttMs, err
}

type inFlightDial struct {
	done chan struct{}
}

// PooledClient is a ref-counted handle to a shared multiplexed *ssh.Client.
type PooledClient struct {
	pool        *Pool
	entry       *poolEntry
	releaseOnce sync.Once
}

// Client returns the underlying multiplexed *ssh.Client.
func (pc *PooledClient) Client() *ssh.Client {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return nil
	}
	return pc.entry.dialed.client
}

// ServerVersion returns the SSH server version banner observed during handshake.
func (pc *PooledClient) ServerVersion() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.serverVersion
}

// HostKeyAlgorithm returns the verified host key algorithm.
func (pc *PooledClient) HostKeyAlgorithm() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.hostKeyAlgorithm
}

type meshLinkTypeProvider interface {
	MeshLinkType() string
}

// HostKeyFingerprint returns the verified SHA256 host key fingerprint.
func (pc *PooledClient) HostKeyFingerprint() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	return pc.entry.dialed.hostKeyFingerprint
}

// MeshLinkType returns the underlying Mesh transport link type ("direct" or "relay") when this
// pooled SSH connection rides over a Mesh QUIC stream, or "" for direct TCP connections.
func (pc *PooledClient) MeshLinkType() string {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return ""
	}
	if p, ok := pc.entry.dialed.rawConn.(meshLinkTypeProvider); ok {
		if lt := p.MeshLinkType(); lt != "" {
			return lt
		}
	}
	if p, ok := pc.entry.dialed.jumpConn.(meshLinkTypeProvider); ok {
		if lt := p.MeshLinkType(); lt != "" {
			return lt
		}
	}
	return ""
}

// Release decrements the ref count for this pooled connection.
func (pc *PooledClient) Release() {
	if pc == nil || pc.pool == nil || pc.entry == nil {
		return
	}
	pc.releaseOnce.Do(func() {
		pc.pool.releaseEntry(pc.entry)
	})
}

// Invalidate closes and evicts this pooled connection so the next Acquire dials fresh.
func (pc *PooledClient) Invalidate() {
	if pc == nil || pc.pool == nil || pc.entry == nil {
		return
	}
	pc.pool.evictEntry(pc.entry)
	pc.Release()
}

// Pool manages ref-counted multiplexed *ssh.Client connections with keepalive and serverId lookup.
type Pool struct {
	mu                 sync.Mutex
	entries            map[string]*poolEntry
	byServer           map[string]map[string]*poolEntry
	dialing            map[string]*inFlightDial
	idleTTL            time.Duration
	keepaliveInterval  time.Duration
	keepaliveTimeout   time.Duration
	keepaliveMaxMissed int
	closed             bool
}

// NewPool creates a new multiplexed SSH client pool.
func NewPool() *Pool {
	return &Pool{
		entries:            make(map[string]*poolEntry),
		byServer:           make(map[string]map[string]*poolEntry),
		dialing:            make(map[string]*inFlightDial),
		idleTTL:            defaultPoolIdleTTL,
		keepaliveInterval:  defaultPoolKeepaliveInterval,
		keepaliveTimeout:   defaultKeepaliveTimeout,
		keepaliveMaxMissed: defaultKeepaliveMaxMissed,
	}
}

// SetIdleTTL configures how long an unreferenced pooled client stays warm before closing.
func (p *Pool) SetIdleTTL(d time.Duration) {
	p.mu.Lock()
	if d >= 0 {
		p.idleTTL = d
	}
	p.mu.Unlock()
}

// SetKeepaliveInterval configures the background keepalive@openssh.com probe interval.
func (p *Pool) SetKeepaliveInterval(d time.Duration) {
	p.mu.Lock()
	if d > 0 {
		p.keepaliveInterval = d
	}
	p.mu.Unlock()
}

// SetKeepalivePolicy configures the background keepalive interval, per-probe timeout,
// and consecutive missed-probe threshold before evicting a stalled pooled connection.
func (p *Pool) SetKeepalivePolicy(interval, timeout time.Duration, maxMissed int) {
	p.mu.Lock()
	if interval > 0 {
		p.keepaliveInterval = interval
	}
	if timeout > 0 {
		p.keepaliveTimeout = timeout
	}
	if maxMissed > 0 {
		p.keepaliveMaxMissed = maxMissed
	}
	p.mu.Unlock()
}

// Acquire returns a ref-counted pooled *ssh.Client matching req, dialing if needed and coalescing concurrent dials.
func (p *Pool) Acquire(ctx context.Context, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	fp := ConnectionFingerprint(req)
	srvKey := normalizedServerKey(req)

	for {
		p.mu.Lock()
		if p.closed {
			p.mu.Unlock()
			return nil, errors.New("SSH connection pool is closed")
		}
		if entry, ok := p.entries[fp]; ok {
			entry.mu.Lock()
			alive := !entry.closed
			if alive {
				entry.refCount++
				if entry.idleTimer != nil {
					entry.idleTimer.Stop()
					entry.idleTimer = nil
				}
			}
			entry.mu.Unlock()
			p.mu.Unlock()

			if !alive {
				p.evictEntry(entry)
				continue
			}

			// Verify liveness if idle for >5 seconds before handing out cached transport.
			if time.Since(entry.lastAlive()) > 5*time.Second {
				_, transportDead, err := entry.probeAlive(ctx, 3*time.Second)
				if err != nil {
					if ctx.Err() != nil {
						p.releaseEntry(entry)
						return nil, ctx.Err()
					}
					if transportDead {
						p.evictEntry(entry)
						p.releaseEntry(entry)
						continue
					}
					// Probe timed out without a confirmed transport failure: only evict if no
					// other callers are actively sharing this connection (e.g. stale warm idle
					// connection after sleep); never kill live multiplexed terminals on transient lag.
					entry.mu.Lock()
					soleRef := entry.refCount == 1
					entry.mu.Unlock()
					if soleRef {
						p.evictEntry(entry)
						p.releaseEntry(entry)
						continue
					}
				}
			}
			return &PooledClient{pool: p, entry: entry}, nil
		}

		if inf, ok := p.dialing[fp]; ok {
			p.mu.Unlock()
			select {
			case <-inf.done:
				continue
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}

		inf := &inFlightDial{done: make(chan struct{})}
		p.dialing[fp] = inf
		p.mu.Unlock()

		dialed, err := dialSSHClient(ctx, req, opts)

		p.mu.Lock()
		delete(p.dialing, fp)
		close(inf.done)

		if err != nil {
			p.mu.Unlock()
			return nil, err
		}
		if p.closed {
			p.mu.Unlock()
			dialed.closeAll()
			return nil, errors.New("SSH connection pool is closed")
		}

		entry := &poolEntry{
			fingerprint: fp,
			serverKey:   srvKey,
			dialed:      dialed,
			refCount:    1,
			stopKeep:    make(chan struct{}),
		}
		entry.markAlive()
		p.entries[fp] = entry
		if p.byServer[srvKey] == nil {
			p.byServer[srvKey] = make(map[string]*poolEntry)
		}
		p.byServer[srvKey][fp] = entry
		kaInterval := p.keepaliveInterval
		kaTimeout := p.keepaliveTimeout
		kaMaxMissed := p.keepaliveMaxMissed
		p.mu.Unlock()

		go p.keepaliveLoop(entry, kaInterval, kaTimeout, kaMaxMissed)
		return &PooledClient{pool: p, entry: entry}, nil
	}
}

// ActiveClient returns a ref-counted handle to an existing active connection for serverID without dialing.
func (p *Pool) ActiveClient(serverID string) (*PooledClient, bool) {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return nil, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	set := p.byServer[sid]
	var chosen *poolEntry
	for _, entry := range set {
		entry.mu.Lock()
		isClosed := entry.closed
		refs := entry.refCount
		entry.mu.Unlock()
		if isClosed {
			continue
		}
		if chosen == nil || refs > chosen.refCount || entry.lastAlive().After(chosen.lastAlive()) {
			chosen = entry
		}
	}
	if chosen == nil {
		return nil, false
	}
	chosen.mu.Lock()
	if chosen.closed {
		chosen.mu.Unlock()
		return nil, false
	}
	chosen.refCount++
	if chosen.idleTimer != nil {
		chosen.idleTimer.Stop()
		chosen.idleTimer = nil
	}
	chosen.mu.Unlock()
	return &PooledClient{pool: p, entry: chosen}, true
}

// MeasureRTT measures round-trip latency on the active pooled SSH connection for serverID via keepalive@openssh.com.
func (p *Pool) MeasureRTT(ctx context.Context, serverID string, timeout time.Duration) (int64, error) {
	pc, ok := p.ActiveClient(serverID)
	if !ok {
		return 0, fmt.Errorf("%w: %s", ErrNotConnected, strings.TrimSpace(serverID))
	}
	defer pc.Release()

	rttMs, transportDead, err := pc.entry.probeAlive(ctx, timeout)
	if err != nil {
		// Only invalidate the shared multiplexed *ssh.Client on a genuine SSH transport
		// failure (e.g. EOF / broken pipe / disconnect). Never tear down active terminals
		// on a single probe timeout or caller-cancelled context.
		if transportDead {
			pc.Invalidate()
		}
		return 0, err
	}
	return rttMs, nil
}

// Disconnect closes and removes all pooled SSH connections associated with serverID.
func (p *Pool) Disconnect(serverID string) int {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return 0
	}
	p.mu.Lock()
	set := p.byServer[sid]
	var toClose []*poolEntry
	for fp, entry := range set {
		delete(p.entries, fp)
		toClose = append(toClose, entry)
	}
	delete(p.byServer, sid)
	p.mu.Unlock()

	for _, entry := range toClose {
		entry.closeUnderlying()
	}
	return len(toClose)
}

// ActiveCount returns the total number of live pooled connections (useful for diagnostics and tests).
func (p *Pool) ActiveCount() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.entries)
}

// Close terminates all pooled connections and prevents further acquisitions.
func (p *Pool) Close() {
	p.mu.Lock()
	p.closed = true
	var toClose []*poolEntry
	for _, entry := range p.entries {
		toClose = append(toClose, entry)
	}
	p.entries = make(map[string]*poolEntry)
	p.byServer = make(map[string]map[string]*poolEntry)
	p.mu.Unlock()

	for _, entry := range toClose {
		entry.closeUnderlying()
	}
}

func (p *Pool) releaseEntry(entry *poolEntry) {
	p.mu.Lock()
	ttl := p.idleTTL
	p.mu.Unlock()

	entry.mu.Lock()
	if entry.refCount > 0 {
		entry.refCount--
	}
	shouldStartIdle := entry.refCount == 0 && !entry.closed
	if shouldStartIdle {
		if ttl <= 0 {
			entry.mu.Unlock()
			p.evictEntry(entry)
			return
		}
		if entry.idleTimer != nil {
			entry.idleTimer.Stop()
		}
		entry.idleTimer = time.AfterFunc(ttl, func() {
			entry.mu.Lock()
			stillIdle := entry.refCount == 0 && !entry.closed
			entry.mu.Unlock()
			if stillIdle {
				p.evictEntry(entry)
			}
		})
	}
	entry.mu.Unlock()
}

func (p *Pool) evictEntry(entry *poolEntry) {
	p.mu.Lock()
	if cur, ok := p.entries[entry.fingerprint]; ok && cur == entry {
		delete(p.entries, entry.fingerprint)
	}
	if set := p.byServer[entry.serverKey]; set != nil {
		if cur, ok := set[entry.fingerprint]; ok && cur == entry {
			delete(set, entry.fingerprint)
		}
		if len(set) == 0 {
			delete(p.byServer, entry.serverKey)
		}
	}
	p.mu.Unlock()

	entry.closeUnderlying()
}

func (p *Pool) keepaliveLoop(entry *poolEntry, interval, timeout time.Duration, maxMissed int) {
	if interval <= 0 {
		interval = defaultPoolKeepaliveInterval
	}
	if timeout <= 0 {
		timeout = defaultKeepaliveTimeout
	}
	if maxMissed <= 0 {
		maxMissed = defaultKeepaliveMaxMissed
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	missed := 0
	for {
		select {
		case <-entry.stopKeep:
			return
		case <-ticker.C:
			if last := entry.lastAlive(); !last.IsZero() && time.Since(last) < interval/2 {
				missed = 0
				continue
			}
			probeStart := time.Now()
			_, transportDead, err := entry.probeAlive(context.Background(), timeout)
			if err != nil {
				if transportDead {
					p.evictEntry(entry)
					return
				}
				if entry.lastAlive().After(probeStart) {
					missed = 0
					continue
				}
				missed++
				if missed < maxMissed {
					continue
				}
				p.evictEntry(entry)
				return
			}
			missed = 0
		}
	}
}
