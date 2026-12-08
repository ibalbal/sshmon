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
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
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
	r   *io.PipeReader
	w   *io.PipeWriter
	loc meshVirtualAddr
	rem meshVirtualAddr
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

	mu        sync.Mutex
	ptyTerm   string
	ptyCols   uint32
	ptyRows   uint32
	resizedCh chan [2]uint32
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
	store, err := conn.NewFileTrustStore(filepath.Join(tmpDir, "known_hosts"), conn.WithUserKnownHostsPath(""))
	if err != nil {
		t.Fatalf("new trust store: %v", err)
	}

	// 1. Encrypted key without passphrase must fail with ErrPassphraseRequired
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: "direct",
		Auth: SSHAuthConfig{
			Method:        "privateKey",
			Username:      "ubuntu",
			PrivateKeyPEM: encryptedPEM,
		},
	}, store, nil, nil)
	if !errors.Is(err, ErrPassphraseRequired) {
		t.Fatalf("expected ErrPassphraseRequired, got %v", err)
	}

	// 2. Unknown host key with nil broker must fail closed with ErrHostTrustFailed
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: "direct",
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

	// 3. Approve host key via conn.Broker and open PTY + resize
	broker := conn.NewPromptBroker()
	defer broker.Close()
	promptCh, unsub := broker.Subscribe()
	defer unsub()
	var seenPrompt conn.Prompt
	promptDone := make(chan struct{})
	go func() {
		defer close(promptDone)
		if p, ok := <-promptCh; ok {
			seenPrompt = p
			_ = broker.Respond(p.PromptID, conn.PromptAnswer{
				PromptID: p.PromptID,
				Accepted: true,
			})
		}
	}()

	sess, err := ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: "direct",
		Auth: SSHAuthConfig{
			Method:        "privateKey",
			Username:      "ubuntu",
			PrivateKeyPEM: encryptedPEM,
			Passphrase:    "s3cr3t-passphrase",
		},
	}, store, broker, nil)
	if err != nil {
		t.Fatalf("ConnectSSH failed: %v", err)
	}
	defer sess.Close()
	<-promptDone

	expectedFP := ssh.FingerprintSHA256(srv.hostSigner.PublicKey())
	if seenPrompt.Fingerprint != expectedFP || seenPrompt.Kind != sshcore.PromptHostKeyUnknown {
		t.Fatalf("unexpected host key prompt: %+v (want kind=%s fp=%s)", seenPrompt, sshcore.PromptHostKeyUnknown, expectedFP)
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

	// 4. Rotate server host key -> must trigger ErrHostKeyChanged until explicitly reset!
	newHostSigner, _, _ := generateTestEd25519(t, "")
	srv.hostSigner = newHostSigner
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:      "10.10.0.5",
		Port:      22,
		Transport: "direct",
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ubuntu",
			Password: "pw123",
		},
	}, store, nil, nil)
	if !errors.Is(err, ErrHostKeyChanged) {
		t.Fatalf("expected ErrHostKeyChanged after host key rotation, got %v", err)
	}

	if err := store.Reset("10.10.0.5", 22); err != nil {
		t.Fatalf("reset host key: %v", err)
	}
}

