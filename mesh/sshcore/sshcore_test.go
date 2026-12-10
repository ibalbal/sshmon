package sshcore

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// ============================================================================
// In-Memory Full-Duplex Virtual Network (runs 100% cleanly inside sandboxes)
// ============================================================================

type virtAddr string

func (a virtAddr) Network() string { return "tcp" }
func (a virtAddr) String() string  { return string(a) }

type asyncPipeWriter struct {
	pw     *io.PipeWriter
	ch     chan []byte
	closed chan struct{}
	once   sync.Once
}

func newAsyncPipeWriter(pw *io.PipeWriter) *asyncPipeWriter {
	aw := &asyncPipeWriter{
		pw:     pw,
		ch:     make(chan []byte, 256),
		closed: make(chan struct{}),
	}
	go func() {
		defer pw.Close()
		for {
			select {
			case b, ok := <-aw.ch:
				if !ok {
					return
				}
				if _, err := pw.Write(b); err != nil {
					return
				}
			case <-aw.closed:
				for {
					select {
					case b, ok := <-aw.ch:
						if !ok {
							return
						}
						_, _ = pw.Write(b)
					default:
						return
					}
				}
			}
		}
	}()
	return aw
}

func (aw *asyncPipeWriter) Write(p []byte) (int, error) {
	cp := append([]byte(nil), p...)
	select {
	case <-aw.closed:
		return 0, io.ErrClosedPipe
	case aw.ch <- cp:
		return len(p), nil
	}
}

func (aw *asyncPipeWriter) Close() error {
	aw.once.Do(func() { close(aw.closed) })
	return nil
}

type memConn struct {
	r   *io.PipeReader
	w   *asyncPipeWriter
	loc net.Addr
	rem net.Addr
}

func newMemConnPair(a, b string) (net.Conn, net.Conn) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	c1 := &memConn{r: r2, w: newAsyncPipeWriter(w1), loc: virtAddr(a), rem: virtAddr(b)}
	c2 := &memConn{r: r1, w: newAsyncPipeWriter(w2), loc: virtAddr(b), rem: virtAddr(a)}
	return c1, c2
}

func (c *memConn) Read(b []byte) (int, error)         { return c.r.Read(b) }
func (c *memConn) Write(b []byte) (int, error)        { return c.w.Write(b) }
func (c *memConn) Close() error                       { _ = c.w.Close(); return c.r.Close() }
func (c *memConn) CloseWrite() error                  { return c.w.Close() }
func (c *memConn) LocalAddr() net.Addr                { return c.loc }
func (c *memConn) RemoteAddr() net.Addr               { return c.rem }
func (c *memConn) SetDeadline(t time.Time) error      { return nil }
func (c *memConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *memConn) SetWriteDeadline(t time.Time) error { return nil }

type memListener struct {
	addr     string
	ch       chan net.Conn
	closed   chan struct{}
	once     sync.Once
	onRemove func()
}

func (l *memListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.ch:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *memListener) Close() error {
	l.once.Do(func() {
		close(l.closed)
		if l.onRemove != nil {
			l.onRemove()
		}
	})
	return nil
}

func (l *memListener) Addr() net.Addr { return virtAddr(l.addr) }

type memNet struct {
	mu       sync.Mutex
	nextPort int
	lns      map[string]*memListener
}

func newMemNet() *memNet {
	return &memNet{
		nextPort: 20000,
		lns:      make(map[string]*memListener),
	}
}

func (n *memNet) Listen(_ string, addr string) (net.Listener, error) {
	host, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		return nil, err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if port == 0 {
		n.nextPort++
		port = n.nextPort
	}
	full := net.JoinHostPort(host, strconv.Itoa(port))
	if _, exists := n.lns[full]; exists {
		return nil, fmt.Errorf("address %s already in use", full)
	}
	ln := &memListener{
		addr:   full,
		ch:     make(chan net.Conn, 32),
		closed: make(chan struct{}),
		onRemove: func() {
			n.mu.Lock()
			delete(n.lns, full)
			n.mu.Unlock()
		},
	}
	n.lns[full] = ln
	return ln, nil
}

func (n *memNet) Dial(_ context.Context, addr string) (net.Conn, error) {
	n.mu.Lock()
	ln, ok := n.lns[addr]
	n.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("connect %s: connection refused", addr)
	}
	c1, c2 := newMemConnPair("127.0.0.1:50000", addr)
	select {
	case ln.ch <- c2:
		return c1, nil
	case <-ln.closed:
		_ = c1.Close()
		_ = c2.Close()
		return nil, net.ErrClosed
	}
}

// ============================================================================
// In-Process Real ssh.ServerConn Harness
// ============================================================================

