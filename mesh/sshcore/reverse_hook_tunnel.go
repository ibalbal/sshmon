package sshcore

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	defaultReverseHookMaxConns    = 16
	maxReverseHookMaxConns        = 128
	defaultReverseHookDialTimeout = 5 * time.Second
	defaultReverseHookIdleTimeout = 6 * time.Minute // exceeds 5m default blocking approval TTL
	defaultReverseHookBindHost    = "127.0.0.1"
	reverseHookCopyBufSize        = 32 * 1024
)

var (
	// ErrReverseForwardUnsupported signals that the remote sshd rejected SSH -R
	// tcpip-forward (e.g. AllowTcpForwarding=no). Callers should degrade to L3 screen probe.
	ErrReverseForwardUnsupported = errors.New("remote ssh server does not support reverse tcpip-forward")
	// ErrNonLoopbackHookTarget signals that a requested local hook or remote bind address
	// is not a strict numeric loopback address (127.0.0.1 or [::1]).
	ErrNonLoopbackHookTarget = errors.New("hook tunnel address must be strictly loopback (127.0.0.1 or [::1])")

	loopbackIPv4 = netip.MustParseAddr("127.0.0.1")
	loopbackIPv6 = netip.MustParseAddr("::1")
)

// ReverseHookTunnelOptions configures a Tier 1 SSH -R reverse hook approval tunnel (N9).
type ReverseHookTunnelOptions struct {
	// MaxConcurrentConns caps simultaneously forwarded hook HTTP connections (default 16, max 128).
	MaxConcurrentConns int
	// DialTimeout bounds dialing the local airtty-netd hook listener (default 5s).
	DialTimeout time.Duration
	// IdleTimeout bounds inactivity on a forwarded connection before closing it (default 6m).
	IdleTimeout time.Duration
	// RemoteBindHost restricts the remote listen address; must be "127.0.0.1" (default) or "::1".
	RemoteBindHost string
	// LocalDial optionally overrides dialing localHookAddr (used by offline unit tests).
	LocalDial func(ctx context.Context, network, address string) (net.Conn, error)
}

// reverseTCPListener captures the minimal subset of *ssh.Client needed for SSH -R.
type reverseTCPListener interface {
	Listen(network, address string) (net.Listener, error)
}

// ReverseHookTunnel forwards an ephemeral remote loopback TCP port opened via
// SSH -R (`tcpip-forward`) strictly to the local airtty-netd hook listener.
type ReverseHookTunnel struct {
	// RemoteEndpoint is the remote loopback URL exported as AIRTTY_HOOK_ENDPOINT (e.g. http://127.0.0.1:43210).
	RemoteEndpoint string
	// RemoteAddr is the remote bound host:port string.
	RemoteAddr string
	// LocalHookAddr is the validated local loopback host:port target.
	LocalHookAddr string

	ln          net.Listener
	dialTimeout time.Duration
	idleTimeout time.Duration
	dialFn      func(ctx context.Context, network, address string) (net.Conn, error)
	sem         chan struct{}

	ctx       context.Context
	cancel    context.CancelFunc
	done      chan struct{}
	closeOnce sync.Once
	wg        sync.WaitGroup

	mu          sync.Mutex
	activePairs map[net.Conn]struct{}

	activeConns   atomic.Int64
	totalConns    atomic.Int64
	rejectedConns atomic.Int64
}

