package connsvc

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

type p209SSHServer struct {
	addr             string
	hostKey          ssh.PublicKey
	dials            atomic.Int32
	passwordAttempts atomic.Int32
	kbdIntAttempts   atomic.Int32
	pubkeyAttempts   atomic.Int32
	certAttempts     atomic.Int32
	authSuccesses    atomic.Int32
	sessionChannels  atomic.Int32
	shellsStarted    atomic.Int32

	mu          sync.Mutex
	activeConns []*ssh.ServerConn
	shellCh     chan ssh.Channel
	requests    []string // session requests in order: "env:K=V", "exec:CMD", "shell"

	// handshakeGate, when set, holds every new connection before its
	// handshake until the channel closes; gateWaiters counts held ones.
	handshakeGate atomic.Pointer[chan struct{}]
	gateWaiters   atomic.Int32
}

// sessionRequests returns the session requests the server has seen.
func (s *p209SSHServer) sessionRequests() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.requests...)
}

func (s *p209SSHServer) record(r string) {
	s.mu.Lock()
	s.requests = append(s.requests, r)
	s.mu.Unlock()
}

type p209SSHServerSpec struct {
	addr            string
	user            string
	password        string
	passwords       []string
	kbdIntPassword  string
	allowedPubs     []ssh.PublicKey
	allowedCA       ssh.PublicKey
	allowForward    bool
	blockHandshake  <-chan struct{}
	onHandshakeHook func()
	// onPassword runs inside the password callback before the verdict (a
	// barrier for the authentication-method window).
	onPassword func()
	mem        *p209MemNet
}

func startP209SSHServer(t *testing.T, spec p209SSHServerSpec) *p209SSHServer {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostSigner, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	srv := &p209SSHServer{
		addr:    spec.addr,
		hostKey: hostSigner.PublicKey(),
		shellCh: make(chan ssh.Channel, 16),
	}
	cfg := &ssh.ServerConfig{ServerVersion: "SSH-2.0-AirTTYP209Test_1.0"}
	cfg.AddHostKey(hostSigner)

	validPasswords := append([]string(nil), spec.passwords...)
	if spec.password != "" {
		validPasswords = append(validPasswords, spec.password)
	}
	checkPW := func(pass string) bool {
		for _, want := range validPasswords {
			if pass == want {
				return true
			}
		}
		return false
	}
	if len(validPasswords) > 0 {
		cfg.PasswordCallback = func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			srv.passwordAttempts.Add(1)
			if spec.onPassword != nil {
				spec.onPassword()
			}
			if c.User() == spec.user && checkPW(string(pass)) {
				return nil, nil
			}
			return nil, errors.New("password rejected")
		}
	}
	if spec.kbdIntPassword != "" {
		cfg.KeyboardInteractiveCallback = func(c ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			srv.kbdIntAttempts.Add(1)
			ans, cerr := client("", "", []string{c.User() + "@host's password:"}, []bool{false})
			if cerr != nil {
				return nil, cerr
			}
			if c.User() == spec.user && len(ans) == 1 && ans[0] == spec.kbdIntPassword {
				return nil, nil
			}
			return nil, errors.New("kbdint password rejected")
		}
	}
	if len(spec.allowedPubs) > 0 || spec.allowedCA != nil {
		cfg.PublicKeyCallback = func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			srv.pubkeyAttempts.Add(1)
			if c.User() != spec.user {
				return nil, errors.New("user rejected")
			}
			if cert, ok := key.(*ssh.Certificate); ok && spec.allowedCA != nil {
				srv.certAttempts.Add(1)
				checker := &ssh.CertChecker{
					IsUserAuthority: func(auth ssh.PublicKey) bool {
						return bytes.Equal(auth.Marshal(), spec.allowedCA.Marshal())
					},
				}
				if err := checker.CheckCert(c.User(), cert); err == nil {
					return nil, nil
				}
				return nil, errors.New("cert rejected")
			}
			for _, allowed := range spec.allowedPubs {
				if bytes.Equal(key.Marshal(), allowed.Marshal()) {
					return nil, nil
				}
			}
			return nil, errors.New("pubkey rejected")
		}
	}
	if len(validPasswords) == 0 && spec.kbdIntPassword == "" && len(spec.allowedPubs) == 0 && spec.allowedCA == nil {
		cfg.NoClientAuth = true
	}

	ln := spec.mem.Listen(spec.addr)
	t.Cleanup(func() {
		_ = ln.Close()
		srv.dropAllConns()
	})
	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			srv.dials.Add(1)
			go srv.serveConn(raw, cfg, spec)
		}
	}()
	return srv
}

