package sshcore

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"testing"
	"time"
)

type mockAddr string

func (a mockAddr) Network() string { return "tcp" }
func (a mockAddr) String() string  { return string(a) }

type pipeListener struct {
	addr   net.Addr
	conns  chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newPipeListener(addr string) *pipeListener {
	return &pipeListener{
		addr:   mockAddr(addr),
		conns:  make(chan net.Conn, 16),
		closed: make(chan struct{}),
	}
}

func (l *pipeListener) Accept() (net.Conn, error) {
	select {
	case <-l.closed:
		return nil, net.ErrClosed
	case c := <-l.conns:
		return c, nil
	}
}

func (l *pipeListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *pipeListener) Addr() net.Addr { return l.addr }

func (l *pipeListener) inject(c net.Conn) bool {
	select {
	case <-l.closed:
		return false
	case l.conns <- c:
		return true
	}
}

type mockReverseSSHClient struct {
	listenFn func(network, address string) (net.Listener, error)
}

func (m mockReverseSSHClient) Listen(network, address string) (net.Listener, error) {
	return m.listenFn(network, address)
}

func TestReverseHookTunnelLoopbackValidation(t *testing.T) {
	valid := []struct {
		in   string
		want string
	}{
		{"127.0.0.1:41234", "127.0.0.1:41234"},
		{"[::1]:41234", "[::1]:41234"},
		{"[0:0:0:0:0:0:0:1]:8080", "[::1]:8080"},
	}
	for _, tc := range valid {
		got, err := ValidateLoopbackHookAddr(tc.in)
		if err != nil || got != tc.want {
			t.Fatalf("ValidateLoopbackHookAddr(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}

	invalid := []string{
		"",
		"localhost:41234",
		"0.0.0.0:41234",
		"[::]:41234",
		"192.168.1.10:41234",
		"10.0.0.1:41234",
		"127.0.0.2:41234",
		"[::ffff:127.0.0.1]:41234",
		"example.com:443",
		"127.0.0.1:0",
		"127.0.0.1:70000",
		"http://127.0.0.1:41234",
		"127.0.0.1",
	}
	for _, addr := range invalid {
		if _, err := ValidateLoopbackHookAddr(addr); !errors.Is(err, ErrNonLoopbackHookTarget) {
			t.Errorf("ValidateLoopbackHookAddr(%q) expected ErrNonLoopbackHookTarget, got %v", addr, err)
		}
	}

	// Nil *ssh.Client returns ErrNotConnected.
	if _, err := OpenReverseHookTunnel(context.Background(), nil, "127.0.0.1:41234", ReverseHookTunnelOptions{}); !errors.Is(err, ErrNotConnected) {
		t.Fatalf("expected ErrNotConnected for nil ssh.Client, got %v", err)
	}

	// Non-loopback RemoteBindHost rejected before Listen is invoked.
	called := false
	mock := mockReverseSSHClient{listenFn: func(network, address string) (net.Listener, error) {
		called = true
		return newPipeListener("127.0.0.1:50000"), nil
	}}
	if _, err := openReverseHookTunnelWith(context.Background(), mock, "127.0.0.1:41234", ReverseHookTunnelOptions{
		RemoteBindHost: "0.0.0.0",
	}); !errors.Is(err, ErrNonLoopbackHookTarget) {
		t.Fatalf("expected ErrNonLoopbackHookTarget for RemoteBindHost=0.0.0.0, got %v", err)
	}
	if called {
		t.Fatal("Listen must not be called when RemoteBindHost is non-loopback")
	}

	// Non-loopback address returned by remote sshd (e.g. GatewayPorts forced) is closed and rejected.
	badLn := newPipeListener("0.0.0.0:50001")
	mockBad := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
		return badLn, nil
	}}
	if _, err := openReverseHookTunnelWith(context.Background(), mockBad, "127.0.0.1:41234", ReverseHookTunnelOptions{}); !errors.Is(err, ErrNonLoopbackHookTarget) {
		t.Fatalf("expected ErrNonLoopbackHookTarget for remote listener 0.0.0.0:50001, got %v", err)
	}
	select {
	case <-badLn.closed:
	default:
		t.Fatal("expected non-loopback remote listener to be closed on rejection")
	}
}

func TestReverseHookTunnelUnsupportedSentinel(t *testing.T) {
	unsupportedErrs := []error{
		errors.New("ssh: tcpip-forward request denied by peer"),
		errors.New("administratively prohibited"),
		errors.New("AllowTcpForwarding disabled"),
	}
	for _, rawErr := range unsupportedErrs {
		mock := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
			return nil, rawErr
		}}
		_, err := openReverseHookTunnelWith(context.Background(), mock, "127.0.0.1:41234", ReverseHookTunnelOptions{})
		if !errors.Is(err, ErrReverseForwardUnsupported) {
			t.Fatalf("expected ErrReverseForwardUnsupported for %q, got %v", rawErr, err)
		}
	}

	// Transport failures must NOT be misclassified as ErrReverseForwardUnsupported.
	transportErrs := []error{
		io.EOF,
		errors.New("read tcp: connection reset by peer"),
		context.Canceled,
	}
	for _, rawErr := range transportErrs {
		mock := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
			return nil, rawErr
		}}
		_, err := openReverseHookTunnelWith(context.Background(), mock, "127.0.0.1:41234", ReverseHookTunnelOptions{})
		if errors.Is(err, ErrReverseForwardUnsupported) {
			t.Fatalf("did not expect ErrReverseForwardUnsupported for %q, got %v", rawErr, err)
		}
	}
}

