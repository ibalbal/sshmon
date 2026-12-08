package sshcore

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn/sockopt"

	"golang.org/x/crypto/ssh"
)

const (
	defaultPoolIdleTTL               = 60 * time.Second
	defaultPoolKeepaliveInterval     = 15 * time.Second
	defaultKeepaliveTimeout          = 10 * time.Second
	defaultKeepaliveMaxMissed        = 6 // ~90s grace across transient stalls / heavy interactive AI output
	maxConcurrentHandshakesPerServer = 2
)

var closedSignalChan = func() chan struct{} {
	ch := make(chan struct{})
	close(ch)
	return ch
}()

// bannerSniffConn wraps a net.Conn to capture the server's SSH version banner line (SSH-2.0-...)
// during initial reads without consuming bytes from ssh.NewClientConn.
type bannerSniffConn struct {
	net.Conn
	done        atomic.Bool
	mu          sync.Mutex
	buf         []byte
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
	if n > 0 && !b.done.Load() {
		b.mu.Lock()
		if !b.done.Load() {
			for i := 0; i < n; i++ {
				ch := p[i]
				if ch == '\n' {
					line := strings.TrimSpace(string(b.buf))
					if strings.HasPrefix(line, "SSH-") {
						b.version = line
						b.buf = nil
						if b.clearOnLine {
							_ = b.Conn.SetDeadline(time.Time{})
						}
						b.done.Store(true)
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
	jumpPooled         *PooledClient
	jumpStandalone     *dialedSSH
	serverVersion      string
	hostKeyAlgorithm   string
	hostKeyFingerprint string
	handshakeRTTMs     int
	hasHandshakeRTT    bool
}

func (d *dialedSSH) meshLinkType() string {
	if d == nil {
		return ""
	}
	if p, ok := d.rawConn.(meshLinkTypeProvider); ok {
		if lt := p.MeshLinkType(); lt != "" {
			return lt
		}
	}
	if d.jumpPooled != nil {
		if lt := d.jumpPooled.MeshLinkType(); lt != "" {
			return lt
		}
	}
	if d.jumpStandalone != nil {
		if lt := d.jumpStandalone.meshLinkType(); lt != "" {
			return lt
		}
	}
	return ""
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
	if d.jumpPooled != nil {
		d.jumpPooled.Release()
	}
	if d.jumpStandalone != nil {
		d.jumpStandalone.closeAll()
	}
}

// TransportHint describes the path for the first hop of one SSH connection.
// It is decided by mesh/conn (Planner) and carried here only so the injected
// Transport can open the right stream.
type TransportHint struct {
	BypassTUN  bool
	PeerNodeID string
	PeerRoute  string // "" / SUBNET_TCP | HOST_SSH
	Lane       string // interactive | bulk
}

// TransportFunc opens the byte stream for one SSH hop (plain TCP, TCP bound to
// the physical interface, or a Mesh stream). mesh/conn.NetDialer implements it.
type TransportFunc func(ctx context.Context, addr string, hint TransportHint) (net.Conn, error)

func hintFor(req ConnectionRequest, lane string) TransportHint {
	return TransportHint{
		BypassTUN:  req.BypassTUN,
		PeerNodeID: strings.TrimSpace(req.PeerNodeID),
		PeerRoute:  req.PeerRoute,
		Lane:       NormalizePoolLane(lane),
	}
}

// dialTransport opens the first-hop stream. Without an injected Transport only
// plain TCP is possible; Mesh routes fail closed rather than leaking onto the
// local network.
func dialTransport(ctx context.Context, addr string, timeout time.Duration, hint TransportHint, opts DialOptions) (net.Conn, error) {
	if opts.Transport != nil {
		return opts.Transport(ctx, addr, hint)
	}
	if hint.PeerNodeID != "" || IsHostSSHRoute(hint.PeerRoute) {
		return nil, errors.New("mesh route requires a configured transport (mesh/conn.NetDialer)")
	}
	interactive := NormalizePoolLane(hint.Lane) == PoolLaneInteractive
	dialer := &net.Dialer{Timeout: timeout, KeepAlive: 15 * time.Second}
	if interactive {
		dialer.Control = sockopt.InteractiveTCPControl
	}
	conn, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return nil, err
	}
	if interactive {
		sockopt.ApplyInteractiveTCP(conn)
	}
	return conn, nil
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
		sniffer.mu.Lock()
		sniffer.buf = nil
		sniffer.done.Store(true)
		sniffer.mu.Unlock()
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
		errors.Is(err, ErrHostKeyRevoked) ||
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

func buildUpstreamJumpRequest(req ConnectionRequest, hops []JumpConfig) ConnectionRequest {
	inner := hops[len(hops)-1]
	outer := append([]JumpConfig(nil), hops[:len(hops)-1]...)

	var chainParts []string
	for _, h := range hops {
		chainParts = append(chainParts, canonicalEndpointKey(h.Host, h.Port, h.Username, h.ID))
	}
	if peer := strings.TrimSpace(req.PeerNodeID); peer != "" {
		chainParts = append(chainParts, "peer:"+peer+":"+NormalizePeerRoute(req.PeerRoute))
	}
	sum := sha256.Sum256([]byte(strings.Join(chainParts, "->")))
	jumpSrvID := "jump:" + hex.EncodeToString(sum[:8])
	if id := strings.TrimSpace(inner.ID); id != "" && len(outer) == 0 && strings.TrimSpace(req.PeerNodeID) == "" {
		jumpSrvID = "jump:" + id
	}

	return ConnectionRequest{
		ServerID:        jumpSrvID,
		Host:            inner.Host,
		Port:            inner.Port,
		Username:        inner.Username,
		AuthMethod:      inner.AuthMethod,
		Password:        inner.Password,
		PrivateKeyPath:  inner.PrivateKeyPath,
		IdentityFiles:   inner.IdentityFiles,
		PrivateKeyPEM:   inner.PrivateKeyPEM,
		Passphrase:      inner.Passphrase,
		CertificatePath: inner.CertificatePath,
		CertificatePEM:  inner.CertificatePEM,
		IdentityAgent:   inner.IdentityAgent,
		ExternalKeys:    inner.ExternalKeys,
		KnownHostsPath:  req.KnownHostsPath,
		TimeoutSeconds:  req.TimeoutSeconds,
		BypassTUN:       req.BypassTUN,
		PeerNodeID:      req.PeerNodeID,
		PeerRoute:       req.PeerRoute,
		JumpChain:       outer,
		PoolLane:        PoolLaneInteractive,
	}
}

func dialSSHClient(ctx context.Context, req ConnectionRequest, opts DialOptions) (*dialedSSH, error) {
	return dialSSHClientWithPool(ctx, nil, req, false, nil, strings.TrimSpace(req.ServerID), opts)
}

func dialSSHClientWithPool(
	ctx context.Context,
	pool *Pool,
	req ConnectionRequest,
	isJumpHop bool,
	jumpHop *int,
	promptServerID string,
	opts DialOptions,
) (*dialedSSH, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	hops, err := EffectiveJumpChain(req)
	if err != nil {
		return nil, err
	}

	isHostSSH := IsHostSSHRoute(req.PeerRoute) && len(hops) == 0
	displayHost, khHost, khPort := resolveTargetHostKeyIdentity(req)
	port := normalizePort(req.Port)
	user := strings.TrimSpace(req.Username)
	timeout := normalizeTimeout(req.TimeoutSeconds)
	targetAddr := net.JoinHostPort(displayHost, strconv.Itoa(port))
	handshakeAddr := net.JoinHostPort(khHost, strconv.Itoa(khPort))

	targetAuth, cleanupTargetAuth, err := buildAuthMethods(
		ctx,
		authSpecFromRequest(req, promptServerID, jumpHop, displayHost, port, opts),
		opts.Broker,
		opts.PromptSessionID,
		nil,
		false,
	)
	if err != nil {
		return nil, err
	}
	defer cleanupTargetAuth()

	var (
		rawConn        net.Conn
		jumpPooled     *PooledClient
		jumpStandalone *dialedSSH
	)

	hsStart := time.Now()
	if len(hops) > 0 {
		upstreamReq := buildUpstreamJumpRequest(req, hops)
		hopIdx := len(hops) - 1
		if pool != nil {
			for attempt := 0; attempt < 2; attempt++ {
				jp, jErr := pool.acquireInternal(ctx, upstreamReq, true, &hopIdx, promptServerID, opts)
				if jErr != nil {
					return nil, fmt.Errorf("jump host %s: %w", net.JoinHostPort(strings.TrimSpace(upstreamReq.Host), strconv.Itoa(normalizePort(upstreamReq.Port))), jErr)
				}
				tunnelCtx, cancelTunnel := context.WithTimeout(ctx, timeout)
				c, dErr := jp.Client().DialContext(tunnelCtx, "tcp", targetAddr)
				cancelTunnel()
				if dErr == nil {
					jumpPooled = jp
					rawConn = c
					break
				}
				// If the cached jump transport died just as we dialed through it, evict and retry once.
				if attempt == 0 && (!jp.IsAlive() || errors.Is(dErr, io.EOF) || errors.Is(dErr, net.ErrClosed)) {
					_, dead, _ := jp.entry.probeAlive(ctx, 2*time.Second)
					if dead || !jp.IsAlive() {
						jp.Invalidate()
						continue
					}
				}
				jp.Release()
				return nil, fmt.Errorf("jump tunnel to %s: %w", targetAddr, dErr)
			}
		} else {
			js, jErr := dialSSHClientWithPool(ctx, nil, upstreamReq, true, &hopIdx, promptServerID, opts)
			if jErr != nil {
				return nil, fmt.Errorf("jump host %s: %w", net.JoinHostPort(strings.TrimSpace(upstreamReq.Host), strconv.Itoa(normalizePort(upstreamReq.Port))), jErr)
			}
			tunnelCtx, cancelTunnel := context.WithTimeout(ctx, timeout)
			c, dErr := js.client.DialContext(tunnelCtx, "tcp", targetAddr)
			cancelTunnel()
			if dErr != nil {
				js.closeAll()
				return nil, fmt.Errorf("jump tunnel to %s: %w", targetAddr, dErr)
			}
			jumpStandalone = js
			rawConn = c
		}
	} else {
		dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
		rawConn, err = dialTransport(dialCtx, targetAddr, timeout, hintFor(req, req.PoolLane), opts)
		cancelDial()
		if err != nil {
			if isHostSSH {
				return nil, fmt.Errorf("dial host SSH peer %s: %w", strings.TrimSpace(req.PeerNodeID), err)
			}
			return nil, fmt.Errorf("dial %s: %w", targetAddr, err)
		}
	}

	var seenAlgo, seenFP string
	targetHK := wrapHostKeyCallback(ctx, promptServerID, isJumpHop, jumpHop, khHost, khPort, user, opts, func(algo, fp string) {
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
		if jumpPooled != nil {
			jumpPooled.Release()
		}
		if jumpStandalone != nil {
			jumpStandalone.closeAll()
		}
		return nil, err
	}

	rttMs := int(time.Since(hsStart).Round(time.Millisecond) / time.Millisecond)
	if rttMs < 0 {
		rttMs = 0
	}

	return &dialedSSH{
		client:             client,
		rawConn:            rawConn,
		jumpPooled:         jumpPooled,
		jumpStandalone:     jumpStandalone,
		serverVersion:      serverVer,
		hostKeyAlgorithm:   seenAlgo,
		hostKeyFingerprint: seenFP,
		handshakeRTTMs:     rttMs,
		hasHandshakeRTT:    true,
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

func hashExternalKeys(specs []ExternalKeySpec) string {
	if len(specs) == 0 {
		return ""
	}
	var b strings.Builder
	for _, s := range specs {
		b.WriteString(strings.TrimSpace(s.KeyRef))
		b.WriteByte(':')
		b.WriteString(strings.TrimSpace(s.PublicKey))
		b.WriteByte(':')
		b.WriteString(hashSecret(strings.TrimSpace(s.Certificate)))
		b.WriteByte(';')
	}
	return hashSecret(b.String())
}

func hashIdentityFiles(files []string) string {
	if len(files) == 0 {
		return ""
	}
	expanded := make([]string, 0, len(files))
	for _, f := range files {
		if e := ExpandPath(f); e != "" {
			expanded = append(expanded, e)
		}
	}
	if len(expanded) == 0 {
		return ""
	}
	return hashSecret(strings.Join(expanded, ","))
}

func normalizedServerKey(req ConnectionRequest) string {
	if sid := strings.TrimSpace(req.ServerID); sid != "" {
		return sid
	}
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		return fmt.Sprintf("%s@%s", strings.TrimSpace(req.Username), HostSSHScopeKey(req.PeerNodeID))
	}
	return fmt.Sprintf("%s@%s:%d", strings.TrimSpace(req.Username), strings.ToLower(strings.TrimSpace(req.Host)), normalizePort(req.Port))
}

// ConnectionFingerprint returns a normalized deterministic key identifying one multiplexed SSH transport.
func ConnectionFingerprint(req ConnectionRequest) string {
	return connectionFingerprintInternal(req, false)
}

func connectionFingerprintInternal(req ConnectionRequest, isJumpHop bool) string {
	_, khHost, khPort := resolveTargetHostKeyIdentity(req)
	fpHost := strings.ToLower(strings.TrimSpace(req.Host))
	fpPort := normalizePort(req.Port)
	if IsHostSSHRoute(req.PeerRoute) && !hasAnyJumpHop(req) {
		fpHost = khHost
		fpPort = khPort
	}
	var parts []string
	parts = append(parts,
		"srv="+strings.TrimSpace(req.ServerID),
		"lane="+NormalizePoolLane(req.PoolLane),
		"jumpRole="+strconv.FormatBool(isJumpHop),
		"host="+fpHost,
		"port="+strconv.Itoa(fpPort),
		"user="+strings.TrimSpace(req.Username),
		"auth="+normalizeAuthMethod(req.AuthMethod),
		"kp="+ExpandPath(req.PrivateKeyPath),
		"ifiles="+hashIdentityFiles(req.IdentityFiles),
		"kpem="+hashSecret(strings.TrimSpace(req.PrivateKeyPEM)),
		"pw="+hashSecret(req.Password),
		"certp="+ExpandPath(req.CertificatePath),
		"certpem="+hashSecret(strings.TrimSpace(req.CertificatePEM)),
		"iagent="+ExpandPath(req.IdentityAgent),
		"extk="+hashExternalKeys(req.ExternalKeys),
		"kh="+ExpandPath(req.KnownHostsPath),
		"bypass="+strconv.FormatBool(req.BypassTUN),
		"peer="+strings.TrimSpace(req.PeerNodeID),
		"proute="+NormalizePeerRoute(req.PeerRoute),
	)
	hops, _ := EffectiveJumpChain(req)
	for idx, hop := range hops {
		prefix := fmt.Sprintf("j%d_", idx)
		parts = append(parts,
			prefix+"id="+strings.TrimSpace(hop.ID),
			prefix+"host="+strings.ToLower(strings.TrimSpace(hop.Host)),
			prefix+"port="+strconv.Itoa(normalizePort(hop.Port)),
			prefix+"user="+strings.TrimSpace(hop.Username),
			prefix+"auth="+normalizeAuthMethod(hop.AuthMethod),
			prefix+"kp="+ExpandPath(hop.PrivateKeyPath),
			prefix+"ifiles="+hashIdentityFiles(hop.IdentityFiles),
			prefix+"kpem="+hashSecret(strings.TrimSpace(hop.PrivateKeyPEM)),
			prefix+"pw="+hashSecret(hop.Password),
			prefix+"certp="+ExpandPath(hop.CertificatePath),
			prefix+"certpem="+hashSecret(strings.TrimSpace(hop.CertificatePEM)),
			prefix+"iagent="+ExpandPath(hop.IdentityAgent),
			prefix+"extk="+hashExternalKeys(hop.ExternalKeys),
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
	fingerprint     string
	serverKey       string
	lane            string
	dialed          *dialedSSH
	handshakeRTTMs  int
	hasHandshakeRTT bool

	mu             sync.Mutex
	refCount       int
	idleTimer      *time.Timer
	idleGeneration uint64
	activeProbe    *keepaliveProbe
	closed         bool
	lastAliveNs    atomic.Int64
	stopKeep       chan struct{}
	closedCh       chan struct{}
	closeOnce      sync.Once

	localeMu  sync.Mutex
	localeMap map[string]RemoteLocalePlan
}

func (e *poolEntry) isClosed() bool {
	if e == nil {
		return true
	}
	e.mu.Lock()
	closed := e.closed
	e.mu.Unlock()
	return closed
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
		close(e.closedCh)
		e.dialed.closeAll()
	})
}

// probeAlive runs or coalesces onto a single-flight keepalive@openssh.com probe for this entry.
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
	lastReq     ConnectionRequest
	releaseOnce sync.Once
}

// LastRequest returns a sanitized metadata view of the ConnectionRequest used to acquire this handle
// (preserving non-secret interactive fields such as PreferredLocale and PersistentSessionMode/Name).
func (pc *PooledClient) LastRequest() ConnectionRequest {
	if pc == nil {
		return ConnectionRequest{}
	}
	return pc.lastReq
}

func sanitizeRetainedRequestMeta(req ConnectionRequest) ConnectionRequest {
	return ConnectionRequest{
		ServerID:              req.ServerID,
		Host:                  req.Host,
		Port:                  req.Port,
		Username:              req.Username,
		PoolLane:              req.PoolLane,
		PreferredLocale:       req.PreferredLocale,
		PersistentSessionMode: req.PersistentSessionMode,
		PersistentSessionName: req.PersistentSessionName,
	}
}

// Client returns the underlying multiplexed *ssh.Client.
func (pc *PooledClient) Client() *ssh.Client {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil {
		return nil
	}
	return pc.entry.dialed.client
}

// IsAlive reports whether the underlying pooled SSH transport is still open and un-evicted.
func (pc *PooledClient) IsAlive() bool {
	if pc == nil || pc.entry == nil || pc.entry.dialed == nil || pc.entry.dialed.client == nil {
		return false
	}
	return !pc.entry.isClosed()
}

// Done returns a channel that closes immediately when the underlying SSH transport terminates or is evicted.
func (pc *PooledClient) Done() <-chan struct{} {
	if pc == nil || pc.entry == nil || pc.entry.closedCh == nil {
		return closedSignalChan
	}
	return pc.entry.closedCh
}

// Lane returns the pool lane ("interactive" or "bulk") associated with this handle.
func (pc *PooledClient) Lane() string {
	if pc == nil || pc.entry == nil {
		return PoolLaneInteractive
	}
	return pc.entry.lane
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
	return pc.entry.dialed.meshLinkType()
}

// HandshakeRTTms returns the measured TCP+SSH handshake duration in milliseconds, or -1 if unknown.
func (pc *PooledClient) HandshakeRTTms() int {
	if pc == nil || pc.entry == nil || !pc.entry.hasHandshakeRTT || pc.entry.handshakeRTTMs < 0 {
		return -1
	}
	return pc.entry.handshakeRTTMs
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

// Pool manages ref-counted multiplexed *ssh.Client connections with keepalive, jump pooling, and lane isolation.
type Pool struct {
	mu                 sync.Mutex
	entries            map[string]*poolEntry
	byServer           map[string]map[string]*poolEntry
	dialing            map[string]*inFlightDial
	hsSem              map[string]chan struct{}
	idleTTL            time.Duration
	keepaliveInterval  time.Duration
	keepaliveTimeout   time.Duration
	keepaliveMaxMissed int
	keepalivePaused    atomic.Bool
	probeWakeCh        chan struct{}
	probeSeq           uint64
	closed             bool
}

// NewPool creates a new multiplexed SSH client pool.
func NewPool() *Pool {
	return &Pool{
		entries:            make(map[string]*poolEntry),
		byServer:           make(map[string]map[string]*poolEntry),
		dialing:            make(map[string]*inFlightDial),
		hsSem:              make(map[string]chan struct{}),
		idleTTL:            defaultPoolIdleTTL,
		keepaliveInterval:  defaultPoolKeepaliveInterval,
		keepaliveTimeout:   defaultKeepaliveTimeout,
		keepaliveMaxMissed: defaultKeepaliveMaxMissed,
		probeWakeCh:        make(chan struct{}),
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

// SetKeepalivePaused pauses or resumes background keepalive probing for all pooled entries.
func (p *Pool) SetKeepalivePaused(paused bool) {
	p.mu.Lock()
	prev := p.keepalivePaused.Swap(paused)
	if prev && !paused {
		p.broadcastProbeWakeLocked()
	}
	p.mu.Unlock()
}

// TriggerProbeNow wakes active keepalive loops to execute an immediate liveness probe
// unless keepalive probing is currently paused.
func (p *Pool) TriggerProbeNow() {
	p.mu.Lock()
	if !p.keepalivePaused.Load() {
		p.probeSeq++
		p.broadcastProbeWakeLocked()
	}
	p.mu.Unlock()
}

func (p *Pool) probeWakeState() (<-chan struct{}, uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.probeWakeCh == nil {
		p.probeWakeCh = make(chan struct{})
	}
	return p.probeWakeCh, p.probeSeq
}

func (p *Pool) broadcastProbeWakeLocked() {
	if p.probeWakeCh != nil {
		close(p.probeWakeCh)
	}
	p.probeWakeCh = make(chan struct{})
}

func (p *Pool) handshakeSemFor(srvKey string) chan struct{} {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.hsSem == nil {
		p.hsSem = make(map[string]chan struct{})
	}
	sem := p.hsSem[srvKey]
	if sem == nil {
		sem = make(chan struct{}, maxConcurrentHandshakesPerServer)
		p.hsSem[srvKey] = sem
	}
	return sem
}

func (p *Pool) acquireHandshakeSlot(ctx context.Context, srvKey string) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	sem := p.handshakeSemFor(srvKey)
	select {
	case sem <- struct{}{}:
		return func() { <-sem }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Acquire returns a ref-counted pooled *ssh.Client matching req, dialing if needed and coalescing concurrent dials.
func (p *Pool) Acquire(ctx context.Context, req ConnectionRequest, opts DialOptions) (*PooledClient, error) {
	return p.acquireInternal(ctx, req, false, nil, strings.TrimSpace(req.ServerID), opts)
}

func (p *Pool) acquireInternal(ctx context.Context, req ConnectionRequest, isJumpHop bool, jumpHop *int, promptServerID string, opts DialOptions) (*PooledClient, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	fp := connectionFingerprintInternal(req, isJumpHop)
	srvKey := normalizedServerKey(req)
	lane := NormalizePoolLane(req.PoolLane)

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
					if p.evictAfterProbeTimeout(entry) {
						p.releaseEntry(entry)
						continue
					}
				}
			}
			return &PooledClient{pool: p, entry: entry, lastReq: sanitizeRetainedRequestMeta(req)}, nil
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

		releaseSlot, slotErr := p.acquireHandshakeSlot(ctx, srvKey)
		if slotErr != nil {
			p.mu.Lock()
			delete(p.dialing, fp)
			close(inf.done)
			p.mu.Unlock()
			return nil, slotErr
		}

		p.mu.Lock()
		poolClosed := p.closed
		if poolClosed {
			delete(p.dialing, fp)
			close(inf.done)
		}
		p.mu.Unlock()
		if poolClosed {
			releaseSlot()
			return nil, errors.New("SSH connection pool is closed")
		}

		dialed, err := dialSSHClientWithPool(ctx, p, req, isJumpHop, jumpHop, promptServerID, opts)
		releaseSlot()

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

		hsRTT := -1
		hasHSRTT := false
		if dialed != nil && dialed.hasHandshakeRTT && dialed.handshakeRTTMs >= 0 {
			hsRTT = dialed.handshakeRTTMs
			hasHSRTT = true
		}
		entry := &poolEntry{
			fingerprint:     fp,
			serverKey:       srvKey,
			lane:            lane,
			dialed:          dialed,
			handshakeRTTMs:  hsRTT,
			hasHandshakeRTT: hasHSRTT,
			refCount:        1,
			stopKeep:        make(chan struct{}),
			closedCh:        make(chan struct{}),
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
		initProbeSeq := p.probeSeq
		p.mu.Unlock()

		// Evict immediately when the underlying SSH mux closes so IsAlive() and Done() are real-time.
		go func(e *poolEntry, c *ssh.Client) {
			if c != nil {
				_ = c.Wait()
			}
			p.evictEntry(e)
		}(entry, dialed.client)

		go p.keepaliveLoop(entry, kaInterval, kaTimeout, kaMaxMissed, initProbeSeq)
		return &PooledClient{pool: p, entry: entry, lastReq: sanitizeRetainedRequestMeta(req)}, nil
	}
}

// ActiveClient returns a ref-counted handle to an existing active connection for serverID without dialing,
// preferring latency-sensitive interactive lane connections over bulk SFTP connections.
func (p *Pool) ActiveClient(serverID string) (*PooledClient, bool) {
	return p.activeClientWithFingerprint(serverID, "")
}

func (p *Pool) activeClientWithFingerprint(serverID, fingerprint string) (*PooledClient, bool) {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return nil, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	set := p.byServer[sid]
	var chosen *poolEntry
	chosenRefs := 0
	for key, entry := range set {
		if fingerprint != "" && key != fingerprint {
			continue
		}
		entry.mu.Lock()
		isClosed := entry.closed
		refs := entry.refCount
		entry.mu.Unlock()
		if isClosed {
			continue
		}
		if chosen == nil {
			chosen = entry
			chosenRefs = refs
			continue
		}
		// Prefer interactive lane over bulk lane.
		if entry.lane == PoolLaneInteractive && chosen.lane != PoolLaneInteractive {
			chosen = entry
			chosenRefs = refs
			continue
		}
		if entry.lane != PoolLaneInteractive && chosen.lane == PoolLaneInteractive {
			continue
		}
		if refs > chosenRefs || entry.lastAlive().After(chosen.lastAlive()) {
			chosen = entry
			chosenRefs = refs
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
		if transportDead {
			pc.Invalidate()
		}
		return 0, err
	}
	return rttMs, nil
}

// EvictIdle closes and removes only unreferenced (refCount == 0) pooled SSH connections
// associated with serverID, leaving active sessions untouched.
func (p *Pool) EvictIdle(serverID string) int {
	sid := strings.TrimSpace(serverID)
	if sid == "" {
		return 0
	}
	p.mu.Lock()
	set := p.byServer[sid]
	var toClose []*poolEntry
	for _, entry := range set {
		entry.mu.Lock()
		idle := entry.refCount == 0 && !entry.closed
		if idle {
			p.removeEntryLocked(entry)
			toClose = append(toClose, entry)
		}
		entry.mu.Unlock()
	}
	p.mu.Unlock()

	for _, entry := range toClose {
		entry.closeUnderlying()
	}
	return len(toClose)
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
	entry.mu.Lock()
	if entry.refCount > 0 {
		entry.refCount--
	}
	idle := entry.refCount == 0 && !entry.closed && p.entries[entry.fingerprint] == entry
	closeNow := idle && p.idleTTL == 0
	if closeNow {
		p.removeEntryLocked(entry)
	} else if idle {
		if entry.idleTimer != nil {
			entry.idleTimer.Stop()
		}
		entry.idleGeneration++
		generation := entry.idleGeneration
		entry.idleTimer = time.AfterFunc(p.idleTTL, func() {
			p.expireIdleEntry(entry, generation)
		})
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if closeNow {
		entry.closeUnderlying()
	}
}

func (p *Pool) expireIdleEntry(entry *poolEntry, generation uint64) {
	p.mu.Lock()
	entry.mu.Lock()
	// A stopped timer may already be running. Only the current idle period can expire the entry.
	expired := entry.refCount == 0 && entry.idleGeneration == generation && p.entries[entry.fingerprint] == entry
	if expired {
		p.removeEntryLocked(entry)
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if expired {
		entry.closeUnderlying()
	}
}

func (p *Pool) evictAfterProbeTimeout(entry *poolEntry) bool {
	p.mu.Lock()
	entry.mu.Lock()
	// A timeout alone only warrants eviction while the probing caller is the sole borrower.
	unshared := entry.refCount == 1 && p.entries[entry.fingerprint] == entry
	if unshared {
		p.removeEntryLocked(entry)
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if unshared {
		entry.closeUnderlying()
	}
	return unshared
}

func (p *Pool) evictEntry(entry *poolEntry) {
	p.mu.Lock()
	p.removeEntryLocked(entry)
	p.mu.Unlock()

	entry.closeUnderlying()
}

// removeEntryLocked detaches the connection from both indexes while p.mu is held.
// Close the transport after unlocking because it may release an upstream jump lease.
func (p *Pool) removeEntryLocked(entry *poolEntry) {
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
}

func (p *Pool) keepaliveLoop(entry *poolEntry, interval, timeout time.Duration, maxMissed int, lastProbeSeq uint64) {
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
	wasPaused := false
	for {
		if p.keepalivePaused.Load() {
			wake, seq := p.probeWakeState()
			lastProbeSeq = seq
			if p.keepalivePaused.Load() {
				wasPaused = true
				select {
				case <-entry.stopKeep:
					return
				case <-wake:
				}
				continue
			}
		}
		if wasPaused {
			ticker.Reset(interval)
			wasPaused = false
		}

		wake, seq := p.probeWakeState()
		if p.keepalivePaused.Load() {
			continue
		}
		forced := false
		if seq != lastProbeSeq {
			lastProbeSeq = seq
			forced = true
		} else {
			select {
			case <-entry.stopKeep:
				return
			case <-wake:
				if p.keepalivePaused.Load() {
					continue
				}
				_, curSeq := p.probeWakeState()
				if curSeq == lastProbeSeq {
					continue
				}
				lastProbeSeq = curSeq
				forced = true
			case <-ticker.C:
				if p.keepalivePaused.Load() {
					continue
				}
			}
		}

		if !forced {
			if last := entry.lastAlive(); !last.IsZero() && time.Since(last) < interval/2 {
				missed = 0
				continue
			}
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
