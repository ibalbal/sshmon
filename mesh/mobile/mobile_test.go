package mobile

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type memRouter struct {
	mu       sync.RWMutex
	handlers map[string]func(net.Conn)
}

func newMemRouter() *memRouter {
	return &memRouter{
		handlers: make(map[string]func(net.Conn)),
	}
}

func (r *memRouter) register(addr string, fn func(net.Conn)) {
	r.mu.Lock()
	r.handlers[addr] = fn
	r.mu.Unlock()
}

type memBufferedPipe struct {
	r    *io.PipeReader
	w    *io.PipeWriter
	loc  meshVirtualAddr
	rem  meshVirtualAddr
}

func newBufferedConnPair(a, b string) (net.Conn, net.Conn) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	// Buffer writes via async channel queue so simultaneous full-duplex writes (like SSH version banner exchange) never block!
	bw1 := newAsyncPipeWriter(w1)
	bw2 := newAsyncPipeWriter(w2)
	c1 := &memBufferedConn{r: r2, w: bw1, loc: meshVirtualAddr(a), rem: meshVirtualAddr(b)}
	c2 := &memBufferedConn{r: r1, w: bw2, loc: meshVirtualAddr(b), rem: meshVirtualAddr(a)}
	return c1, c2
}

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
	aw.once.Do(func() {
		close(aw.closed)
	})
	return nil
}

type memBufferedConn struct {
	r   *io.PipeReader
	w   *asyncPipeWriter
	loc net.Addr
	rem net.Addr
}

func (c *memBufferedConn) Read(b []byte) (int, error)         { return c.r.Read(b) }
func (c *memBufferedConn) Write(b []byte) (int, error)        { return c.w.Write(b) }
func (c *memBufferedConn) Close() error                       { _ = c.w.Close(); return c.r.Close() }
func (c *memBufferedConn) LocalAddr() net.Addr                { return c.loc }
func (c *memBufferedConn) RemoteAddr() net.Addr               { return c.rem }
func (c *memBufferedConn) SetDeadline(t time.Time) error      { return nil }
func (c *memBufferedConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *memBufferedConn) SetWriteDeadline(t time.Time) error { return nil }

func (r *memRouter) dial(ctx context.Context, addr string) (net.Conn, error) {
	r.mu.RLock()
	fn, ok := r.handlers[addr]
	r.mu.RUnlock()
	if !ok {
		return nil, fmt.Errorf("no in-memory host at %s", addr)
	}
	c1, c2 := newBufferedConnPair("client", addr)
	go fn(c2)
	return c1, nil
}

type mockSSHServer struct {
	hostSigner   ssh.Signer
	expectedUser string
	expectedPass string
	allowedPub   ssh.PublicKey
	router       *memRouter

	mu         sync.Mutex
	ptyTerm    string
	ptyCols    uint32
	ptyRows    uint32
	resizedCh  chan [2]uint32
}