func TestReverseHookTunnelForwardsBidirectionallyViaPipes(t *testing.T) {
	ln := newPipeListener("127.0.0.1:51234")
	var gotNetwork, gotBindAddr, gotDialAddr string
	mock := mockReverseSSHClient{listenFn: func(network, address string) (net.Listener, error) {
		gotNetwork = network
		gotBindAddr = address
		return ln, nil
	}}

	localServerSide := make(chan net.Conn, 1)
	tunnel, err := openReverseHookTunnelWith(context.Background(), mock, "127.0.0.1:41234", ReverseHookTunnelOptions{
		MaxConcurrentConns: 4,
		IdleTimeout:        2 * time.Second,
		LocalDial: func(ctx context.Context, network, address string) (net.Conn, error) {
			gotDialAddr = address
			c1, c2 := net.Pipe()
			localServerSide <- c2
			return c1, nil
		},
	})
	if err != nil {
		t.Fatalf("openReverseHookTunnelWith failed: %v", err)
	}
	defer tunnel.Close()

	if gotNetwork != "tcp" || gotBindAddr != "127.0.0.1:0" {
		t.Fatalf("expected Listen(tcp, 127.0.0.1:0), got (%q, %q)", gotNetwork, gotBindAddr)
	}
	if tunnel.RemoteEndpoint != "http://127.0.0.1:51234" {
		t.Fatalf("unexpected RemoteEndpoint: %q", tunnel.RemoteEndpoint)
	}

	// Simulate an incoming SSH -R channel from remote hook-bridge.
	remoteClient, remoteAccepted := net.Pipe()
	defer remoteClient.Close()
	if !ln.inject(remoteAccepted) {
		t.Fatal("failed to inject remote connection")
	}

	var localSrv net.Conn
	select {
	case localSrv = <-localServerSide:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for local dial")
	}
	defer localSrv.Close()

	if gotDialAddr != "127.0.0.1:41234" {
		t.Fatalf("expected dial to 127.0.0.1:41234, got %q", gotDialAddr)
	}

	reqPayload := []byte("POST /v1/approvals/wait HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n{}")
	respPayload := []byte("HTTP/1.1 200 OK\r\nContent-Length: 14\r\n\r\n{\"allow\":true}")

	errCh := make(chan error, 1)
	go func() {
		buf := make([]byte, len(reqPayload))
		if _, err := io.ReadFull(localSrv, buf); err != nil {
			errCh <- err
			return
		}
		if !bytes.Equal(buf, reqPayload) {
			errCh <- errors.New("request payload mismatch")
			return
		}
		_, err := localSrv.Write(respPayload)
		errCh <- err
	}()

	if _, err := remoteClient.Write(reqPayload); err != nil {
		t.Fatalf("write remote request: %v", err)
	}
	gotResp := make([]byte, len(respPayload))
	if _, err := io.ReadFull(remoteClient, gotResp); err != nil {
		t.Fatalf("read remote response: %v", err)
	}
	if !bytes.Equal(gotResp, respPayload) {
		t.Fatalf("response mismatch: got %q", string(gotResp))
	}
	if err := <-errCh; err != nil {
		t.Fatalf("local server goroutine error: %v", err)
	}
	_ = remoteClient.Close()
	_ = localSrv.Close()

	// Idempotent Close.
	if err := tunnel.Close(); err != nil {
		t.Fatalf("first Close failed: %v", err)
	}
	if err := tunnel.Close(); err != nil {
		t.Fatalf("second Close failed: %v", err)
	}
	if tunnel.TotalConns() != 1 {
		t.Fatalf("expected TotalConns=1, got %d", tunnel.TotalConns())
	}
}