type testSSHServer struct {
	vnet         *memNet
	listener     net.Listener
	hostSigner   ssh.Signer
	expectedUser string
	expectedPass string
	expectedOTP  string
	allowedPub   ssh.PublicKey
	fakeHome     string

	connCount      atomic.Int32
	keepaliveCount atomic.Int32
	mu             sync.Mutex
	keepaliveGate  <-chan struct{}
	activeConns    []*ssh.ServerConn
	fwdLn          net.Listener
	fwdAddr        string
	closed         bool
}

func generateTestKey(t *testing.T, passphrase string) (ssh.Signer, ssh.PublicKey, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("new signer: %v", err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatalf("new pubkey: %v", err)
	}
	var blk *pem.Block
	if passphrase != "" {
		blk, err = ssh.MarshalPrivateKeyWithPassphrase(priv, "test-key", []byte(passphrase))
	} else {
		blk, err = ssh.MarshalPrivateKey(priv, "test-key")
	}
	if err != nil {
		t.Fatalf("marshal privkey: %v", err)
	}
	return signer, sshPub, string(pem.EncodeToMemory(blk))
}

func startTestSSHServer(t *testing.T, vnet *memNet, user, pass, otp string, allowedPub ssh.PublicKey) *testSSHServer {
	t.Helper()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mem tcp: %v", err)
	}
	hostSigner, _, _ := generateTestKey(t, "")
	srv := &testSSHServer{
		vnet:         vnet,
		listener:     ln,
		hostSigner:   hostSigner,
		expectedUser: user,
		expectedPass: pass,
		expectedOTP:  otp,
		allowedPub:   allowedPub,
		fakeHome:     t.TempDir(),
	}
	go srv.acceptLoop()
	t.Cleanup(srv.Close)
	return srv
}

func (s *testSSHServer) addr() (string, int) {
	host, portStr, _ := net.SplitHostPort(s.listener.Addr().String())
	port, _ := strconv.Atoi(portStr)
	return host, port
}

func (s *testSSHServer) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	fl := s.fwdLn
	s.mu.Unlock()
	if fl != nil {
		_ = fl.Close()
	}
	_ = s.listener.Close()
}

func (s *testSSHServer) acceptLoop() {
	for {
		raw, err := s.listener.Accept()
		if err != nil {
			return
		}
		s.connCount.Add(1)
		go s.serveConn(raw)
	}
}

