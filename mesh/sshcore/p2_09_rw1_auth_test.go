package sshcore

import (
	"context"
	"crypto/rand"
	"errors"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// P2-09 rework 1 · R1-W · checkpoint 1 (P2-11 B.21 K1-4, K1-5, K7-1..3;
// review P0-3, P1-2). Every scenario runs against a real x/crypto SSH server.

func rw1UserCert(t *testing.T, ca ssh.Signer, pub ssh.PublicKey, user string) (*ssh.Certificate, string) {
	t.Helper()
	cert := &ssh.Certificate{
		Key: pub, CertType: ssh.UserCert, KeyId: "rw1", Serial: 1,
		ValidPrincipals: []string{user}, ValidBefore: ssh.CertTimeInfinity,
	}
	if err := cert.SignCert(rand.Reader, ca); err != nil {
		t.Fatal(err)
	}
	return cert, string(ssh.MarshalAuthorizedKey(cert))
}

// rw1Offers records every public key the server is offered (query or signed).
type rw1Offers struct {
	mu          sync.Mutex
	bare, certs int
}

func (o *rw1Offers) note(key ssh.PublicKey) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if _, ok := key.(*ssh.Certificate); ok {
		o.certs++
	} else {
		o.bare++
	}
}

func (o *rw1Offers) counts() (bare, certs int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.bare, o.certs
}

func rw1Authenticate(t *testing.T, srv *r1Server, vnet *memNet, req ConnectionRequest, broker PromptAsker, material ...CredentialResult) (*PooledClient, error) {
	t.Helper()
	req.Host, req.Port = srv.host, srv.port
	pool := NewPool()
	t.Cleanup(pool.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	return pool.Authenticate(ctx, req, fixtureCredentials(r1Opts(vnet, broker, "rw1"), material...))
}

func rw1TargetFactors(t *testing.T, pc *PooledClient) []authFactor {
	t.Helper()
	id := pc.Identity()
	if id.IsZero() {
		t.Fatal("no identity")
	}
	return id.endpoints[len(id.endpoints)-1].factors
}

func rw1HasPassword(factors []authFactor) bool {
	for _, f := range factors {
		if f.password != ([32]byte{}) {
			return true
		}
	}
	return false
}

// P0-3 / K1-4: the declaration requires the certificate. The server rejects
// the certificate but would accept the bare key and the password: nothing but
// the certificate may be offered, so authentication fails with zero bare-key
// and zero password packets (no downgrade).
func TestP209RW1CertificateRequiredNoDowngrade(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	key, pub, pemText := generateTestKey(t, "")
	_ = key
	ca, _, _ := generateTestKey(t, "")
	cert, certLine := rw1UserCert(t, ca, pub, "ops")
	offers := &rw1Offers{}
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			offers.note(k)
			if _, isCert := k.(*ssh.Certificate); isCert {
				return nil, errors.New("certificate rejected")
			}
			return nil, nil // the bare key would succeed
		},
		PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) { return nil, nil },
	})
	for _, method := range []string{"privateKey", "automatic", "agent"} {
		pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{
			ServerID: "rw1-cert-" + method, Username: "ops", AuthMethod: method,
			ExpectedPublicKey: string(ssh.MarshalAuthorizedKey(pub)), RequireInlinePrivateKey: true,
			RequireInlineCertificate: true, ExpectedCertificateFingerprint: ssh.FingerprintSHA256(cert),
		}, nil, CredentialResult{PrivateKeyPEM: pemText, CertificatePEM: certLine, Password: "anything"})
		if err == nil {
			pc.Release()
			t.Errorf("%s: certificate-required authentication succeeded without the certificate", method)
		}
	}
	bare, certs := offers.counts()
	if bare != 0 || srv.count("password") != 0 {
		t.Fatalf("downgrade packets: bare-key offers=%d password=%d (certificate offers=%d)", bare, srv.count("password"), certs)
	}
	if certs == 0 {
		t.Fatal("the certificate itself was never offered")
	}
}

// P0-3 / K1-5 / K7-1: MFA where the key partially succeeds, the static
// password is rejected and keyboard-interactive (OTP) completes. The rejected
// password was sent but never accepted: it must not enter the identity.
func TestP209RW1MFARejectedPasswordNotInIdentity(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	_, pub, pemText := generateTestKey(t, "")
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			if string(k.Marshal()) != string(pub.Marshal()) {
				return nil, errors.New("unknown key")
			}
			return nil, &ssh.PartialSuccessError{Next: ssh.ServerAuthCallbacks{
				PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) {
					return nil, errors.New("password rejected")
				},
				KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
					ans, err := client("", "", []string{"Verification code: "}, []bool{true})
					if err != nil || len(ans) != 1 || ans[0] != "123456" {
						return nil, errors.New("bad code")
					}
					return nil, nil
				},
			}}
		},
	})
	broker := &r1PromptCounter{fn: func(it PromptItem) (PromptResponse, error) {
		if it.Kind == PromptOneTimeCode {
			return PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "123456"}, nil
		}
		return PromptResponse{}, ErrPromptCancelled
	}}
	pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{
		ServerID: "rw1-mfa", Username: "ops", AuthMethod: "automatic", RequireInlinePrivateKey: true,
	}, broker, CredentialResult{PrivateKeyPEM: pemText, Password: "wrong-pw"})
	if err != nil {
		t.Fatalf("MFA authentication: %v", err)
	}
	defer pc.Release()
	if srv.count("password") != 1 {
		t.Fatalf("password attempts = %d, want the static password sent once", srv.count("password"))
	}
	factors := rw1TargetFactors(t, pc)
	if rw1HasPassword(factors) {
		t.Fatalf("rejected password entered the identity: %+v", factors)
	}
	if !rw1HasMethod(factors, "publickey") || !rw1HasMethod(factors, "keyboard-interactive") {
		t.Fatalf("accepted factors missing: %+v", factors)
	}
}