func generateTestEd25519(t *testing.T, passphrase string) (ssh.Signer, ssh.PublicKey, string) {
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

func newMockSSHServer(t *testing.T, user, pass string, allowedPub ssh.PublicKey, router *memRouter) *mockSSHServer {
	t.Helper()
	hostSigner, _, _ := generateTestEd25519(t, "")
	return &mockSSHServer{
		hostSigner:   hostSigner,
		expectedUser: user,
		expectedPass: pass,
		allowedPub:   allowedPub,
		router:       router,
		resizedCh:    make(chan [2]uint32, 8),
	}
}

func (s *mockSSHServer) serveConn(raw net.Conn) {
	cfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if s.expectedPass != "" && c.User() == s.expectedUser && string(pass) == s.expectedPass {
				return nil, nil
			}
			return nil, errors.New("password rejected")
		},
		PublicKeyCallback: func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if s.allowedPub != nil && c.User() == s.expectedUser && bytes.Equal(key.Marshal(), s.allowedPub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("public key rejected")
		},
	}
	cfg.AddHostKey(s.hostSigner)

	sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		_ = raw.Close()
		return
	}
	defer sc.Close()

	go func() {
		for req := range reqs {
			if req.WantReply {
				_ = req.Reply(true, nil)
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
			destAddr := fmt.Sprintf("%s:%d", dPayload.DestHost, dPayload.DestPort)
			if s.router == nil {
				_ = newCh.Reject(ssh.ConnectionFailed, "no router")
				continue
			}
			upstream, err := s.router.dial(context.Background(), destAddr)
			if err != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, err.Error())
				continue
			}
			ch, chReqs, err := newCh.Accept()
			if err != nil {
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
			ch, chReqs, err := newCh.Accept()
			if err != nil {
				continue
			}
			go s.handleSession(ch, chReqs)

		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
}

func (s *mockSSHServer) handleSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	for req := range reqs {
		switch req.Type {
		case "pty-req":
			if len(req.Payload) >= 4 {
				termLen := binary.BigEndian.Uint32(req.Payload[0:4])
				if uint32(len(req.Payload)) >= 4+termLen+8 {
					term := string(req.Payload[4 : 4+termLen])
					cols := binary.BigEndian.Uint32(req.Payload[4+termLen : 4+termLen+4])
					rows := binary.BigEndian.Uint32(req.Payload[4+termLen+4 : 4+termLen+8])
					s.mu.Lock()
					s.ptyTerm = term
					s.ptyCols = cols
					s.ptyRows = rows
					s.mu.Unlock()
				}
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}

		case "window-change":
			if len(req.Payload) >= 8 {
				cols := binary.BigEndian.Uint32(req.Payload[0:4])
				rows := binary.BigEndian.Uint32(req.Payload[4:8])
				s.mu.Lock()
				s.ptyCols = cols
				s.ptyRows = rows
				s.mu.Unlock()
				select {
				case s.resizedCh <- [2]uint32{cols, rows}:
				default:
				}
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}

		case "shell":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func() {
				_, _ = ch.Write([]byte("READY$ "))
				buf := make([]byte, 1024)
				for {
					n, err := ch.Read(buf)
					if n > 0 {
						chunk := string(buf[:n])
						if strings.Contains(chunk, "exit\n") || strings.Contains(chunk, "exit\r") {
							_, _ = ch.Write([]byte("BYE\r\n"))
							var status [4]byte
							binary.BigEndian.PutUint32(status[:], 0)
							_, _ = ch.SendRequest("exit-status", false, status[:])
							_ = ch.Close()
							return
						}
						_, _ = ch.Write([]byte("ECHO:" + chunk))
					}
					if err != nil {
						_ = ch.Close()
						return
					}
				}
			}()

		case "exec":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func() {
				scriptBytes, _ := io.ReadAll(ch)
				script := string(scriptBytes)
				if strings.Contains(script, "KIND=basic") {
					for i := 0; i < 3; i++ {
						line := fmt.Sprintf("SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":100.%d,\"bootID\":\"boot-1\",\"hostname\":\"srv-1\",\"cpuPercent\":25.5}\n", i, i)
						if _, werr := ch.Write([]byte(line)); werr != nil {
							break
						}
						time.Sleep(15 * time.Millisecond)
					}
				} else if strings.Contains(script, "KIND=slow") {
					_, _ = ch.Write([]byte("SM2\t{\"kind\":\"containers\",\"sequence\":0,\"uptime\":100.0,\"bootID\":\"boot-1\",\"containerList\":[]}\n"))
				} else {
					_, _ = ch.Write([]byte("EXEC_OK:" + strings.TrimSpace(script) + "\n"))
				}
				var status [4]byte
				binary.BigEndian.PutUint32(status[:], 0)
				_, _ = ch.SendRequest("exit-status", false, status[:])
				_ = ch.Close()
			}()

		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}

func TestDirectSSHHostTrustPassphraseAndPTYResize(t *testing.T) {
	router := newMemRouter()
	_, clientPub, encryptedPEM := generateTestEd25519(t, "s3cr3t-passphrase")
	srv := newMockSSHServer(t, "ubuntu", "pw123", clientPub, router)
	router.register("10.10.0.5:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	tmpDir := t.TempDir()
	store, err := NewHostKeyTrustStore(filepath.Join(tmpDir, "known_hosts.json"))
	if err != nil {
		t.Fatalf("new trust store: %v", err)
	}

	// 1.Encrypted key without passphrase must fail with ErrPassphraseRequired
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: TransportDirect,
		Auth: SSHAuthConfig{
			Method:        "privateKey",
			Username:      "ubuntu",
			PrivateKeyPEM: encryptedPEM,
		},
	}, store, nil, nil)
	if !errors.Is(err, ErrPassphraseRequired) {
		t.Fatalf("expected ErrPassphraseRequired, got %v", err)
	}

	// 2. Unknown host key with nil prompt must fail closed with ErrHostTrustFailed
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: TransportDirect,
		Auth: SSHAuthConfig{
			Method:        "privateKey",
			Username:      "ubuntu",
			PrivateKeyPEM: encryptedPEM,
			Passphrase:    "s3cr3t-passphrase",
		},
	}, store, nil, nil)
	if !errors.Is(err, ErrHostTrustFailed) {
		t.Fatalf("expected ErrHostTrustFailed, got %v", err)
	}

	// 3. Approve host key via interactive callback and open PTY + resize
	var seenCheck HostKeyCheck
	sess, err := ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: TransportDirect,
		Auth: SSHAuthConfig{
			Method:        "privateKey",
			Username:      "ubuntu",
			PrivateKeyPEM: encryptedPEM,
			Passphrase:    "s3cr3t-passphrase",
		},
	}, store, func(check HostKeyCheck) (bool, error) {
		seenCheck = check
		return true, nil
	}, nil)
	if err != nil {
		t.Fatalf("ConnectSSH failed: %v", err)
	}
	defer sess.Close()

	expectedFP := ssh.FingerprintSHA256(srv.hostSigner.PublicKey())
	if seenCheck.Fingerprint != expectedFP || seenCheck.Changed {
		t.Fatalf("unexpected host key check: %+v (want fp %s)", seenCheck, expectedFP)
	}

	ptySess, err := sess.OpenPTY(context.Background(), 80, 24, "xterm-256color")
	if err != nil {
		t.Fatalf("OpenPTY: %v", err)
	}
	defer ptySess.Close()

	// Read greeting
	chunk, exited, _, err := ptySess.ReadChunk(4096, 2*time.Second)
	if err != nil || exited || !strings.Contains(string(chunk), "READY$") {
		t.Fatalf("expected READY$ prompt, got chunk=%q exited=%v err=%v", string(chunk), exited, err)
	}

	srv.mu.Lock()
	gotTerm, gotCols, gotRows := srv.ptyTerm, srv.ptyCols, srv.ptyRows
	srv.mu.Unlock()
	if gotTerm != "xterm-256color" || gotCols != 80 || gotRows != 24 {
		t.Fatalf("unexpected initial PTY state: term=%s %dx%d", gotTerm, gotCols, gotRows)
	}

	// Resize PTY to 132x43 and verify server receives window-change
	if err := ptySess.Resize(132, 43); err != nil {
		t.Fatalf("Resize failed: %v", err)
	}
	select {
	case dims := <-srv.resizedCh:
		if dims[0] != 132 || dims[1] != 43 {
			t.Fatalf("unexpected resized dims: %v", dims)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for SSH window-change")
	}

	// Interactive write & read + exit
	if _, err := ptySess.Write([]byte("uname -a\n")); err != nil {
		t.Fatalf("Write failed: %v", err)
	}
	var echoed strings.Builder
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		c, _, _, _ := ptySess.ReadChunk(4096, 200*time.Millisecond)
		echoed.Write(c)
		if strings.Contains(echoed.String(), "ECHO:uname -a") {
			break
		}
	}
	if !strings.Contains(echoed.String(), "ECHO:uname -a") {
		t.Fatalf("missing echoed output, got %q", echoed.String())
	}

	_, _ = ptySess.Write([]byte("exit\n"))
	for {
		_, ex, code, rerr := ptySess.ReadChunk(4096, 2*time.Second)
		if ex {
			if code != 0 || rerr != nil {
				t.Fatalf("unexpected exit: code=%d err=%v", code, rerr)
			}
			break
		}
	}

	// 4. Rotate server host key -> must trigger Changed=true / ErrHostKeyChanged until explicitly reset!
	newHostSigner, _, _ := generateTestEd25519(t, "")
	srv.hostSigner = newHostSigner
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: TransportDirect,
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ubuntu",
			Password: "pw123",
		},
	}, store, nil, nil)
	if !errors.Is(err, ErrHostKeyChanged) {
		t.Fatalf("expected ErrHostKeyChanged after host key rotation, got %v", err)
	}

	if err := store.Reset(MakeScopeKey(TransportDirect, "", "10.10.0.5", 22)); err != nil {
		t.Fatalf("reset host key: %v", err)
	}
}