func (s *testSSHServer) serveConn(raw net.Conn) {
	cfg := &ssh.ServerConfig{
		ServerVersion: "SSH-2.0-SSHMonTest_1.0",
	}
	if s.expectedOTP != "" {
		cfg.KeyboardInteractiveCallback = func(conn ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			if conn.User() != s.expectedUser {
				return nil, errors.New("wrong user")
			}
			// Round 1: Password prompt
			if s.expectedPass != "" {
				ans, err := client(conn.User(), "PAM authentication", []string{"Password: "}, []bool{false})
				if err != nil || len(ans) != 1 || ans[0] != s.expectedPass {
					return nil, errors.New("invalid password")
				}
			}
			// Round 2: TOTP / OTP verification code prompt
			ans, err := client(conn.User(), "Two-factor verification required", []string{"Verification code: "}, []bool{true})
			if err != nil || len(ans) != 1 || ans[0] != s.expectedOTP {
				return nil, errors.New("invalid verification code")
			}
			return nil, nil
		}
	} else {
		if s.expectedPass != "" {
			cfg.PasswordCallback = func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
				if c.User() == s.expectedUser && string(pass) == s.expectedPass {
					return nil, nil
				}
				return nil, errors.New("password rejected")
			}
		}
		if s.allowedPub != nil {
			cfg.PublicKeyCallback = func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
				if c.User() == s.expectedUser && bytes.Equal(key.Marshal(), s.allowedPub.Marshal()) {
					return nil, nil
				}
				return nil, errors.New("pubkey rejected")
			}
		}
	}
	cfg.AddHostKey(s.hostSigner)

	sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		_ = raw.Close()
		return
	}
	s.mu.Lock()
	s.activeConns = append(s.activeConns, sc)
	s.mu.Unlock()
	defer sc.Close()

	go func() {
		for req := range reqs {
			switch req.Type {
			case "keepalive@openssh.com":
				s.keepaliveCount.Add(1)
				s.mu.Lock()
				gate := s.keepaliveGate
				s.mu.Unlock()
				if gate != nil {
					<-gate
				}
				if req.WantReply {
					_ = req.Reply(true, nil)
				}
			case "tcpip-forward":
				var payload struct {
					BindAddr string
					BindPort uint32
				}
				if err := ssh.Unmarshal(req.Payload, &payload); err != nil {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				ln, lerr := s.vnet.Listen("tcp", fmt.Sprintf("%s:%d", payload.BindAddr, payload.BindPort))
				if lerr != nil {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				_, pStr, _ := net.SplitHostPort(ln.Addr().String())
				boundPort, _ := strconv.Atoi(pStr)
				s.mu.Lock()
				s.fwdLn = ln
				s.fwdAddr = ln.Addr().String()
				s.mu.Unlock()

				if req.WantReply {
					var portReply [4]byte
					binary.BigEndian.PutUint32(portReply[:], uint32(boundPort))
					_ = req.Reply(true, portReply[:])
				}
				go func(listener net.Listener, bAddr string, bPort uint32) {
					for {
						inConn, aerr := listener.Accept()
						if aerr != nil {
							return
						}
						go func(ic net.Conn) {
							defer ic.Close()
							origHost, origPortStr, _ := net.SplitHostPort(ic.RemoteAddr().String())
							origPort, _ := strconv.Atoi(origPortStr)
							fwdData := ssh.Marshal(struct {
								Addr       string
								Port       uint32
								OriginAddr string
								OriginPort uint32
							}{
								Addr:       bAddr,
								Port:       bPort,
								OriginAddr: origHost,
								OriginPort: uint32(origPort),
							})
							ch, chReqs, oerr := sc.OpenChannel("forwarded-tcpip", fwdData)
							if oerr != nil {
								return
							}
							go ssh.DiscardRequests(chReqs)
							defer ch.Close()
							done := make(chan struct{}, 2)
							go func() { _, _ = io.Copy(ch, ic); done <- struct{}{} }()
							go func() { _, _ = io.Copy(ic, ch); done <- struct{}{} }()
							<-done
						}(inConn)
					}
				}(ln, payload.BindAddr, uint32(boundPort))

			case "cancel-tcpip-forward":
				s.mu.Lock()
				if s.fwdLn != nil {
					_ = s.fwdLn.Close()
					s.fwdLn = nil
				}
				s.mu.Unlock()
				if req.WantReply {
					_ = req.Reply(true, nil)
				}

			default:
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
			}
		}
	}()

	for newCh := range chans {
		switch newCh.ChannelType() {
		case "direct-tcpip":
			var dPayload struct {
				DestHost   string
				DestPort   uint32
				OriginHost string
				OriginPort uint32
			}
			if err := ssh.Unmarshal(newCh.ExtraData(), &dPayload); err != nil {
				_ = newCh.Reject(ssh.Prohibited, "bad payload")
				continue
			}
			destAddr := net.JoinHostPort(dPayload.DestHost, strconv.Itoa(int(dPayload.DestPort)))
			upstream, derr := s.vnet.Dial(context.Background(), destAddr)
			if derr != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, derr.Error())
				continue
			}
			ch, chReqs, aerr := newCh.Accept()
			if aerr != nil {
				_ = upstream.Close()
				continue
			}
			go ssh.DiscardRequests(chReqs)
			go func() {
				defer ch.Close()
				defer upstream.Close()
				done := make(chan struct{}, 2)
				go func() { _, _ = io.Copy(upstream, ch); done <- struct{}{} }()
				go func() { _, _ = io.Copy(ch, upstream); done <- struct{}{} }()
				<-done
			}()

		case "session":
			ch, chReqs, aerr := newCh.Accept()
			if aerr != nil {
				continue
			}
			go s.handleSession(ch, chReqs)

		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
}

func (s *testSSHServer) handleSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	for req := range reqs {
		switch req.Type {
		case "exec":
			var execPayload struct {
				Command string
			}
			_ = ssh.Unmarshal(req.Payload, &execPayload)
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func(cmdStr string) {
				defer ch.Close()
				var exitCode uint32
				if strings.TrimSpace(cmdStr) == "uname -srm" {
					_, _ = io.WriteString(ch, "Linux 6.8.0-sshmon x86_64\n")
				} else {
					cmd := exec.Command("/bin/sh", "-c", cmdStr)
					cmd.Env = append(os.Environ(), "HOME="+s.fakeHome, "LC_ALL=C")
					cmd.Stdin = ch
					cmd.Stdout = ch
					cmd.Stderr = ch.Stderr()
					if err := cmd.Run(); err != nil {
						var ee *exec.ExitError
						if errors.As(err, &ee) {
							exitCode = uint32(ee.ExitCode())
						} else {
							exitCode = 1
						}
					}
				}
				var status [4]byte
				binary.BigEndian.PutUint32(status[:], exitCode)
				_, _ = ch.SendRequest("exit-status", false, status[:])
			}(execPayload.Command)

		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}

func startEchoServer(t *testing.T, vnet *memNet, prefix string) string {
	t.Helper()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 4096)
				for {
					n, rerr := conn.Read(buf)
					if n > 0 {
						_, _ = conn.Write(append([]byte(prefix), buf[:n]...))
					}
					if rerr != nil {
						return
					}
				}
			}(c)
		}
	}()
	return ln.Addr().String()
}