func rw1HasMethod(factors []authFactor, method string) bool {
	for _, f := range factors {
		if f.method == method {
			return true
		}
	}
	return false
}

// P0-3 / K7-1: the static password is rejected, the interactive password then
// partially succeeds through keyboard-interactive and the key completes. The
// rejected password is never re-sent and never enters the identity.
func TestP209RW1RejectedPasswordThenKeySucceeds(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	_, pub, pemText := generateTestKey(t, "")
	var kbdAnswers []string
	var mu sync.Mutex
	next := ssh.ServerAuthCallbacks{PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if string(k.Marshal()) != string(pub.Marshal()) {
			return nil, errors.New("unknown key")
		}
		return nil, nil
	}}
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			if string(pw) == "right-pw" {
				return nil, &ssh.PartialSuccessError{Next: next}
			}
			return nil, errors.New("password rejected")
		},
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			ans, err := client("", "", []string{"Password: "}, []bool{false})
			if err != nil || len(ans) != 1 {
				return nil, errors.New("no answer")
			}
			mu.Lock()
			kbdAnswers = append(kbdAnswers, ans[0])
			mu.Unlock()
			if ans[0] != "right-pw" {
				return nil, errors.New("password rejected")
			}
			return nil, &ssh.PartialSuccessError{Next: next}
		},
	})
	broker := &r1PromptCounter{fn: func(it PromptItem) (PromptResponse, error) {
		if it.Kind == PromptPassword {
			return PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "right-pw"}, nil
		}
		return PromptResponse{}, ErrPromptCancelled
	}}
	pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{
		ServerID: "rw1-pw-then-key", Username: "ops", AuthMethod: "automatic", RequireInlinePrivateKey: true,
	}, broker, CredentialResult{PrivateKeyPEM: pemText, Password: "stale-pw"})
	if err != nil {
		t.Fatalf("authentication after a rejected password: %v (keyboard-interactive answers %q)", err, kbdAnswers)
	}
	defer pc.Release()
	mu.Lock()
	defer mu.Unlock()
	for _, a := range kbdAnswers {
		if a == "stale-pw" {
			t.Fatalf("the rejected static password was re-sent through keyboard-interactive: %q", kbdAnswers)
		}
	}
	factors := rw1TargetFactors(t, pc)
	stale := passwordTag(endpointScope("rw1-pw-then-key", srv.host, srv.port, "ops"), []byte("stale-pw"))
	right := passwordTag(endpointScope("rw1-pw-then-key", srv.host, srv.port, "ops"), []byte("right-pw"))
	var hasRight bool
	for _, f := range factors {
		if f.password == stale {
			t.Fatalf("rejected password entered the identity: %+v", factors)
		}
		hasRight = hasRight || f.password == right
	}
	if !hasRight || !rw1HasMethod(factors, "publickey") {
		t.Fatalf("accepted factors missing: %+v", factors)
	}
}

// K7-2: once the attempt terminates (the user cancels the password prompt)
// no fallback candidate is sent.
func TestP209RW1NoFallbackAfterTermination(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) { return nil, nil },
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			return nil, nil
		},
	})
	broker := &r1PromptCounter{fn: func(PromptItem) (PromptResponse, error) { return PromptResponse{}, ErrPromptCancelled }}
	pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{ServerID: "rw1-term", Username: "ops", AuthMethod: "agent"}, broker)
	if err == nil {
		pc.Release()
		t.Fatal("authentication succeeded after the user cancelled")
	}
	if !errors.Is(err, ErrPromptCancelled) {
		t.Fatalf("err = %v, want ErrPromptCancelled", err)
	}
	if n := srv.total(); n != 0 {
		t.Fatalf("authentication packets after termination = %d (%v), want 0", n, srv.snapshot())
	}
	if broker.count() != 1 {
		t.Fatalf("prompts = %d, want 1", broker.count())
	}
}

// P1-2: an attempt created from an already-cancelled parent must publish its
// cancellation handler before the handler can run (no nil call, no race), and
// cancellation and initialization have a fixed order: the attempt is already
// aborted when newAuthAttempt returns.
func TestP209RW1AttemptCancelledParentPublishesStop(t *testing.T) {
	for i := 0; i < 200; i++ {
		parent, cancel := context.WithCancel(context.Background())
		cancel()
		a := newAuthAttempt(parent)
		if !errors.Is(a.check(), context.Canceled) {
			t.Fatalf("attempt from a cancelled parent: check = %v", a.check())
		}
		a.release(nil)
	}
}

// P1-2: signer metadata is read while the endpoint is concurrently revoked.
// A barrier releases both sides together; -race must stay silent.
func TestP209RW1SignerMetadataRevokeRace(t *testing.T) {
	for i := 0; i < 50; i++ {
		attempt := newAuthAttempt(context.Background())
		state := newEndpointAuth(attempt, authSpec{Host: "h", Port: 22, Username: "u"})
		signers := make([]ssh.Signer, 0, 8)
		for j := 0; j < 8; j++ {
			_, pub, _ := generateTestKey(t, "")
			s := newExternalSSHSignerWithState(context.Background(), pub, "ref", func(context.Context, string, ssh.PublicKey, []byte, string) (*ssh.Signature, error) {
				return nil, errors.New("unused")
			}, state)
			signers = append(signers, s)
		}
		start := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); <-start; rw1BuildSignerCandidates(state, signers) }()
		go func() { defer wg.Done(); <-start; state.revoke() }()
		close(start)
		wg.Wait()
		attempt.release(nil)
	}
}