func (s *p209SSHServer) dropAllConns() {
	s.mu.Lock()
	conns := s.activeConns
	s.activeConns = nil
	s.mu.Unlock()
	for _, sc := range conns {
		_ = sc.Close()
	}
}

func (s *p209SSHServer) serveConn(raw net.Conn, cfg *ssh.ServerConfig, spec p209SSHServerSpec) {
	defer raw.Close()
	if gate := s.handshakeGate.Load(); gate != nil {
		s.gateWaiters.Add(1)
		<-*gate
	}
	if spec.onHandshakeHook != nil {
		spec.onHandshakeHook()
	}
	if spec.blockHandshake != nil {
		<-spec.blockHandshake
		return
	}
	sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	s.authSuccesses.Add(1)
	s.mu.Lock()
	s.activeConns = append(s.activeConns, sc)
	s.mu.Unlock()
	defer sc.Close()

	go func() {
		for req := range reqs {
			if req.WantReply {
				_ = req.Reply(req.Type == "keepalive@openssh.com", nil)
			}
		}
	}()
	for newCh := range chans {
		switch newCh.ChannelType() {
		case "direct-tcpip":
			if !spec.allowForward {
				_ = newCh.Reject(ssh.Prohibited, "forwarding disabled")
				continue
			}
			var payload struct {
				DestAddr string
				DestPort uint32
				OrigAddr string
				OrigPort uint32
			}
			if err := ssh.Unmarshal(newCh.ExtraData(), &payload); err != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, "bad payload")
				continue
			}
			targetAddr := net.JoinHostPort(payload.DestAddr, fmt.Sprintf("%d", payload.DestPort))
			upstream, err := spec.mem.Dial(context.Background(), targetAddr)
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
				done := make(chan struct{})
				go func() {
					_, _ = io.Copy(upstream, ch)
					close(done)
				}()
				_, _ = io.Copy(ch, upstream)
				<-done
			}()
		case "session":
			s.sessionChannels.Add(1)
			ch, chReqs, err := newCh.Accept()
			if err != nil {
				continue
			}
			go s.serveSession(ch, chReqs)
		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
}

func (s *p209SSHServer) serveSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	defer ch.Close()
	for req := range reqs {
		switch req.Type {
		case "pty-req", "window-change", "env":
			if req.Type == "env" {
				var kv struct{ Name, Value string }
				if ssh.Unmarshal(req.Payload, &kv) == nil {
					s.record("env:" + kv.Name + "=" + kv.Value)
				}
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
		case "shell":
			s.record("shell")
			s.shellsStarted.Add(1)
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			_, _ = io.WriteString(ch, ptyGreeting)
			select {
			case s.shellCh <- ch:
			default:
			}
			go ssh.DiscardRequests(reqs)
			buf := make([]byte, 256)
			for {
				n, err := ch.Read(buf)
				if n > 0 {
					_, _ = ch.Write(buf[:n])
				}
				if err != nil {
					return
				}
			}
		case "subsystem":
			var sub struct{ Name string }
			if ssh.Unmarshal(req.Payload, &sub) != nil || sub.Name != "sftp" {
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
				continue
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			srv := sftp.NewRequestServer(ch, sftp.InMemHandler())
			_ = srv.Serve()
			_ = srv.Close()
			return
		case "exec":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			var execPayload struct{ Command string }
			_ = ssh.Unmarshal(req.Payload, &execPayload)
			s.record("exec:" + execPayload.Command)
			if strings.Contains(execPayload.Command, "sh -s") {
				script, _ := io.ReadAll(ch)
				if strings.Contains(string(script), "monitor") {
					_, _ = io.WriteString(ch, "SM2\t{\"kind\":\"basic\"}\n")
					ssh.DiscardRequests(reqs)
				} else {
					_, _ = ch.Write(script)
				}
			} else {
				_, _ = io.WriteString(ch, "Linux p209-fixture 6.0\n")
			}
			_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
			return
		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}