// ============================================================================
// Tests
// ============================================================================

func TestPoolMultiplexingMeasureRTTAndDisconnect(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "secret123", "", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptHostKeyUnknown {
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()

	req := ConnectionRequest{
		ServerID:       "srv-mux-1",
		Host:           host,
		Port:           port,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "secret123",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "sess-1"),
		Broker:          broker,
		PromptSessionID: "sess-1",
	}

	pc1, err := pool.Acquire(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire 1 failed: %v", err)
	}
	pc2, err := pool.Acquire(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire 2 failed: %v", err)
	}

	if pc1.Client() != pc2.Client() {
		t.Fatalf("expected pc1 and pc2 to share the same multiplexed *ssh.Client")
	}
	if got := srv.connCount.Load(); got != 1 {
		t.Fatalf("expected exactly 1 underlying TCP connection for multiplexed sessions, got %d", got)
	}

	// Run two concurrent sessions on the single shared TCP connection.
	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func(idx int, c *ssh.Client) {
			defer wg.Done()
			sess, err := c.NewSession()
			if err != nil {
				errs <- err
				return
			}
			defer sess.Close()
			out, err := sess.CombinedOutput(fmt.Sprintf("printf 'session-%d'", idx))
			if err != nil || string(out) != fmt.Sprintf("session-%d", idx) {
				errs <- fmt.Errorf("session %d output=%q err=%v", idx, string(out), err)
			}
		}(i, pc1.Client())
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("multiplexed session failed: %v", err)
	}

	// MeasureRTT via keepalive@openssh.com
	rttMs, err := pool.MeasureRTT(context.Background(), "srv-mux-1", 3*time.Second)
	if err != nil {
		t.Fatalf("MeasureRTT failed: %v", err)
	}
	if rttMs < 0 {
		t.Fatalf("unexpected negative RTT: %d", rttMs)
	}

	pc1.Release()
	pc2.Release()

	// Disconnect evicts and closes the pooled connection.
	if closed := pool.Disconnect("srv-mux-1"); closed != 1 {
		t.Fatalf("expected Disconnect to close 1 entry, got %d", closed)
	}
	if _, err := pool.MeasureRTT(context.Background(), "srv-mux-1", time.Second); !errors.Is(err, ErrNotConnected) {
		t.Fatalf("expected ErrNotConnected after Disconnect, got %v", err)
	}
}

func TestPoolIdleExpiryOnlyClosesCurrentIdleEntry(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "pool-test", "", nil)
	host, port := srv.addr()
	pool := NewPool()
	t.Cleanup(pool.Close)
	pool.SetIdleTTL(time.Hour)
	req := ConnectionRequest{
		ServerID:       "pool-idle",
		Host:           host,
		Port:           port,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "pool-test",
		KnownHostsPath: filepath.Join(t.TempDir(), "known_hosts"),
	}
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{Accepted: item.Kind == PromptHostKeyUnknown}, nil
	})
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(req.KnownHostsPath, broker, ""),
		Broker:          broker,
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	first, err := pool.Acquire(ctx, req, opts)
	if err != nil {
		t.Fatal(err)
	}
	first.Release()
	entry := first.entry
	oldGeneration := entry.idleGeneration

	second, err := pool.Acquire(ctx, req, opts)
	if err != nil {
		t.Fatal(err)
	}
	if second.entry != entry {
		t.Fatal("expected to reuse the warm connection")
	}
	// Invoke the callback directly to check the lifecycle without depending on timer scheduling.
	pool.expireIdleEntry(entry, oldGeneration)
	if !second.IsAlive() {
		t.Fatal("idle expiry closed a borrowed connection")
	}
	second.Release()

	pool.expireIdleEntry(entry, oldGeneration)
	if pool.ActiveCount() != 1 || !second.IsAlive() {
		t.Fatal("an earlier idle period closed the newly idle connection")
	}
	pool.expireIdleEntry(entry, entry.idleGeneration)
	if pool.ActiveCount() != 0 || second.IsAlive() {
		t.Fatal("current idle period did not close the idle connection")
	}

	pool.SetIdleTTL(0)
	fresh, err := pool.Acquire(ctx, req, opts)
	if err != nil {
		t.Fatal(err)
	}
	if fresh.entry == entry {
		t.Fatal("acquire reused a retired connection")
	}
	fresh.Release()
	if pool.ActiveCount() != 0 || fresh.IsAlive() {
		t.Fatal("zero idle lifetime did not retire the final lease on release")
	}
}

