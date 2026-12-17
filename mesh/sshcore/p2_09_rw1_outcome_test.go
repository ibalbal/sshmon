package sshcore

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// Confirm only the endpoint and factor that authenticated in this attempt.

func rw1PasswordServer(t *testing.T, vnet *memNet, password string) *r1Server {
	t.Helper()
	return startR1Server(t, vnet, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			if string(pw) == password {
				return nil, nil
			}
			return nil, errors.New("rejected")
		},
	})
}

func rw1KbdServer(t *testing.T, vnet *memNet, rounds func(ssh.KeyboardInteractiveChallenge) error) *r1Server {
	t.Helper()
	return startR1Server(t, vnet, &ssh.ServerConfig{
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			if err := rounds(client); err != nil {
				return nil, err
			}
			return nil, nil
		},
	})
}

func rw1Ask(client ssh.KeyboardInteractiveChallenge, want ...string) error {
	qs := make([]string, len(want))
	echos := make([]bool, len(want))
	for i := range want {
		qs[i] = "Password: "
		if i > 0 {
			qs[i], echos[i] = "Verification code: ", true
		}
	}
	ans, err := client("", "", qs, echos)
	if err != nil || !slices.Equal(ans, want) {
		return errors.New("wrong answers")
	}
	return nil
}

func TestP209RW1PasswordAcceptedByEndpoint(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	_, pub, pemText := generateTestKey(t, "")
	otp := func(it PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "123456"}, nil
	}
	cases := []struct {
		name     string
		server   func(*memNet) *r1Server
		req      ConnectionRequest
		material CredentialResult
		broker   PromptAsker
		want     bool
	}{
		{"password method accepted", func(v *memNet) *r1Server { return rw1PasswordServer(t, v, "pw") },
			ConnectionRequest{AuthMethod: "password"}, fixturePassword("pw"), nil, true},
		{"whole keyboard-interactive exchange with one password answer", func(v *memNet) *r1Server {
			return rw1KbdServer(t, v, func(c ssh.KeyboardInteractiveChallenge) error { return rw1Ask(c, "pw") })
		}, ConnectionRequest{AuthMethod: "password"}, fixturePassword("pw"), nil, true},
		{"password then OTP in one exchange (two answers)", func(v *memNet) *r1Server {
			return rw1KbdServer(t, v, func(c ssh.KeyboardInteractiveChallenge) error {
				if err := rw1Ask(c, "pw"); err != nil {
					return err
				}
				ans, err := c("", "", []string{"Verification code: "}, []bool{true})
				if err != nil || len(ans) != 1 || ans[0] != "123456" {
					return errors.New("bad code")
				}
				return nil
			})
		}, ConnectionRequest{AuthMethod: "automatic"}, fixturePassword("pw"), &r1PromptCounter{fn: otp}, false},
		{"zero-question exchange", func(v *memNet) *r1Server {
			return rw1KbdServer(t, v, func(c ssh.KeyboardInteractiveChallenge) error {
				_, err := c("", "", nil, nil)
				return err
			})
		}, ConnectionRequest{AuthMethod: "automatic"}, fixturePassword("pw"), nil, false},
		{"key succeeded, password never used", func(v *memNet) *r1Server {
			return startR1Server(t, v, &ssh.ServerConfig{
				PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
					if string(k.Marshal()) == string(pub.Marshal()) {
						return nil, nil
					}
					return nil, errors.New("unknown key")
				},
				PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) { return nil, nil },
			})
		}, ConnectionRequest{AuthMethod: "automatic", RequireInlinePrivateKey: true}, CredentialResult{Password: "pw", PrivateKeyPEM: pemText}, nil, false},
		{"MFA: key partial, then password accepted", func(v *memNet) *r1Server {
			return startR1Server(t, v, &ssh.ServerConfig{
				PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
					if string(k.Marshal()) != string(pub.Marshal()) {
						return nil, errors.New("unknown key")
					}
					return nil, &ssh.PartialSuccessError{Next: ssh.ServerAuthCallbacks{
						PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
							if string(pw) == "pw" {
								return nil, nil
							}
							return nil, errors.New("rejected")
						},
					}}
				},
			})
		}, ConnectionRequest{AuthMethod: "automatic", RequireInlinePrivateKey: true}, CredentialResult{Password: "pw", PrivateKeyPEM: pemText}, nil, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			vnet := newMemNet()
			srv := tc.server(vnet)
			req := tc.req
			req.ServerID, req.Username = "rw1-endpoint", "ops"
			pc, err := rw1Authenticate(t, srv, vnet, req, tc.broker, tc.material)
			if err != nil {
				t.Fatalf("authenticate: %v", err)
			}
			defer pc.Release()
			if got := slices.ContainsFunc(pc.AuthenticationResults(), func(r EndpointAuthResult) bool { return r.Index == 0 && r.PasswordAccepted }); got != tc.want {
				t.Fatalf("PasswordAccepted = %v, want %v (factors %+v)", got, tc.want, rw1TargetFactors(t, pc))
			}
		})
	}
}

// K7-2: a zero-question exchange is the step itself; no password is
// attributed to it even though a static password was available.
func TestP209RW1ZeroQuestionChallengeFactor(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	vnet := newMemNet()
	srv := rw1KbdServer(t, vnet, func(c ssh.KeyboardInteractiveChallenge) error {
		_, err := c("", "", nil, nil)
		return err
	})
	pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{ServerID: "rw1-zero", Username: "ops", AuthMethod: "automatic"}, nil, fixturePassword("pw"))
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	factors := rw1TargetFactors(t, pc)
	if len(factors) != 1 || factors[0].method != "keyboard-interactive" || factors[0].source != "none" || rw1HasPassword(factors) {
		t.Fatalf("zero-question factors = %+v, want one value-less keyboard-interactive step", factors)
	}
}

