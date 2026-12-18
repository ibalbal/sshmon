package sshcore

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func r1PubkeyOrPasswordServer(t *testing.T, vnet *memNet, allowed ssh.PublicKey, password string) *r1Server {
	t.Helper()
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if allowed != nil && bytes.Equal(key.Marshal(), allowed.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("pubkey rejected")
		},
		PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if password != "" && string(pass) == password {
				return nil, nil
			}
			return nil, errors.New("password rejected")
		},
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			// Accepts without asking any question: the bypass a cancelled
			// attempt must never reach (x/crypto client_auth.go:549–555).
			if _, err := client("", "", nil, nil); err != nil {
				return nil, err
			}
			return nil, nil
		},
	}
	return startR1Server(t, vnet, cfg)
}

// A01 / C1 P0-4: a native ssh-agent refusing to sign must terminate the attempt
// before any fallback password request reaches the server.
func TestP209R1NativeAgentRefusalStopsPasswordFallback(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	const sock = "/tmp/airtty-r1-a01.sock"
	agentPub := installR1Agent(t, sock, func() error { return errors.New("agent refused to sign") })
	srv := r1PubkeyOrPasswordServer(t, vnet, agentPub, "pw-ok")
	pool := NewPool()
	defer pool.Close()

	for _, method := range []string{"automatic", "agent"} {
		t.Run(method, func(t *testing.T) {
			req := ConnectionRequest{
				ServerID: "srv-r1-a01-" + method, Host: srv.host, Port: srv.port, Username: "ops",
				AuthMethod: method, IdentityAgent: sock,
			}
			pc, err := r1Dial(context.Background(), pool, req, fixtureCredentials(r1Opts(vnet, nil, ""), fixturePassword("pw-ok")))
			if pc != nil {
				pc.Release()
			}
			if !errors.Is(err, ErrAuthFailed) {
				t.Errorf("agent refusal: err=%v, want ErrAuthFailed", err)
			}
			if n := srv.count("password") + srv.count("keyboard-interactive"); n != 0 {
				t.Errorf("fallback auth packets after agent refusal = %d, want 0 (server log %v)", n, srv.snapshot())
			}
			if srv.handshakes.Load() != 0 || srv.sessions.Load() != 0 {
				t.Errorf("handshakes=%d sessions=%d after agent refusal, want 0/0", srv.handshakes.Load(), srv.sessions.Load())
			}
		})
	}
}

// A02: a hung agent sign is bounded by the attempt and no later method runs.
func TestP209R1HungAgentSignTimeoutAbortsAttempt(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	const sock = "/tmp/airtty-r1-a02.sock"
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	agentPub := installR1Agent(t, sock, func() error { <-release; return errors.New("released") })
	srv := r1PubkeyOrPasswordServer(t, vnet, agentPub, "pw-ok")
	pool := NewPool()
	defer pool.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	started := time.Now()
	pc, err := r1Dial(ctx, pool, ConnectionRequest{
		ServerID: "srv-r1-a02", Host: srv.host, Port: srv.port, Username: "ops",
		AuthMethod: "automatic", IdentityAgent: sock,
	}, fixtureCredentials(r1Opts(vnet, nil, ""), fixturePassword("pw-ok")))
	if pc != nil {
		pc.Release()
	}
	if err == nil {
		t.Fatal("hung agent sign authenticated, want error")
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("hung agent sign returned after %v, want bounded", elapsed)
	}
	if n := srv.count("password") + srv.count("keyboard-interactive"); n != 0 {
		t.Fatalf("fallback auth packets after hung sign = %d, want 0", n)
	}
	if srv.handshakes.Load() != 0 {
		t.Fatalf("handshakes=%d, want 0", srv.handshakes.Load())
	}
}