func TestTestConnectionMultiStageProbe(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ubuntu", "pw-probe", "", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
	})

	report := TestConnection(context.Background(), ConnectionRequest{
		ServerID:       "srv-probe",
		Host:           host,
		Port:           port,
		Username:       "ubuntu",
		AuthMethod:     "password",
		Password:       "pw-probe",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "probe-sess"),
		Broker:          broker,
		PromptSessionID: "probe-sess",
	})

	if !report.OK {
		t.Fatalf("TestConnection failed: stage=%s err=%s stages=%+v", report.FailedStage, report.Error, report.Stages)
	}
	if !report.Authenticated {
		t.Fatalf("expected report.Authenticated == true")
	}
	if report.ServerVersion != "SSH-2.0-SSHMonTest_1.0" {
		t.Fatalf("unexpected serverVersion: %q", report.ServerVersion)
	}
	if report.HostKeyAlgorithm != "ssh-ed25519" || !strings.HasPrefix(report.HostKeyFingerprint, "SHA256:") {
		t.Fatalf("unexpected host key info: algo=%q fp=%q", report.HostKeyAlgorithm, report.HostKeyFingerprint)
	}
	if report.RemoteSystemSummary != "Linux 6.8.0-sshmon x86_64" {
		t.Fatalf("unexpected remoteSystemSummary: %q", report.RemoteSystemSummary)
	}
	if len(report.Stages) != 6 {
		t.Fatalf("expected 6 probe stages, got %d: %+v", len(report.Stages), report.Stages)
	}
	if len(report.AvailableAuthMethods) == 0 {
		t.Fatalf("expected non-empty availableAuthMethods")
	}
}

func TestGenerateEd25519KeyPairAndDeployIdempotency(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "deploy", "deploy-pass", "", nil)
	host, port := srv.addr()
	tmpDir := t.TempDir()
	keyPath := filepath.Join(tmpDir, "id_ed25519_sshmon")
	khPath := filepath.Join(tmpDir, "known_hosts")

	pair, err := GenerateEd25519KeyPair("sshmon-unit-test", keyPath, false)
	if err != nil {
		t.Fatalf("GenerateEd25519KeyPair failed: %v", err)
	}
	if !strings.HasPrefix(pair.PublicKey, "ssh-ed25519 ") || !strings.HasPrefix(pair.Fingerprint, "SHA256:") {
		t.Fatalf("unexpected keypair: %+v", pair)
	}
	if !strings.Contains(pair.PrivateKeyPEM, "BEGIN OPENSSH PRIVATE KEY") {
		t.Fatalf("expected OpenSSH PEM format")
	}
	stPriv, err := os.Stat(pair.PrivateKeyPath)
	if err != nil || stPriv.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 private key permissions, got err=%v mode=%v", err, stPriv.Mode().Perm())
	}
	stPub, err := os.Stat(pair.PublicKeyPath)
	if err != nil || stPub.Mode().Perm() != 0o644 {
		t.Fatalf("expected 0644 public key permissions, got err=%v mode=%v", err, stPub.Mode().Perm())
	}

	// Overwrite=false must fail when file exists
	if _, err := GenerateEd25519KeyPair("dup", keyPath, false); err == nil {
		t.Fatalf("expected error when overwrite=false on existing key")
	}

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
	})
	req := ConnectionRequest{
		ServerID:       "srv-deploy",
		Host:           host,
		Port:           port,
		Username:       "deploy",
		AuthMethod:     "password",
		Password:       "deploy-pass",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "deploy-1"),
		Broker:          broker,
		PromptSessionID: "deploy-1",
	}

	// First deployment installs the key
	res1, err := DeployPublicKey(context.Background(), req, pair.PublicKey, opts)
	if err != nil || !res1.OK || res1.AlreadyInstalled {
		t.Fatalf("first DeployPublicKey failed: res=%+v err=%v", res1, err)
	}
	if res1.Fingerprint != pair.Fingerprint {
		t.Fatalf("fingerprint mismatch: got %s want %s", res1.Fingerprint, pair.Fingerprint)
	}

	// Verify ~/.ssh 0700 and ~/.ssh/authorized_keys 0600
	sshDirStat, err := os.Stat(filepath.Join(srv.fakeHome, ".ssh"))
	if err != nil || sshDirStat.Mode().Perm() != 0o700 {
		t.Fatalf("expected ~/.ssh mode 0700, got err=%v mode=%v", err, sshDirStat.Mode().Perm())
	}
	akPath := filepath.Join(srv.fakeHome, ".ssh", "authorized_keys")
	akStat, err := os.Stat(akPath)
	if err != nil || akStat.Mode().Perm() != 0o600 {
		t.Fatalf("expected authorized_keys mode 0600, got err=%v mode=%v", err, akStat.Mode().Perm())
	}

	// Second deployment must be idempotent (alreadyInstalled == true)
	res2, err := DeployPublicKey(context.Background(), req, pair.PublicKey, opts)
	if err != nil || !res2.OK || !res2.AlreadyInstalled {
		t.Fatalf("second DeployPublicKey should report alreadyInstalled=true: res=%+v err=%v", res2, err)
	}
	akRaw, _ := os.ReadFile(akPath)
	if strings.Count(string(akRaw), "ssh-ed25519 ") != 1 {
		t.Fatalf("expected authorized_keys to contain key exactly once, got:\n%s", string(akRaw))
	}

	// Reject multi-line shell injection attempt
	if _, err := DeployPublicKey(context.Background(), req, pair.PublicKey+"\n$(id)", opts); err == nil {
		t.Fatalf("expected multi-line key injection to be rejected")
	}
}