// Attribute the accepted interactive candidate independently of the rejected static candidate.
func TestP209RW1SecondPasswordCandidateConfirmed(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) { return nil, errors.New("rejected") },
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, c ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			return nil, rw1Ask(c, "right")
		},
	})
	broker := &r1PromptCounter{fn: func(it PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "right"}, nil
	}}
	pc, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{ServerID: "rw1-two", Username: "ops", AuthMethod: "password"}, broker, fixturePassword("stale"))
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	if got := pc.AuthenticationResults(); len(got) != 1 || !got[0].PasswordAccepted || got[0].PromptID == "fixture" {
		t.Fatal("accepted second password candidate was not attributed")
	}
}

// K7-5 + K1-4: an explicit password policy cannot satisfy a declared
// certificate requirement; it is refused before any authentication packet.
func TestP209RW1PasswordPolicyWithCertificateRefused(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	vnet := newMemNet()
	srv := rw1PasswordServer(t, vnet, "pw")
	_, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{
		ServerID: "rw1-pw-cert", Username: "ops", AuthMethod: "password",
		RequireInlineCertificate: true, ExpectedCertificateFingerprint: "SHA256:declared",
	}, nil, fixturePassword("pw"))
	if !errors.Is(err, ErrInvalidRequest) {
		t.Fatalf("err = %v, want ErrInvalidRequest", err)
	}
	if n := srv.count("password"); n != 0 {
		t.Fatalf("password packets = %d, want 0", n)
	}
}

// K1-4 third check: a server that accepts the session without any
// authentication ("none") does not satisfy a certificate requirement.
func TestP209RW1CertificateRequiredNoneSuccessRejected(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	_, pub, pemText := generateTestKey(t, "")
	ca, _, _ := generateTestKey(t, "")
	cert, certLine := rw1UserCert(t, ca, pub, "ops")
	srv := startR1Server(t, vnet, &ssh.ServerConfig{NoClientAuth: true})
	_, err := rw1Authenticate(t, srv, vnet, ConnectionRequest{
		ServerID: "rw1-none", Username: "ops", AuthMethod: "privateKey", RequireInlinePrivateKey: true,
		RequireInlineCertificate: true, ExpectedCertificateFingerprint: ssh.FingerprintSHA256(cert),
	}, nil, CredentialResult{PrivateKeyPEM: pemText, CertificatePEM: certLine})
	if !errors.Is(err, ErrAuthFailed) {
		t.Fatalf("err = %v, want ErrAuthFailed (certificate requirement unmet)", err)
	}
}

// K1-5: a multi-question challenge cannot be attributed to known factors. The
// identity is unprovable and is never recovered from a subset of its factors.
func TestP209RW1UnprovableChallengeRefusesRecover(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	vnet := newMemNet()
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, c ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			ans, err := c("", "", []string{"Question A: ", "Question B: "}, []bool{true, true})
			if err != nil || len(ans) != 2 {
				return nil, errors.New("no answers")
			}
			return nil, nil
		},
	})
	broker := &r1PromptCounter{fn: func(it PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: it.PromptID, Accepted: true, Answers: []string{"a", "b"}}, nil
	}}
	req := ConnectionRequest{ServerID: "rw1-unprovable", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "automatic"}
	pool := NewPool()
	defer pool.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	opts := r1Opts(vnet, broker, "rw1")
	pc, err := pool.Authenticate(ctx, req, opts)
	if err != nil {
		t.Fatal(err)
	}
	id := pc.Identity()
	if id.Provable() {
		t.Fatal("a multi-question challenge produced a provable identity")
	}
	pc.Invalidate()
	before := srv.handshakes.Load()
	if rc, err := pool.Recover(ctx, id, TransportChain{}, req, opts); err == nil {
		rc.Release()
		t.Fatal("recovered an unprovable identity")
	} else if !errors.Is(err, ErrAuthRequired) {
		t.Fatalf("Recover err = %v, want ErrAuthRequired", err)
	}
	if srv.handshakes.Load() != before {
		t.Fatal("Recover of an unprovable identity reached the server")
	}
}

// K7-4: a hop this attempt authenticated by password reports its hop ID; a
// borrowed transit prefix never confirms a password.
func TestP209RW1HopPasswordAcceptedOnlyWhenAuthenticated(t *testing.T) {
	f := newRW1TransitFixture(t, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			if string(pw) == "hop-pw" {
				return nil, nil
			}
			return nil, errors.New("rejected")
		},
	})
	hop := JumpConfig{ID: "pw-bastion", Username: "jump", AuthMethod: "password"}
	a, err := f.authenticate(t, 0, hop, fixturePassword("hop-pw"))
	if err != nil {
		t.Fatal(err)
	}
	defer a.Release()
	if got := a.AuthenticationResults(); len(got) != 2 || got[0].Index != 0 || !got[0].PasswordAccepted || got[1].Index != 1 || !got[1].PasswordAccepted {
		t.Fatalf("first authentication outcome = %+v", got)
	}
	b, err := f.authenticate(t, 1, hop, fixturePassword("hop-pw"))
	if err != nil {
		t.Fatal(err)
	}
	defer b.Release()
	if f.hop.handshakes.Load() != 1 {
		t.Fatalf("bastion handshakes = %d, want 1 (transit borrowed)", f.hop.handshakes.Load())
	}
	if got := b.AuthenticationResults(); len(got) != 1 || got[0].Index != 1 || !got[0].PasswordAccepted {
		t.Fatalf("borrowed transit confirmed a hop password: %+v", got)
	}
}