// ValidateLoopbackHookAddr enforces that addr is strictly a numeric loopback
// host:port (`127.0.0.1:<port>` or `[::1]:<port>`) with port in 1..65535.
// Hostnames (including "localhost"), wildcard addresses, IPv4-mapped IPv6
// literals, URLs, and port 0 are rejected fail-closed.
func ValidateLoopbackHookAddr(addr string) (string, error) {
	trimmed := strings.TrimSpace(addr)
	if trimmed == "" || strings.Contains(trimmed, "://") || strings.ContainsAny(trimmed, "\x00\r\n \t/") {
		return "", fmt.Errorf("%w: %q", ErrNonLoopbackHookTarget, addr)
	}
	host, portStr, err := net.SplitHostPort(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: %q: %v", ErrNonLoopbackHookTarget, addr, err)
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || ip.Is4In6() || (ip != loopbackIPv4 && ip != loopbackIPv6) {
		return "", fmt.Errorf("%w: %q", ErrNonLoopbackHookTarget, addr)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port <= 0 || port > 65535 {
		return "", fmt.Errorf("%w: invalid port in %q", ErrNonLoopbackHookTarget, addr)
	}
	return net.JoinHostPort(ip.String(), strconv.Itoa(port)), nil
}

func validateRemoteBindHost(host string) (string, error) {
	h := strings.TrimSpace(host)
	if h == "" {
		return defaultReverseHookBindHost, nil
	}
	hasLeft := strings.HasPrefix(h, "[")
	hasRight := strings.HasSuffix(h, "]")
	if hasLeft != hasRight {
		return "", fmt.Errorf("%w: mismatched brackets in remoteBindHost %q", ErrNonLoopbackHookTarget, host)
	}
	if hasLeft && hasRight {
		h = h[1 : len(h)-1]
	}
	ip, err := netip.ParseAddr(h)
	if err != nil || ip.Is4In6() || ip.Zone() != "" || (ip != loopbackIPv4 && ip != loopbackIPv6) {
		return "", fmt.Errorf("%w: remoteBindHost %q", ErrNonLoopbackHookTarget, host)
	}
	return ip.String(), nil
}

// OpenReverseHookTunnel requests an ephemeral SSH -R loopback listener
// (`127.0.0.1:0` by default) on client and forwards accepted connections ONLY
// to localHookAddr (strictly validated as `127.0.0.1:<port>` or `[::1]:<port>`).
//
// When remote sshd rejects tcpip-forward (e.g. AllowTcpForwarding no), the
// returned error wraps ErrReverseForwardUnsupported so callers can fall back
// cleanly to L3 screen probing.
func OpenReverseHookTunnel(ctx context.Context, client *ssh.Client, localHookAddr string, opts ReverseHookTunnelOptions) (*ReverseHookTunnel, error) {
	if client == nil {
		return nil, ErrNotConnected
	}
	return openReverseHookTunnelWith(ctx, client, localHookAddr, opts)
}

func openReverseHookTunnelWith(ctx context.Context, remote reverseTCPListener, localHookAddr string, opts ReverseHookTunnelOptions) (*ReverseHookTunnel, error) {
	if remote == nil {
		return nil, ErrNotConnected
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	normalizedLocal, err := ValidateLoopbackHookAddr(localHookAddr)
	if err != nil {
		return nil, err
	}
	bindHost, err := validateRemoteBindHost(opts.RemoteBindHost)
	if err != nil {
		return nil, err
	}

	maxConns := opts.MaxConcurrentConns
	if maxConns <= 0 {
		maxConns = defaultReverseHookMaxConns
	}
	if maxConns > maxReverseHookMaxConns {
		maxConns = maxReverseHookMaxConns
	}
	dialTimeout := opts.DialTimeout
	if dialTimeout <= 0 {
		dialTimeout = defaultReverseHookDialTimeout
	}
	idleTimeout := opts.IdleTimeout
	if idleTimeout <= 0 {
		idleTimeout = defaultReverseHookIdleTimeout
	}

	dialFn := opts.LocalDial
	if dialFn == nil {
		d := &net.Dialer{Timeout: dialTimeout, KeepAlive: 30 * time.Second}
		dialFn = d.DialContext
	}

	bindAddr := net.JoinHostPort(bindHost, "0")
	type listenResult struct {
		ln  net.Listener
		err error
	}
	ch := make(chan listenResult, 1)
	go func() {
		ln, lerr := remote.Listen("tcp", bindAddr)
		ch <- listenResult{ln: ln, err: lerr}
	}()

	var ln net.Listener
	select {
	case <-ctx.Done():
		go func() {
			if r := <-ch; r.ln != nil {
				_ = r.ln.Close()
			}
		}()
		return nil, ctx.Err()
	case r := <-ch:
		if r.err != nil {
			return nil, classifyReverseListenError(r.err)
		}
		ln = r.ln
	}

	if ln == nil || ln.Addr() == nil {
		if ln != nil {
			_ = ln.Close()
		}
		return nil, fmt.Errorf("%w: remote listener returned nil address", ErrReverseForwardUnsupported)
	}

	remoteAddrStr := strings.TrimSpace(ln.Addr().String())
	rHost, rPortStr, err := net.SplitHostPort(remoteAddrStr)
	if err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("parse remote forward address %q: %w", remoteAddrStr, err)
	}
	rPort, err := strconv.Atoi(rPortStr)
	if err != nil || rPort <= 0 || rPort > 65535 {
		_ = ln.Close()
		return nil, fmt.Errorf("invalid remote ephemeral port in %q", remoteAddrStr)
	}
	if rHost == "" {
		_ = ln.Close()
		return nil, fmt.Errorf("%w: remote listener returned wildcard host in %q", ErrNonLoopbackHookTarget, remoteAddrStr)
	}
	rip, perr := netip.ParseAddr(strings.Trim(rHost, "[]"))
	if perr != nil || rip.Is4In6() || rip.Zone() != "" || (rip != loopbackIPv4 && rip != loopbackIPv6) {
		_ = ln.Close()
		return nil, fmt.Errorf("%w: remote listener bound non-loopback address %q", ErrNonLoopbackHookTarget, remoteAddrStr)
	}
	bindHost = rip.String()
	canonicalRemote := net.JoinHostPort(bindHost, strconv.Itoa(rPort))

	tCtx, cancel := context.WithCancel(ctx)
	t := &ReverseHookTunnel{
		RemoteEndpoint: "http://" + canonicalRemote,
		RemoteAddr:     canonicalRemote,
		LocalHookAddr:  normalizedLocal,
		ln:             ln,
		dialTimeout:    dialTimeout,
		idleTimeout:    idleTimeout,
		dialFn:         dialFn,
		sem:            make(chan struct{}, maxConns),
		ctx:            tCtx,
		cancel:         cancel,
		done:           make(chan struct{}),
		activePairs:    make(map[net.Conn]struct{}),
	}

	// Shut down listener automatically if parent context is canceled.
	t.wg.Add(1)
	go func() {
		defer t.wg.Done()
		<-t.ctx.Done()
		_ = t.ln.Close()
		t.closeAllActiveConns()
	}()

	t.wg.Add(1)
	go t.acceptLoop()

	return t, nil
}

func classifyReverseListenError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return err
	}
	lower := strings.ToLower(err.Error())
	for _, transportMarker := range []string{
		"use of closed",
		"connection reset",
		"broken pipe",
		"eof",
		"handshake failed",
		"disconnect",
	} {
		if strings.Contains(lower, transportMarker) {
			return fmt.Errorf("reverse hook tunnel listen failed: %w", err)
		}
	}
	for _, deniedMarker := range []string{
		"tcpip-forward request denied",
		"request denied",
		"request rejected",
		"administratively prohibited",
		"forwarding disabled",
		"allowtcpforwarding",
		"not permitted",
		"not allowed",
		"unsupported",
		"prohibited",
		"tcpip-forward",
	} {
		if strings.Contains(lower, deniedMarker) {
			return fmt.Errorf("%w: %v", ErrReverseForwardUnsupported, err)
		}
	}
	return fmt.Errorf("reverse hook tunnel listen failed: %w", err)
}