func TestKeyboardInteractive2FAOTPWithPromptBroker(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "secops", "mypassword", "654321", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	broker := newTestPromptBroker()
	sessionID := "2fa-session-1"

	var seenKinds []string
	var seenMu sync.Mutex
	pollCtx, cancelPoll := context.WithCancel(context.Background())
	defer cancelPoll()
	go func() {
		for pollCtx.Err() == nil {
			items := broker.Poll(pollCtx, sessionID, 300*time.Millisecond)
			for _, item := range items {
				seenMu.Lock()
				seenKinds = append(seenKinds, item.Kind)
				seenMu.Unlock()
				switch item.Kind {
				case PromptHostKeyUnknown:
					broker.Respond(PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true})
				case PromptOneTimeCode:
					broker.Respond(PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "654321"})
				default:
					broker.Respond(PromptResponse{PromptID: item.PromptID, Accepted: false})
				}
			}
		}
	}()

	pool := NewPool()
	defer pool.Close()

	pc, err := pool.Acquire(context.Background(), ConnectionRequest{
		ServerID:       "srv-2fa",
		Host:           host,
		Port:           port,
		Username:       "secops",
		AuthMethod:     "password",
		Password:       "mypassword",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, sessionID),
		Broker:          broker,
		PromptSessionID: sessionID,
	})
	cancelPoll()
	if err != nil {
		t.Fatalf("2FA Acquire failed: %v", err)
	}
	defer pc.Release()

	seenMu.Lock()
	kindsCopy := append([]string(nil), seenKinds...)
	seenMu.Unlock()

	hasHostKey := false
	hasOTP := false
	for _, k := range kindsCopy {
		if k == PromptHostKeyUnknown {
			hasHostKey = true
		}
		if k == PromptOneTimeCode {
			hasOTP = true
		}
		if k == PromptPassword {
			t.Fatalf("password should have been auto-answered without prompting user, saw kinds=%v", kindsCopy)
		}
	}
	if !hasHostKey || !hasOTP {
		t.Fatalf("expected both hostKeyUnknown and oneTimeCode prompts, saw %v", kindsCopy)
	}
}