func TestJumpHostCollectorAndBridgeManager(t *testing.T) {
	router := newMemRouter()
	_, targetPub, targetPEM := generateTestEd25519(t, "")

	jumpSrv := newMockSSHServer(t, "bastion", "jump-secret", nil, router)
	targetSrv := newMockSSHServer(t, "root", "", targetPub, nil)

	router.register("bastion.corp:2222", jumpSrv.serveConn)
	router.register("192.168.50.10:22", targetSrv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		// Notice: direct access to 192.168.50.10:22 is blocked from local network; ONLY reachable via bastion!
		if addr == "192.168.50.10:22" {
			return nil, errors.New("unreachable from local network")
		}
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}

	req := CollectorStartRequest{
		Transport: TransportJump,
		SSH: SSHConnectConfig{
			Identifier: "srv-lan-1",
			Host:       "192.168.50.10",
			Port:       22,
			Transport:  TransportJump,
			Auth: SSHAuthConfig{
				Method:        "privateKey",
				Username:      "root",
				PrivateKeyPEM: targetPEM,
			},
			Jump: &SSHJumpEndpoint{
				ID:   "jump-corp-1",
				Host: "bastion.corp",
				Port: 2222,
				Auth: SSHAuthConfig{
					Method:   "password",
					Username: "bastion",
					Password: "jump-secret",
				},
			},
		},
		Basic: "KIND=basic",
		Slow:  "KIND=slow",
	}
	reqBytes, _ := json.Marshal(req)
	handle := mgr.StartCollector(string(reqBytes))
	defer mgr.StopCollector(handle)

	var gotBasic, gotSlow bool
	var approvedPrompts int
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) && (!gotBasic || !gotSlow) {
		raw := mgr.PollCollector(handle, 250)
		var poll CollectorPollResponse
		if err := json.Unmarshal([]byte(raw), &poll); err != nil {
			t.Fatalf("unmarshal poll: %v", err)
		}
		if poll.State == "error" {
			t.Fatalf("collector failed: %s", poll.Error)
		}
		if poll.Prompt != nil {
			approvedPrompts++
			mgr.RespondPrompt(poll.Prompt.ID, true)
		}
		for _, line := range poll.Lines {
			if strings.Contains(line, `"kind":"basic"`) {
				gotBasic = true
			}
			if strings.Contains(line, `"kind":"containers"`) {
				gotSlow = true
			}
		}
	}

	if approvedPrompts != 2 {
		t.Fatalf("expected 2 host key prompts (jump + target), got %d", approvedPrompts)
	}
	if !gotBasic || !gotSlow {
		t.Fatalf("missing SM2 collector frames: basic=%v slow=%v", gotBasic, gotSlow)
	}
}