func TestJumpHostCollectorAndBridgeManager(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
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
		Transport: "jump",
		SSH: SSHConnectConfig{
			Identifier: "srv-lan-1",
			Host:       "192.168.50.10",
			Port:       22,
			Transport:  "jump",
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

	store, err := conn.NewFileTrustStore("", conn.WithUserKnownHostsPath(""))
	if err != nil {
		t.Fatalf("new in-memory trust store: %v", err)
	}
	broker := conn.NewPromptBroker()
	defer broker.Close()
	promptCh, unsub := broker.Subscribe()
	defer unsub()
	go func() {
		for p := range promptCh {
			_ = broker.Respond(p.PromptID, conn.PromptAnswer{
				PromptID: p.PromptID,
				Accepted: true,
			})
		}
	}()

	// 1. Failing subnetDialer MUST fail closed and never dial direct TCP
	_, err = ConnectSSH(context.Background(), SSHConnectConfig{
		Host:       "172.16.8.9",
		Port:       22,
		Transport:  "mesh_subnet",
		PeerNodeID: "node-connector-1",
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ops",
			Password: "meshpass",
		},
	}, store, broker, func(ctx context.Context, peerID, target string) (net.Conn, error) {
		return nil, errors.New("subnet policy denied")
	})
	if err == nil || !strings.Contains(err.Error(), "subnet policy denied") {
		t.Fatalf("expected fail-closed subnet error, got %v", err)
	}

	// 2. Working subnetDialer establishes SSH session over virtual stream
	sess, err := ConnectSSH(context.Background(), SSHConnectConfig{
		Host:       "172.16.8.9",
		Port:       22,
		Transport:  "mesh_subnet",
		PeerNodeID: "node-connector-1",
		Auth: SSHAuthConfig{
			Method:   "password",
			Username: "ops",
			Password: "meshpass",
		},
	}, store, broker, func(ctx context.Context, peerID, target string) (net.Conn, error) {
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

func TestNormalizeJumpChainAndToSSHCoreRequest(t *testing.T) {
	// 1. normalizeJumpChain promotes single-hop Jump into JumpChain and clears Jump.
	rawReq := sshcore.ConnectionRequest{
		Host:     "10.0.1.20",
		Port:     22,
		Username: "root",
		Jump: &sshcore.JumpConfig{
			ID:       "bastion-1",
			Host:     "jump.example.com",
			Port:     2222,
			Username: "ops",
		},
	}
	norm := normalizeJumpChain(rawReq)
	if norm.Jump != nil {
		t.Fatalf("expected norm.Jump == nil, got %+v", norm.Jump)
	}
	if len(norm.JumpChain) != 1 || norm.JumpChain[0].Host != "jump.example.com" || norm.JumpChain[0].Port != 2222 {
		t.Fatalf("expected promoted single-hop JumpChain, got %+v", norm.JumpChain)
	}

	// 2. Existing JumpChain takes precedence and Jump is still cleared.
	bothReq := sshcore.ConnectionRequest{
		Host:     "10.0.1.20",
		Port:     22,
		Username: "root",
		Jump:     &sshcore.JumpConfig{Host: "legacy.example.com", Port: 22, Username: "old"},
		JumpChain: []sshcore.JumpConfig{
			{Host: "hop1.example.com", Port: 22, Username: "u1"},
			{Host: "hop2.example.com", Port: 2200, Username: "u2"},
		},
	}
	normBoth := normalizeJumpChain(bothReq)
	if normBoth.Jump != nil || len(normBoth.JumpChain) != 2 || normBoth.JumpChain[0].Host != "hop1.example.com" {
		t.Fatalf("unexpected normalized dual jump request: jump=%+v chain=%+v", normBoth.Jump, normBoth.JumpChain)
	}

	// 3. planSSHConnectConfig promotes SSHConnectConfig.Jump into JumpChain with req.Jump == nil.
	planner := (&BridgeManager{}).planner(nil)
	planJump, converted, err := planSSHConnectConfig(context.Background(), planner, SSHConnectConfig{
		Identifier: "srv-jump-norm",
		Host:       "192.168.10.5",
		Port:       22,
		Transport:  "jump",
		Auth:       SSHAuthConfig{Method: "password", Username: "ubuntu", Password: "pw"},
		Jump: &SSHJumpEndpoint{
			ID:   "j1",
			Host: "bastion.example.com",
			Port: 2222,
			Auth: SSHAuthConfig{Method: "password", Username: "jumpuser", Password: "jpw"},
		},
	}, conn.StreamKindPTY)
	if err != nil {
		t.Fatalf("planSSHConnectConfig jump failed: %v", err)
	}
	if len(planJump.Candidates) == 0 || planJump.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("unexpected jump plan candidates: %+v", planJump.Candidates)
	}
	if converted.Jump != nil {
		t.Fatalf("expected converted.Jump == nil, got %+v", converted.Jump)
	}
	if len(converted.JumpChain) != 1 || converted.JumpChain[0].Host != "bastion.example.com" || converted.JumpChain[0].Port != 2222 {
		t.Fatalf("unexpected JumpChain from planSSHConnectConfig: %+v", converted.JumpChain)
	}

	// 4. Hop-0 empty Host is allowed for mesh_host_ssh jump chains (matches sshcore.EffectiveJumpChain).
	planHostSSH, hostSSHJump, err := planSSHConnectConfig(context.Background(), planner, SSHConnectConfig{
		Identifier: "srv-hssh-jump",
		Host:       "10.50.0.9",
		Port:       22,
		Transport:  "mesh_host_ssh",
		PeerNodeID: "node-bastion-1",
		Auth:       SSHAuthConfig{Method: "password", Username: "root", Password: "pw"},
		Jump: &SSHJumpEndpoint{
			Host: "",
			Port: 22,
			Auth: SSHAuthConfig{Method: "password", Username: "macuser", Password: "mpw"},
		},
	}, conn.StreamKindPTY)
	if err != nil {
		t.Fatalf("planSSHConnectConfig mesh_host_ssh empty hop-0 failed: %v", err)
	}
	if len(planHostSSH.Candidates) == 0 || planHostSSH.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("unexpected mesh_host_ssh jump plan candidates: %+v", planHostSSH.Candidates)
	}
	if hostSSHJump.Jump != nil || len(hostSSHJump.JumpChain) != 1 || hostSSHJump.PeerRoute != sshcore.PeerRouteHostSSH {
		t.Fatalf("unexpected mesh_host_ssh jump request: %+v", hostSSHJump)
	}
	if hostSSHJump.JumpChain[0].Host != "" {
		t.Fatalf("expected hop-0 host kept empty for scoped trust name, got %q", hostSSHJump.JumpChain[0].Host)
	}
	target, err := targetFromConnectionRequest(hostSSHJump, "mesh_host_ssh")
	if err != nil || target.PeerService != proto.PeerServiceHostSSH {
		t.Fatalf("targetFromConnectionRequest failed: target=%+v err=%v", target, err)
	}
}

func TestLegacyKnownHostsJSONMigratesOnceOnEngineInit(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	stateDir := t.TempDir()

	_, pubDirect, _ := generateTestEd25519(t, "")
	_, pubOther, _ := generateTestEd25519(t, "")
	_, pubPeer, _ := generateTestEd25519(t, "")

	legacyEntries := []map[string]any{
		{
			"scopeKey":    "direct:10.40.0.5:22",
			"target":      "10.40.0.5:22",
			"keyType":     pubDirect.Type(),
			"fingerprint": ssh.FingerprintSHA256(pubDirect),
			"trustedAt":   time.Now().UTC().Format(time.RFC3339),
		},
		{
			"scopeKey":    "mesh-host-ssh:Node-Peer-9",
			"target":      "mesh-host-ssh:node-peer-9",
			"keyType":     pubPeer.Type(),
			"fingerprint": ssh.FingerprintSHA256(pubPeer),
			"trustedAt":   time.Now().UTC().Format(time.RFC3339),
		},
	}
	raw, _ := json.Marshal(legacyEntries)
	legacyPath := filepath.Join(stateDir, "known_hosts.json")
	if err := os.WriteFile(legacyPath, raw, 0o600); err != nil {
		t.Fatalf("write legacy known_hosts.json: %v", err)
	}

	eng, err := NewMeshMobileEngine(stateDir)
	if err != nil {
		t.Fatalf("NewMeshMobileEngine: %v", err)
	}
	defer eng.Close()

	// Legacy file must be renamed once to .migrated.
	if _, err := os.Stat(legacyPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected legacy known_hosts.json to be renamed, stat err=%v", err)
	}
	if _, err := os.Stat(legacyPath + ".migrated"); err != nil {
		t.Fatalf("expected known_hosts.json.migrated to exist: %v", err)
	}

	// Wrong key for migrated pin reports TrustChanged.
	if res, err := eng.TrustStore().Check("10.40.0.5", 22, pubOther); err != nil || res != conn.TrustChanged {
		t.Fatalf("expected TrustChanged for wrong key, got res=%q err=%v", res, err)
	}
	// Matching key reports TrustKnown and auto-promotes into OpenSSH known_hosts.
	if res, err := eng.TrustStore().Check("10.40.0.5", 22, pubDirect); err != nil || res != conn.TrustKnown {
		t.Fatalf("expected TrustKnown for migrated direct key, got res=%q err=%v", res, err)
	}
	if res, err := eng.TrustStore().Check(sshcore.HostSSHKnownHostAlias("Node-Peer-9"), 22, pubPeer); err != nil || res != conn.TrustKnown {
		t.Fatalf("expected TrustKnown for migrated hostSSH key, got res=%q err=%v", res, err)
	}

	// Re-opening engine is idempotent and keeps promoted pins in known_hosts.
	eng2, err := NewMeshMobileEngine(stateDir)
	if err != nil {
		t.Fatalf("second NewMeshMobileEngine: %v", err)
	}
	defer eng2.Close()
	if rep := eng2.TrustStore().MigrationReport(); rep.JSONMigrated {
		t.Fatalf("expected legacy JSON migration to run only once, got %+v", rep)
	}
	entries, err := eng2.TrustStore().List()
	if err != nil || len(entries) != 2 {
		t.Fatalf("expected 2 promoted entries after re-init, got len=%d err=%v entries=%+v", len(entries), err, entries)
	}
}

func TestPromptPollAdapterSingleDeliveryAndQ3RespondFields(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("Init: %v", err)
	}

	ansCh := make(chan conn.PromptAnswer, 1)
	errCh := make(chan error, 1)
	go func() {
		ans, err := mgr.promptBroker().Ask(context.Background(), conn.Prompt{
			SessionID: "sess-q3",
			Kind:      sshcore.PromptChallenge,
			Host:      "challenge.example.com",
			Port:      22,
			Username:  "alice",
			Questions: []sshcore.PromptQuestion{{Text: "Token 1:"}, {Text: "Token 2:", Echo: true}},
		})
		ansCh <- ans
		errCh <- err
	}()

	// First poll delivers prompt once.
	raw1 := mgr.MeshCall(`{"action":"pollSSHPrompts","sessionId":"sess-q3","timeoutMs":1000}`)
	var p1 struct {
		OK      bool          `json:"ok"`
		Prompts []conn.Prompt `json:"prompts"`
	}
	if err := json.Unmarshal([]byte(raw1), &p1); err != nil || !p1.OK || len(p1.Prompts) != 1 {
		t.Fatalf("expected 1 prompt on first poll, got raw=%s err=%v", raw1, err)
	}
	pid := p1.Prompts[0].PromptID

	// Second poll while still pending must NOT re-deliver the same prompt.
	raw2 := mgr.MeshCall(`{"action":"pollSSHPrompts","sessionId":"sess-q3","timeoutMs":40}`)
	var p2 struct {
		OK      bool          `json:"ok"`
		Prompts []conn.Prompt `json:"prompts"`
	}
	if err := json.Unmarshal([]byte(raw2), &p2); err != nil || !p2.OK || len(p2.Prompts) != 0 {
		t.Fatalf("expected 0 prompts on duplicate poll, got raw=%s err=%v", raw2, err)
	}

	// respondSSHPrompt forwards full §8 Q3 answers/secret/remember fields.
	respReq, _ := json.Marshal(map[string]any{
		"action":   "respondSSHPrompt",
		"promptId": pid,
		"accepted": true,
		"remember": true,
		"answers":  []string{"111111", "222222"},
	})
	respRaw := mgr.MeshCall(string(respReq))
	var r1 struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal([]byte(respRaw), &r1); err != nil || !r1.OK {
		t.Fatalf("respondSSHPrompt failed: raw=%s err=%v", respRaw, err)
	}
	if err := <-errCh; err != nil {
		t.Fatalf("Ask returned error: %v", err)
	}
	gotAns := <-ansCh
	if !gotAns.Accepted || !gotAns.Remember || len(gotAns.Answers) != 2 || gotAns.Answers[0] != "111111" || gotAns.Answers[1] != "222222" {
		t.Fatalf("unexpected prompt answer: %+v", gotAns)
	}

	// Duplicate respond must return ok: false.
	dupRaw := mgr.MeshCall(string(respReq))
	var rDup struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal([]byte(dupRaw), &rDup); err != nil || rDup.OK {
		t.Fatalf("expected ok=false on duplicate respondSSHPrompt, got raw=%s err=%v", dupRaw, err)
	}

	// Test legacy trustHostKey / listHostKeys / resetHostKey with authorized_keys text.
	_, pub, _ := generateTestEd25519(t, "")
	pubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))
	trustReq, _ := json.Marshal(map[string]any{
		"action":    "trustHostKey",
		"scopeKey":  "direct:10.55.0.1:2222",
		"publicKey": pubLine,
	})
	if raw := mgr.MeshCall(string(trustReq)); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("trustHostKey failed: %s", raw)
	}
	listRaw := mgr.MeshCall(`{"action":"listHostKeys"}`)
	var listResp struct {
		OK       bool              `json:"ok"`
		HostKeys []conn.TrustEntry `json:"hostKeys"`
	}
	if err := json.Unmarshal([]byte(listRaw), &listResp); err != nil || !listResp.OK || len(listResp.HostKeys) != 1 || listResp.HostKeys[0].Host != "10.55.0.1" || listResp.HostKeys[0].Port != 2222 {
		t.Fatalf("unexpected listHostKeys response: raw=%s err=%v", listRaw, err)
	}
	if raw := mgr.MeshCall(`{"action":"resetHostKey","scopeKey":"direct:10.55.0.1:2222"}`); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("resetHostKey failed: %s", raw)
	}
	if entries, err := mgr.getEngineOrNil().TrustStore().List(); err != nil || len(entries) != 0 {
		t.Fatalf("expected empty trust store after resetHostKey, got entries=%+v err=%v", entries, err)
	}
}
