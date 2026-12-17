package sshcore

import (
	"context"
	"errors"
	"io"
	"net"
	"path/filepath"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// P2-09 rework 1 · R1-W · K1-6 (review P1-1): transit prefix borrowing needs
// proof that this request's material is the recorded factor. A hop without
// inline material is no such proof, and neither is an encrypted PEM that
// cannot be opened.

// rw1HopServer is a real SSH bastion that forwards direct-tcpip channels over
// the in-memory network and counts completed handshakes.
type rw1HopServer struct {
	host       string
	port       int
	handshakes atomic.Int32
}

func startRW1HopServer(t *testing.T, vnet *memNet, cfg *ssh.ServerConfig) *rw1HopServer {
	t.Helper()
	hostSigner, _, _ := generateTestKey(t, "")
	cfg.AddHostKey(hostSigner)
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	srv := &rw1HopServer{}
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
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for nc := range chans {
					var dest struct {
						Host       string
						Port       uint32
						OriginHost string
						OriginPort uint32
					}
					if nc.ChannelType() != "direct-tcpip" || ssh.Unmarshal(nc.ExtraData(), &dest) != nil {
						_ = nc.Reject(ssh.UnknownChannelType, "forward only")
						continue
					}
					up, derr := vnet.Dial(context.Background(), net.JoinHostPort(dest.Host, strconv.Itoa(int(dest.Port))))
					if derr != nil {
						_ = nc.Reject(ssh.ConnectionFailed, derr.Error())
						continue
					}
					ch, creqs, cerr := nc.Accept()
					if cerr != nil {
						_ = up.Close()
						continue
					}
					go ssh.DiscardRequests(creqs)
					go func() { _, _ = io.Copy(up, ch); _ = up.Close() }()
					go func() { _, _ = io.Copy(ch, up); _ = ch.Close() }()
				}
			}(raw)
		}
	}()
	h, p, _ := net.SplitHostPort(ln.Addr().String())
	srv.host = h
	srv.port, _ = strconv.Atoi(p)
	return srv
}

type rw1TransitFixture struct {
	vnet    *memNet
	hop     *rw1HopServer
	targets []*r1Server
	pool    *Pool
}

func newRW1TransitFixture(t *testing.T, hopCfg *ssh.ServerConfig) *rw1TransitFixture {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	f := &rw1TransitFixture{vnet: newMemNet(), pool: NewPool()}
	t.Cleanup(f.pool.Close)
	f.hop = startRW1HopServer(t, f.vnet, hopCfg)
	for i := 0; i < 2; i++ {
		f.targets = append(f.targets, startR1Server(t, f.vnet, &ssh.ServerConfig{
			PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
				if string(pw) == "app-pw" {
					return nil, nil
				}
				return nil, errors.New("rejected")
			},
		}))
	}
	return f
}

func (f *rw1TransitFixture) authenticate(t *testing.T, target int, hop JumpConfig, material ...CredentialResult) (*PooledClient, error) {
	t.Helper()
	srv := f.targets[target]
	hop.Host, hop.Port = f.hop.host, f.hop.port
	req := rw1Revise(ConnectionRequest{
		ServerID: "rw1-transit-target", Host: srv.host, Port: srv.port, Username: "app",
		AuthMethod: "password", JumpChain: []JumpConfig{hop},
	})
	opts := r1Opts(f.vnet, nil, "rw1-transit")
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if hop.CredentialRevision != "" {
		req.JumpChain[0].CredentialRevision = hop.CredentialRevision
	}
	var endpoint CredentialResult
	if len(material) > 0 {
		endpoint = material[0]
	}
	opts = fixtureCredentials(opts, endpoint, fixturePassword("app-pw"))
	return f.pool.Authenticate(ctx, req, opts)
}

func TestP209RW1TransitUnrestrictedAgentNeedsNewAuth(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "agent.sock")
	agentPub := installR1Agent(t, sock, func() error { return nil })
	f := newRW1TransitFixture(t, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			if string(k.Marshal()) == string(agentPub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("unknown key")
		},
	})
	hop := JumpConfig{ID: "agent-bastion", Username: "jump", AuthMethod: "agent", IdentityAgent: sock}
	a, err := f.authenticate(t, 0, hop)
	if err != nil {
		t.Fatalf("target A through the agent bastion: %v", err)
	}
	defer a.Release()
	b, err := f.authenticate(t, 1, hop)
	if err != nil {
		t.Fatalf("target B through the agent bastion: %v", err)
	}
	defer b.Release()
	if got := f.hop.handshakes.Load(); got != 2 {
		t.Fatalf("bastion handshakes = %d, want 2: a hop whose only factor came from an unrestricted agent must authenticate again", got)
	}
}

func TestP209RW1TransitEncryptedPEMUnverifiable(t *testing.T) {
	_, pubA, pemA := generateTestKey(t, "")
	_, _, encryptedB := generateTestKey(t, "pp-b")
	f := newRW1TransitFixture(t, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			if string(k.Marshal()) == string(pubA.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("unknown key")
		},
	})
	declared := string(ssh.MarshalAuthorizedKey(pubA))
	hop := JumpConfig{ID: "key-bastion", Username: "jump", AuthMethod: "privateKey",
		ExpectedPublicKey: declared, RequireInlinePrivateKey: true}
	a, err := f.authenticate(t, 0, hop, CredentialResult{PrivateKeyPEM: pemA})
	if err != nil {
		t.Fatalf("target A through the key bastion: %v", err)
	}
	defer a.Release()
	// Same declared public key, but this request's PEM is another, encrypted
	// key without its passphrase: it cannot be shown to be the recorded factor.
	hop.CredentialRevision = "encrypted-b"
	b, err := f.authenticate(t, 1, hop, CredentialResult{PrivateKeyPEM: encryptedB})
	if err == nil {
		defer b.Release()
		if f.hop.handshakes.Load() == 1 {
			t.Fatal("borrowed the bastion transit for an unverifiable encrypted PEM")
		}
	}
}