func (t *ReverseHookTunnel) acceptLoop() {
	defer t.wg.Done()
	defer close(t.done)
	defer t.cancel()

	for {
		remoteConn, err := t.ln.Accept()
		if err != nil {
			return
		}
		if t.ctx.Err() != nil {
			_ = remoteConn.Close()
			return
		}
		select {
		case t.sem <- struct{}{}:
		default:
			t.rejectedConns.Add(1)
			_ = remoteConn.Close()
			continue
		}

		t.totalConns.Add(1)
		t.activeConns.Add(1)
		t.wg.Add(1)
		go func(rc net.Conn) {
			defer t.wg.Done()
			defer func() { <-t.sem }()
			defer t.activeConns.Add(-1)
			t.handleConn(rc)
		}(remoteConn)
	}
}

func (t *ReverseHookTunnel) handleConn(remoteConn net.Conn) {
	t.trackConn(remoteConn)
	defer t.untrackAndClose(remoteConn)

	dialCtx, cancel := context.WithTimeout(t.ctx, t.dialTimeout)
	localConn, err := t.dialFn(dialCtx, "tcp", t.LocalHookAddr)
	cancel()
	if err != nil {
		return
	}
	t.trackConn(localConn)
	defer t.untrackAndClose(localConn)

	if t.ctx.Err() != nil {
		return
	}

	// Explicit idle watchdog: golang.org/x/crypto/ssh *chanConn implements
	// CloseWrite() while returning "deadline not supported" from SetDeadline.
	// Without a timer watchdog, half-open remote streams could hold sem slots forever.
	var wdMu sync.Mutex
	var wdTimer *time.Timer
	wdStopped := false
	if t.idleTimeout > 0 {
		wdTimer = time.AfterFunc(t.idleTimeout, func() {
			_ = remoteConn.Close()
			_ = localConn.Close()
		})
	}
	defer func() {
		wdMu.Lock()
		wdStopped = true
		if wdTimer != nil {
			wdTimer.Stop()
		}
		wdMu.Unlock()
	}()

	touch := func() {
		if t.idleTimeout <= 0 {
			return
		}
		wdMu.Lock()
		if !wdStopped && wdTimer != nil {
			wdTimer.Reset(t.idleTimeout)
		}
		wdMu.Unlock()
		deadline := time.Now().Add(t.idleTimeout)
		_ = remoteConn.SetDeadline(deadline)
		_ = localConn.SetDeadline(deadline)
	}
	touch()

	var relayWG sync.WaitGroup
	relayWG.Add(2)
	pipe := func(dst, src net.Conn) {
		defer relayWG.Done()
		buf := make([]byte, reverseHookCopyBufSize)
		for {
			n, rerr := src.Read(buf)
			if n > 0 {
				touch()
				if _, werr := writeFull(dst, buf[:n]); werr != nil {
					_ = dst.Close()
					_ = src.Close()
					return
				}
				touch()
			}
			if rerr != nil {
				if errors.Is(rerr, io.EOF) {
					if cw, ok := dst.(interface{ CloseWrite() error }); ok {
						if cw.CloseWrite() == nil {
							return
						}
					}
				}
				_ = dst.Close()
				_ = src.Close()
				return
			}
		}
	}
	go pipe(localConn, remoteConn)
	go pipe(remoteConn, localConn)
	relayWG.Wait()
}