func TestPortForwardLocalRemoteAndDynamicSOCKS5(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "tunnel", "tunpass", "", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	remoteEchoAddr := startEchoServer(t, vnet, "REMOTE:")
	remoteEchoHost, remoteEchoPortStr, _ := net.SplitHostPort(remoteEchoAddr)
	remoteEchoPort, _ := strconv.Atoi(remoteEchoPortStr)

	localEchoAddr := startEchoServer(t, vnet, "LOCAL:")
	localEchoHost, localEchoPortStr, _ := net.SplitHostPort(localEchoAddr)
	localEchoPort, _ := strconv.Atoi(localEchoPortStr)

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
	})

	pool := NewPool()
	defer pool.Close()
	fm := NewForwardManager(pool, testForwardReconnectPolicy())
	fm.LocalListen = vnet.Listen
	fm.LocalDial = vnet.Dial
	defer fm.CloseAll()

	req := ConnectionRequest{
		ServerID:       "srv-fwd",
		Host:           host,
		Port:           port,
		Username:       "tunnel",
		AuthMethod:     "password",
		Password:       "tunpass",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}

	rules := []PortForwardRule{
		{
			ID:         "rule-local",
			Enabled:    true,
			Label:      "Local echo",
			Kind:       ForwardKindLocal,
			BindHost:   "127.0.0.1",
			BindPort:   0,
			TargetHost: remoteEchoHost,
			TargetPort: remoteEchoPort,
		},
		{
			ID:         "rule-remote",
			Enabled:    true,
			Label:      "Remote echo",
			Kind:       ForwardKindRemote,
			BindHost:   "127.0.0.1",
			BindPort:   0,
			TargetHost: localEchoHost,
			TargetPort: localEchoPort,
		},
		{
			ID:       "rule-socks5",
			Enabled:  true,
			Label:    "Dynamic SOCKS5",
			Kind:     ForwardKindDynamicSOCKS5,
			BindHost: "127.0.0.1",
			BindPort: 0,
		},
	}

	statuses, err := fm.SyncForwards(context.Background(), "srv-fwd", &req, rules, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "fwd-sess"),
		Broker:          broker,
		PromptSessionID: "fwd-sess",
	})
	if err != nil {
		t.Fatalf("SyncForwards failed: %v", err)
	}
	statusByID := make(map[string]PortForwardStatus)
	for _, st := range statuses {
		if st.State != ForwardStateActive {
			t.Fatalf("rule %s not active: %+v", st.RuleID, st)
		}
		statusByID[st.RuleID] = st
	}

	// 1. Verify Local Forward (-L)
	cLocal, err := vnet.Dial(context.Background(), statusByID["rule-local"].BoundAddress)
	if err != nil {
		t.Fatalf("dial local forward: %v", err)
	}
	_, _ = io.WriteString(cLocal, "ping-L")
	buf := make([]byte, 64)
	n, err := cLocal.Read(buf)
	_ = cLocal.Close()
	if err != nil || string(buf[:n]) != "REMOTE:ping-L" {
		t.Fatalf("local forward echo mismatch: got %q err=%v", string(buf[:n]), err)
	}

	// 2. Verify Remote Forward (-R)
	srv.mu.Lock()
	remoteBound := srv.fwdAddr
	srv.mu.Unlock()
	if remoteBound == "" {
		t.Fatalf("remote forward listener address not recorded on mock SSH server")
	}
	cRemote, err := vnet.Dial(context.Background(), remoteBound)
	if err != nil {
		t.Fatalf("dial remote forward %s: %v", remoteBound, err)
	}
	_, _ = io.WriteString(cRemote, "ping-R")
	n, err = cRemote.Read(buf)
	_ = cRemote.Close()
	if err != nil || string(buf[:n]) != "LOCAL:ping-R" {
		t.Fatalf("remote forward echo mismatch: got %q err=%v", string(buf[:n]), err)
	}

	// 3. Verify Dynamic SOCKS5 (-D) using IPv4 CONNECT
	cSocks, err := vnet.Dial(context.Background(), statusByID["rule-socks5"].BoundAddress)
	if err != nil {
		t.Fatalf("dial socks5: %v", err)
	}
	defer cSocks.Close()
	// Greeting: VER=5, NMETHODS=1, NO AUTH=0
	_, _ = cSocks.Write([]byte{0x05, 0x01, 0x00})
	var greetResp [2]byte
	if _, err := io.ReadFull(cSocks, greetResp[:]); err != nil || greetResp != [2]byte{0x05, 0x00} {
		t.Fatalf("socks5 greeting failed: resp=%v err=%v", greetResp, err)
	}
	// CONNECT to remoteEchoAddr (127.0.0.1:remoteEchoPort) using ATYP=IPv4(0x01)
	ip4 := net.ParseIP(remoteEchoHost).To4()
	connectReq := []byte{0x05, 0x01, 0x00, 0x01, ip4[0], ip4[1], ip4[2], ip4[3], byte(remoteEchoPort >> 8), byte(remoteEchoPort & 0xff)}
	_, _ = cSocks.Write(connectReq)
	var connResp [10]byte
	if _, err := io.ReadFull(cSocks, connResp[:]); err != nil || connResp[1] != 0x00 {
		t.Fatalf("socks5 connect failed: resp=%v err=%v", connResp, err)
	}
	_, _ = io.WriteString(cSocks, "ping-D")
	n, err = cSocks.Read(buf)
	if err != nil || string(buf[:n]) != "REMOTE:ping-D" {
		t.Fatalf("socks5 echo mismatch: got %q err=%v", string(buf[:n]), err)
	}

	// CloseServer cleans up all forwards
	fm.CloseServer("srv-fwd")
	if rem := fm.ListForwards("srv-fwd"); len(rem) != 0 {
		t.Fatalf("expected 0 active forwards after CloseServer, got %d", len(rem))
	}
}

func (s *testSSHServer) setKeepaliveGate(gate <-chan struct{}) {
	s.mu.Lock()
	s.keepaliveGate = gate
	s.mu.Unlock()
}