func TestMeshSubnetDialerFailClosed(t *testing.T) {
	router := newMemRouter()
	srv := newMockSSHServer(t, "ops", "meshpass", nil, nil)
	router.register("172.16.8.9:22", srv.serveConn)

	store, _ := NewHostKeyTrustStore("")

	// 1. Failing subnetDialer MUST fail closed and never dial direct TCP
	_, err := ConnectSSH(context.Background(), SSHConnectConfig{
		Host:       "172.16.8.9",
		Port:       22,
		Transport:  TransportMeshSubnet,
		PeerNodeID: "node-connector-1",
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ops",
			Password: "meshpass",
		},
	}, store, func(HostKeyCheck) (bool, error) { return true, nil }, func(ctx context.Context, peerID, target string) (net.Conn, error) {
		return nil, errors.New("subnet policy denied")
	})
	if err == nil || !strings.Contains(err.Error(), "subnet policy denied") {
		t.Fatalf("expected fail-closed subnet error, got %v", err)
	}

	// 2. Working subnetDialer establishes SSH session over virtual stream
	sess, err := ConnectSSH(context.Background(), SSHConnectConfig{
		Host:       "172.16.8.9",
		Port:       22,
		Transport:  TransportMeshSubnet,
		PeerNodeID: "node-connector-1",
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ops",
			Password: "meshpass",
		},
	}, store, func(HostKeyCheck) (bool, error) { return true, nil }, func(ctx context.Context, peerID, target string) (net.Conn, error) {
		if peerID != "node-connector-1" || target != "172.16.8.9:22" {
			return nil, fmt.Errorf("unexpected peer/target %s %s", peerID, target)
		}
		return router.dial(ctx, target)
	})
	if err != nil {
		t.Fatalf("Mesh subnet ConnectSSH failed: %v", err)
	}
	defer sess.Close()

	out, _, code, err := sess.RunCommand(context.Background(), "echo hello")
	if err != nil || code != 0 || !strings.Contains(out, "EXEC_OK:echo hello") {
		t.Fatalf("RunCommand over Mesh subnet failed: out=%q code=%d err=%v", out, code, err)
	}
}