func writeFull(w io.Writer, p []byte) (int, error) {
	total := 0
	for total < len(p) {
		n, err := w.Write(p[total:])
		total += n
		if err != nil {
			return total, err
		}
		if n == 0 {
			return total, io.ErrShortWrite
		}
	}
	return total, nil
}

func (t *ReverseHookTunnel) trackConn(c net.Conn) {
	t.mu.Lock()
	t.activePairs[c] = struct{}{}
	closed := t.ctx.Err() != nil
	t.mu.Unlock()
	if closed {
		_ = c.Close()
	}
}

func (t *ReverseHookTunnel) untrackAndClose(c net.Conn) {
	t.mu.Lock()
	delete(t.activePairs, c)
	t.mu.Unlock()
	_ = c.Close()
}

func (t *ReverseHookTunnel) closeAllActiveConns() {
	t.mu.Lock()
	conns := make([]net.Conn, 0, len(t.activePairs))
	for c := range t.activePairs {
		conns = append(conns, c)
	}
	t.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

// ActiveConns returns the current number of active forwarded hook connections.
func (t *ReverseHookTunnel) ActiveConns() int {
	if t == nil {
		return 0
	}
	return int(t.activeConns.Load())
}

// TotalConns returns the cumulative number of accepted hook connections.
func (t *ReverseHookTunnel) TotalConns() int64 {
	if t == nil {
		return 0
	}
	return t.totalConns.Load()
}

// RejectedConns returns the count of excess connections dropped due to MaxConcurrentConns.
func (t *ReverseHookTunnel) RejectedConns() int64 {
	if t == nil {
		return 0
	}
	return t.rejectedConns.Load()
}

// Done is closed when the tunnel accept loop exits.
func (t *ReverseHookTunnel) Done() <-chan struct{} {
	return t.done
}

// Close idempotently terminates the remote SSH -R listener, closes all active
// forwarded streams, and waits for all background goroutines to exit.
func (t *ReverseHookTunnel) Close() error {
	if t == nil {
		return nil
	}
	var closeErr error
	t.closeOnce.Do(func() {
		t.cancel()
		closeErr = t.ln.Close()
		t.closeAllActiveConns()
	})
	t.wg.Wait()
	if errors.Is(closeErr, net.ErrClosed) {
		return nil
	}
	return closeErr
}