func (s *testSSHServer) dropAllConnections() {
	s.mu.Lock()
	conns := append([]*ssh.ServerConn(nil), s.activeConns...)
	s.activeConns = nil
	s.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func TestPoolMeasureRTTTimeoutAndCancelPreserveClientWithoutGoroutineLeak(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "secret123", "", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
	})

	pool := NewPool()
	pool.SetKeepalivePolicy(10*time.Second, 5*time.Second, 6)
	defer pool.Close()

	req := ConnectionRequest{
		ServerID:       "srv-resilient",
		Host:           host,
		Port:           port,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "secret123",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "resilient-1"),
		Broker:          broker,
		PromptSessionID: "resilient-1",
	}

	pc, err := pool.Acquire(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire failed: %v", err)
	}
	defer pc.Release()

	// 1. Caller-cancelled context MUST NOT invalidate the healthy shared *ssh.Client.
	cancelledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := pool.MeasureRTT(cancelledCtx, "srv-resilient", time.Second); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
	if pool.ActiveCount() != 1 {
		t.Fatalf("cancelled MeasureRTT evicted shared client: activeCount=%d", pool.ActiveCount())
	}

	// 2. Repeated MeasureRTT timeouts while keepalive is temporarily delayed MUST:
	//    - NOT invalidate the healthy shared *ssh.Client, and
	//    - coalesce onto a SINGLE in-flight keepalive probe (zero goroutine/request pileup).
	gate := make(chan struct{})
	srv.setKeepaliveGate(gate)
	for i := 0; i < 12; i++ {
		_, rerr := pool.MeasureRTT(context.Background(), "srv-resilient", 15*time.Millisecond)
		if !errors.Is(rerr, context.DeadlineExceeded) {
			t.Fatalf("timeout attempt %d: expected DeadlineExceeded, got %v", i, rerr)
		}
		if pool.ActiveCount() != 1 {
			t.Fatalf("MeasureRTT timeout %d evicted shared client: activeCount=%d", i, pool.ActiveCount())
		}
	}
	if gotProbes := srv.keepaliveCount.Load(); gotProbes != 1 {
		t.Fatalf("expected single-flight coalescing to send exactly 1 keepalive probe, got %d", gotProbes)
	}

	// Shared *ssh.Client must still work seamlessly for live sessions!
	sess, err := pc.Client().NewSession()
	if err != nil {
		t.Fatalf("shared client NewSession failed after MeasureRTT timeouts: %v", err)
	}
	out, err := sess.CombinedOutput("printf 'STILL_ALIVE'")
	_ = sess.Close()
	if err != nil || string(out) != "STILL_ALIVE" {
		t.Fatalf("shared session failed: out=%q err=%v", string(out), err)
	}

	// Release gate -> in-flight probe completes, marks alive, and next MeasureRTT succeeds on same TCP conn.
	close(gate)
	srv.setKeepaliveGate(nil)
	rttMs, err := pool.MeasureRTT(context.Background(), "srv-resilient", 2*time.Second)
	if err != nil || rttMs < 0 {
		t.Fatalf("MeasureRTT after transient delay recovery failed: rttMs=%d err=%v", rttMs, err)
	}
	if gotConns := srv.connCount.Load(); gotConns != 1 {
		t.Fatalf("expected same underlying TCP connection (connCount=1), got %d", gotConns)
	}
}

func TestPoolKeepaliveEvictsAfterConsecutiveMissesOrTransportClose(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "secret123", "", nil)
	host, port := srv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
	})

	// Part A: Sustained keepalive stall evicts only after maxMissed consecutive failures.
	pool := NewPool()
	pool.SetKeepalivePolicy(25*time.Millisecond, 15*time.Millisecond, 3)
	defer pool.Close()

	req := ConnectionRequest{
		ServerID:       "srv-stall",
		Host:           host,
		Port:           port,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "secret123",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, broker, "stall-1"),
		Broker:          broker,
		PromptSessionID: "stall-1",
	}

	gate := make(chan struct{})
	defer close(gate)
	srv.setKeepaliveGate(gate)

	pc, err := pool.Acquire(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire failed: %v", err)
	}
	defer pc.Release()

	// After ~35ms (1 miss), connection must STILL be alive (grace < 3 misses).
	time.Sleep(35 * time.Millisecond)
	if pool.ActiveCount() != 1 {
		t.Fatalf("connection evicted prematurely before maxMissed=3")
	}

	// Eventually (>= 3 misses), keepaliveLoop must evict the dead stalled connection.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && pool.ActiveCount() > 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if pool.ActiveCount() != 0 {
		t.Fatalf("expected stalled connection evicted after 3 consecutive keepalive misses, activeCount=%d", pool.ActiveCount())
	}

	// Part B: Genuine transport close causes MeasureRTT to immediately invalidate and evict.
	srv.setKeepaliveGate(nil)
	pool2 := NewPool()
	pool2.SetKeepalivePolicy(10*time.Second, 5*time.Second, 6)
	defer pool2.Close()

	pc2, err := pool2.Acquire(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire #2 failed: %v", err)
	}
	defer pc2.Release()

	srv.dropAllConnections()
	_, err = pool2.MeasureRTT(context.Background(), "srv-stall", 2*time.Second)
	if err == nil {
		t.Fatal("expected MeasureRTT error after server closed SSH connection")
	}
	if pool2.ActiveCount() != 0 {
		t.Fatalf("expected genuine transport close to immediately evict entry, activeCount=%d", pool2.ActiveCount())
	}
}
