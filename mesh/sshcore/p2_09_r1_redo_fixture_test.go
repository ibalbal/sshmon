package sshcore

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

// r1Server is a real x/crypto SSH server that counts every authentication
// request packet it receives per method (AuthLogCallback is invoked for each
// non-query userauth request), plus completed handshakes and sessions.
type r1Server struct {
	host       string
	port       int
	mu         sync.Mutex
	methods    map[string]int
	handshakes atomic.Int32
	sessions   atomic.Int32
	conns      []*ssh.ServerConn
}

func (s *r1Server) count(method string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.methods[method]
}

func (s *r1Server) snapshot() map[string]int {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make(map[string]int, len(s.methods))
	for k, v := range s.methods {
		out[k] = v
	}
	return out
}

func (s *r1Server) total() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for m, c := range s.methods {
		if m != "none" {
			n += c
		}
	}
	return n
}

func (s *r1Server) dropAll() {
	s.mu.Lock()
	conns := s.conns
	s.conns = nil
	s.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func startR1Server(t *testing.T, vnet *memNet, cfg *ssh.ServerConfig) *r1Server {
	t.Helper()
	hostSigner, _, _ := generateTestKey(t, "")
	cfg.AddHostKey(hostSigner)
	srv := &r1Server{methods: make(map[string]int)}
	prevLog := cfg.AuthLogCallback
	cfg.AuthLogCallback = func(c ssh.ConnMetadata, method string, err error) {
		srv.mu.Lock()
		srv.methods[method]++
		srv.mu.Unlock()
		if prevLog != nil {
			prevLog(c, method, err)
		}
	}
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close(); srv.dropAll() })
	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				srv.handshakes.Add(1)
				srv.mu.Lock()
				srv.conns = append(srv.conns, sc)
				srv.mu.Unlock()
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					if ch.ChannelType() == "session" {
						srv.sessions.Add(1)
						channel, creqs, aerr := ch.Accept()
						if aerr == nil {
							go ssh.DiscardRequests(creqs)
							_ = channel.Close()
						}
						continue
					}
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()
	h, p, _ := net.SplitHostPort(ln.Addr().String())
	srv.host = h
	srv.port, _ = strconv.Atoi(p)
	return srv
}

func r1Opts(vnet *memNet, broker PromptAsker, sid string) DialOptions {
	return DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: sid,
	}
}

// r1Agent serves a single key over the ssh-agent protocol through the
// agentDialUnix seam; sign behaviour is controlled by signFn.
type r1Agent struct {
	agent.Agent
	signFn func() error
}

func (a *r1Agent) Sign(key ssh.PublicKey, data []byte) (*ssh.Signature, error) {
	if err := a.signFn(); err != nil {
		return nil, err
	}
	return a.Agent.Sign(key, data)
}

func (a *r1Agent) SignWithFlags(key ssh.PublicKey, data []byte, flags agent.SignatureFlags) (*ssh.Signature, error) {
	if err := a.signFn(); err != nil {
		return nil, err
	}
	return a.Agent.(agent.ExtendedAgent).SignWithFlags(key, data, flags)
}

func (a *r1Agent) Extension(string, []byte) ([]byte, error) {
	return nil, agent.ErrExtensionUnsupported
}

func installR1Agent(t *testing.T, sock string, signFn func() error) ssh.PublicKey {
	t.Helper()
	pubRaw, privRaw, _ := ed25519.GenerateKey(rand.Reader)
	keyring := agent.NewKeyring()
	if err := keyring.Add(agent.AddedKey{PrivateKey: privRaw, Comment: "r1-agent"}); err != nil {
		t.Fatal(err)
	}
	ag := &r1Agent{Agent: keyring, signFn: signFn}
	prev := agentDialUnix
	agentDialUnix = func(path string) (net.Conn, error) {
		if ExpandPath(path) != sock {
			return nil, errors.New("unexpected agent socket " + path)
		}
		c1, c2 := newMemConnPair("r1-agent-client", sock)
		go func() {
			defer c2.Close()
			_ = agent.ServeAgent(ag, c2)
		}()
		return c1, nil
	}
	t.Cleanup(func() { agentDialUnix = prev })
	pub, _ := ssh.NewPublicKey(pubRaw)
	return pub
}

var _ io.Closer = (*memConn)(nil)

// r1PromptCounter is a broker that records every prompt and answers via fn.
type r1PromptCounter struct {
	mu    sync.Mutex
	kinds []string
	fn    func(PromptItem) (PromptResponse, error)
}

func (b *r1PromptCounter) Ask(_ context.Context, item PromptItem) (PromptResponse, error) {
	b.mu.Lock()
	b.kinds = append(b.kinds, item.Kind)
	b.mu.Unlock()
	return b.fn(item)
}

func (b *r1PromptCounter) count() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.kinds)
}

// declaredIdentity builds the factor-free identity a request declares (fixed
// record ID), for field-sensitivity assertions.
func declaredIdentity(t *testing.T, req ConnectionRequest) AuthIdentity {
	t.Helper()
	if req.ServerID == "" && req.CredentialRevision == "" {
		req.CredentialRevision = "fixed-record"
	}
	d, err := DeclareAuth(req, IdentityContext{})
	if err != nil {
		t.Fatalf("DeclareAuth: %v", err)
	}
	return newAuthIdentity(d.header, d.endpoints)
}
