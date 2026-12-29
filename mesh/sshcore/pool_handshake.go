package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/conn/sockopt"
	"sshmon/mesh/proto"

	"golang.org/x/crypto/ssh"
)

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

// TransportHint describes the path for the first hop of one SSH connection.
// It is decided by mesh/conn (Planner) and carried here only so the injected
// Transport can open the right stream.
type TransportHint struct {
	BypassTUN              bool
	EgressMode             proto.EgressMode
	AllowPublicDNSFallback bool
	CanonicalHostKey       string
	PeerNodeID             string
	PeerRoute              string // "" / SUBNET_TCP | HOST_SSH
	DialCommand            string // supplied by the local planner, interpreted by Transport
}

// TransportFunc opens the byte stream for one SSH hop (plain TCP, TCP bound to
// the physical interface, or a Mesh stream). mesh/conn.NetDialer implements it.
type TransportFunc func(ctx context.Context, addr string, hint TransportHint) (net.Conn, error)

func hintFor(req ConnectionRequest) TransportHint {
	return TransportHint{
		BypassTUN:              req.BypassTUN,
		EgressMode:             req.EgressMode,
		AllowPublicDNSFallback: req.AllowPublicDNSFallback,
		CanonicalHostKey:       strings.TrimSpace(req.CanonicalHostKey),
		PeerNodeID:             strings.TrimSpace(req.PeerNodeID),
		PeerRoute:              req.PeerRoute,
		DialCommand:            req.DialCommand,
	}
}

// dialTransport opens the first-hop stream. Without an injected Transport only
// plain TCP is possible; Mesh routes and strict TUN bypass fail closed rather
// than leaking onto the local OS/TUN network.
func dialTransport(ctx context.Context, addr string, timeout time.Duration, hint TransportHint, opts DialOptions) (net.Conn, error) {
	if opts.Transport != nil {
		return opts.Transport(ctx, addr, hint)
	}
	if hint.EgressMode == proto.EgressBypassStrict {
		return nil, bypass.RouteUnavailable(bypass.EgressDirectSSH, "strict TUN bypass requires configured transport", nil)
	}
	if hint.PeerNodeID != "" || IsHostSSHRoute(hint.PeerRoute) || hint.DialCommand != "" {
		return nil, errors.New("route requires a configured transport (mesh/conn.NetDialer)")
	}
	dialer := net.Dialer{
		Timeout: timeout, KeepAlive: 15 * time.Second, Control: sockopt.SSHTransportTCPControl,
	}
	return dialer.DialContext(ctx, "tcp", addr)
}

// handshakeSSH runs one endpoint's SSH handshake inside attempt. The raw
// connection is gated by the attempt: an abort from any callback closes it and
// fails every later write, so no further authentication request is sent.
// Authentication runs only through sched (ClientConfig.AuthCallback, no Auth
// list), and a successful handshake is accepted only when sched attributes it
// and its certificate policy holds (P2-11 B.21 K1-4, K7-1).
func handshakeSSH(
	ctx context.Context,
	attempt *authAttempt,
	rawConn net.Conn,
	addr string,
	username string,
	sched *authScheduler,
	hkCallback ssh.HostKeyCallback,
	timeout time.Duration,
	hasInteractiveBroker bool,
) (*ssh.Client, string, authResult, error) {
	return handshakeSSHWithConfig(new(ssh.ClientConfig), ctx, attempt, rawConn, addr, username, sched, hkCallback, timeout, hasInteractiveBroker)
}

// Keep the actual config observable even on paths where SSH returns no client.
func handshakeSSHWithConfig(
	sshCfg *ssh.ClientConfig,
	ctx context.Context,
	attempt *authAttempt,
	rawConn net.Conn,
	addr string,
	username string,
	sched *authScheduler,
	hkCallback ssh.HostKeyCallback,
	timeout time.Duration,
	hasInteractiveBroker bool,
) (*ssh.Client, string, authResult, error) {
	defer sched.close()
	if err := attempt.advance(attemptAuthenticating); err != nil {
		_ = rawConn.Close()
		return nil, "", authResult{}, classifyHandshakeError(err)
	}
	sniffer := newBannerSniffConn(attempt.gate(rawConn), hasInteractiveBroker)
	if dl, ok := ctx.Deadline(); ok {
		_ = rawConn.SetDeadline(dl)
	} else {
		_ = rawConn.SetDeadline(time.Now().Add(timeout))
	}

	sshTimeout := timeout
	if hasInteractiveBroker && sshTimeout < 3*time.Minute {
		sshTimeout = 3 * time.Minute
	}
	// SSH keeps the host-key callback for rekeying. Retain the verifier,
	// while making the authentication scheduler unreachable after handshake.
	var callback atomic.Pointer[authScheduler]
	callback.Store(sched)
	defer callback.Store(nil)
	*sshCfg = ssh.ClientConfig{
		User: strings.TrimSpace(username),
		AuthCallback: func(c *ssh.ClientAuthContext) (ssh.AuthMethod, error) {
			if active := callback.Load(); active != nil {
				return active.next(c)
			}
			return nil, ErrAttemptAborted
		},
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

	const handshakeCancelGrace = 500 * time.Millisecond
	drain := func(res hsResult) {
		if res.client != nil {
			_ = res.client.Close()
		}
	}

	select {
	case <-ctx.Done():
		// Abort first: it cancels prompts, closes agent sockets and seals the
		// handshake connection so cancellation never blocks on a hung agent.
		attempt.abort(ctx.Err())
		select {
		case res := <-ch:
			drain(res)
		case <-time.After(handshakeCancelGrace):
			go func() { drain(<-ch) }()
		}
		return nil, sniffer.ServerVersion(), authResult{}, ctx.Err()
	case res := <-ch:
		ver := sniffer.ServerVersion()
		if abortErr := attempt.check(); abortErr != nil {
			if res.client != nil {
				_ = res.client.Close()
			}
			_ = rawConn.Close()
			return nil, ver, authResult{}, classifyHandshakeError(abortErr)
		}
		if res.err != nil {
			_ = rawConn.Close()
			return nil, ver, authResult{}, classifyHandshakeError(res.err)
		}
		result, err := sched.finish()
		if err != nil {
			attempt.abort(err)
			_ = res.client.Close()
			_ = rawConn.Close()
			return nil, ver, authResult{}, err
		}
		if ver == "" && res.client != nil {
			ver = string(res.client.ServerVersion())
		}
		return res.client, ver, result, nil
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
		errors.Is(err, ErrAuthRequired) ||
		errors.Is(err, ErrAuthFailed) {
		return err
	}
	msg := err.Error()
	if strings.Contains(msg, "unable to authenticate") || strings.Contains(msg, "no supported methods remain") {
		return fmt.Errorf("%w: %v", ErrAuthFailed, err)
	}
	return err
}