// A03 / review S1, R1: empty or forged external signatures are terminal.
func TestP209R1BadOrEmptyExternalSignatureIsTerminal(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	_, extPub, _ := generateTestKey(t, "")
	srv := r1PubkeyOrPasswordServer(t, vnet, extPub, "pw-ok")
	pool := NewPool()
	defer pool.Close()

	forged := make([]byte, 64)
	forged[0] = 0x55
	for name, secret := range map[string]string{
		"forged": base64.StdEncoding.EncodeToString(forged),
		"empty":  "",
	} {
		t.Run(name, func(t *testing.T) {
			broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
				if item.Kind == PromptExternalSign {
					return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: secret}, nil
				}
				return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
			})
			pc, err := r1Dial(context.Background(), pool, ConnectionRequest{
				ServerID: "srv-r1-a03-" + name, Host: srv.host, Port: srv.port, Username: "ops",
				AuthMethod:   "automatic",
				ExternalKeys: []ExternalKeySpec{{KeyRef: "se://r1", PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(extPub)))}},
			}, fixtureCredentials(r1Opts(vnet, broker, "sess-r1-a03"), fixturePassword("pw-ok")))
			if pc != nil {
				pc.Release()
			}
			if !errors.Is(err, ErrAuthFailed) {
				t.Errorf("%s external signature: err=%v, want ErrAuthFailed", name, err)
			}
			if n := srv.count("password") + srv.count("keyboard-interactive"); n != 0 {
				t.Errorf("fallback auth packets after %s signature = %d, want 0", name, n)
			}
			if srv.handshakes.Load() != 0 {
				t.Errorf("handshakes=%d, want 0", srv.handshakes.Load())
			}
		})
	}
}

// A04 / review P0: cancelling the password prompt must not send a
// keyboard-interactive request, even though the server would accept one
// without asking any question.
func TestP209R1PasswordCancelSendsNoKeyboardInteractivePacket(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := r1PubkeyOrPasswordServer(t, vnet, nil, "")
	pool := NewPool()
	defer pool.Close()

	broker := &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	}}
	pc, err := r1Dial(context.Background(), pool, ConnectionRequest{
		ServerID: "srv-r1-a04", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "password",
	}, r1Opts(vnet, broker, "sess-r1-a04"))
	if pc != nil {
		pc.Release()
	}
	if !errors.Is(err, ErrPromptCancelled) {
		t.Errorf("cancelled password: err=%v, want ErrPromptCancelled", err)
	}
	if n := srv.count("keyboard-interactive"); n != 0 {
		t.Errorf("keyboard-interactive packets after password cancel = %d, want 0", n)
	}
	if srv.handshakes.Load() != 0 || srv.sessions.Load() != 0 {
		t.Errorf("handshakes=%d sessions=%d after cancel, want 0/0", srv.handshakes.Load(), srv.sessions.Load())
	}
	if broker.count() != 1 {
		t.Errorf("prompts=%d, want exactly one password prompt", broker.count())
	}
}

// A05: aborting a jump hop's authentication never starts the target's.
func TestP209R1HopAbortStopsDownstreamAuthentication(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	hop := r1PubkeyOrPasswordServer(t, vnet, nil, "")
	target := r1PubkeyOrPasswordServer(t, vnet, nil, "pw-target")
	pool := NewPool()
	defer pool.Close()

	broker := &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	}}
	pc, err := r1Dial(context.Background(), pool, ConnectionRequest{
		ServerID: "srv-r1-a05", Host: target.host, Port: target.port, Username: "ops",
		AuthMethod: "password",
		JumpChain:  []JumpConfig{{ID: "hop-a05", Host: hop.host, Port: hop.port, Username: "jump", AuthMethod: "password"}},
	}, fixtureCredentials(r1Opts(vnet, broker, "sess-r1-a05"), CredentialResult{}, fixturePassword("pw-target")))
	if pc != nil {
		pc.Release()
	}
	if err == nil {
		t.Fatal("cancelled hop authenticated, want error")
	}
	if n := hop.count("keyboard-interactive"); n != 0 {
		t.Errorf("hop keyboard-interactive packets after cancel = %d, want 0", n)
	}
	if n := target.total(); n != 0 || target.handshakes.Load() != 0 {
		t.Errorf("target auth packets=%d handshakes=%d after hop abort, want 0/0", n, target.handshakes.Load())
	}
}