func TestReverseHookTunnelBoundedConcurrencyAndIdleTimeout(t *testing.T) {
	ln := newPipeListener("127.0.0.1:52000")
	mock := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
		return ln, nil
	}}

	entered := make(chan struct{}, 4)
	release := make(chan struct{})
	tunnel, err := openReverseHookTunnelWith(context.Background(), mock, "[::1]:41234", ReverseHookTunnelOptions{
		MaxConcurrentConns: 2,
		IdleTimeout:        80 * time.Millisecond,
		LocalDial: func(ctx context.Context, network, address string) (net.Conn, error) {
			c1, c2 := net.Pipe()
			entered <- struct{}{}
			go func() {
				<-release
				_ = c2.Close()
			}()
			return c1, nil
		},
	})
	if err != nil {
		t.Fatalf("openReverseHookTunnelWith failed: %v", err)
	}
	defer func() {
		close(release)
		_ = tunnel.Close()
	}()

	// Fill both concurrency slots.
	rc1, ra1 := net.Pipe()
	rc2, ra2 := net.Pipe()
	defer rc1.Close()
	defer rc2.Close()
	ln.inject(ra1)
	ln.inject(ra2)
	for i := 0; i < 2; i++ {
		select {
		case <-entered:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out filling concurrency slots")
		}
	}

	// Third concurrent connection must be rejected immediately.
	rc3, ra3 := net.Pipe()
	defer rc3.Close()
	ln.inject(ra3)
	_ = rc3.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	var b [1]byte
	if _, rerr := rc3.Read(b[:]); rerr == nil {
		t.Fatal("expected excess connection to be closed immediately")
	}
	if tunnel.RejectedConns() < 1 {
		t.Fatalf("expected RejectedConns >= 1, got %d", tunnel.RejectedConns())
	}

	// Idle deadline should terminate the two silent connections automatically.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if tunnel.ActiveConns() == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if tunnel.ActiveConns() != 0 {
		t.Fatalf("expected idle connections closed after IdleTimeout, still active=%d", tunnel.ActiveConns())
	}
}

func TestReverseHookTunnelContextCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	ln := newPipeListener("127.0.0.1:53000")
	mock := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
		return ln, nil
	}}
	tunnel, err := openReverseHookTunnelWith(ctx, mock, "127.0.0.1:41234", ReverseHookTunnelOptions{})
	if err != nil {
		t.Fatal(err)
	}
	cancel()
	select {
	case <-tunnel.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("tunnel did not exit on context cancel")
	}
	if err := tunnel.Close(); err != nil {
		t.Fatalf("Close after cancel failed: %v", err)
	}
}

// sshChanLikeConn simulates golang.org/x/crypto/ssh *chanConn: CloseWrite() is
// supported (succeeds without closing the read side) while SetDeadline* always
// return "ssh: tcpChan: deadline not supported".
type sshChanLikeConn struct {
	net.Conn
	writeClosed chan struct{}
	cwOnce      sync.Once
}

func newSSHChanLikeConn(c net.Conn) *sshChanLikeConn {
	return &sshChanLikeConn{Conn: c, writeClosed: make(chan struct{})}
}

func (c *sshChanLikeConn) CloseWrite() error {
	c.cwOnce.Do(func() { close(c.writeClosed) })
	return nil
}

func (c *sshChanLikeConn) SetDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}
func (c *sshChanLikeConn) SetReadDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}
func (c *sshChanLikeConn) SetWriteDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}

func TestReverseHookTunnelHalfCloseWatchdogAndWildcardReject(t *testing.T) {
	// #5: Reject wildcard ":<port>" remote listener address and mismatched brackets.
	wildLn := newPipeListener(":43210")
	mockWild := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
		return wildLn, nil
	}}
	if _, err := openReverseHookTunnelWith(context.Background(), mockWild, "127.0.0.1:41234", ReverseHookTunnelOptions{}); !errors.Is(err, ErrNonLoopbackHookTarget) {
		t.Fatalf("expected ErrNonLoopbackHookTarget for wildcard :43210, got %v", err)
	}
	select {
	case <-wildLn.closed:
	default:
		t.Fatal("expected wildcard remote listener to be closed")
	}

	if _, err := validateRemoteBindHost("[::1"); !errors.Is(err, ErrNonLoopbackHookTarget) {
		t.Fatalf("expected mismatched bracket rejection, got %v", err)
	}

	// #4: Half-closed remote chanConn with unsupported SetDeadline must be reaped by watchdog.
	ln := newPipeListener("127.0.0.1:54321")
	mock := mockReverseSSHClient{listenFn: func(string, string) (net.Listener, error) {
		return ln, nil
	}}
	tunnel, err := openReverseHookTunnelWith(context.Background(), mock, "127.0.0.1:41234", ReverseHookTunnelOptions{
		MaxConcurrentConns: 1,
		IdleTimeout:        70 * time.Millisecond,
		LocalDial: func(ctx context.Context, network, address string) (net.Conn, error) {
			c1, c2 := net.Pipe()
			// Local hook server sends EOF immediately without closing remote read direction.
			_ = c2.Close()
			return c1, nil
		},
	})
	if err != nil {
		t.Fatalf("openReverseHookTunnelWith failed: %v", err)
	}
	defer tunnel.Close()

	remotePeer, rawAccepted := net.Pipe()
	defer remotePeer.Close()
	chanConn := newSSHChanLikeConn(rawAccepted)
	ln.inject(chanConn)

	// Confirm CloseWrite was invoked on half-close from local EOF.
	select {
	case <-chanConn.writeClosed:
	case <-time.After(2 * time.Second):
		t.Fatal("expected CloseWrite after local EOF")
	}

	// Watchdog must close the stalled half-open stream and release the semaphore slot.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if tunnel.ActiveConns() == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if tunnel.ActiveConns() != 0 {
		t.Fatalf("expected watchdog to reap half-open ssh chanConn, active=%d", tunnel.ActiveConns())
	}
}
