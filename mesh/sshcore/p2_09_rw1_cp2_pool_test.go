package sshcore

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func cp2PasswordPool(t *testing.T) (*Pool, *testSSHServer, ConnectionRequest, DialOptions, *memNet) {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "pw", "", nil)
	host, port := srv.addr()
	pool := NewPool()
	t.Cleanup(pool.Close)
	req := ConnectionRequest{ServerID: "cp2-lease", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	return pool, srv, req, fixtureCredentials(DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}, fixturePassword("pw")), vnet
}

func TestScopeClosedOwnerStopsLeaseAndChannels(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	owner, err := p.BeginBusiness(r, o)
	if err != nil {
		t.Fatal(err)
	}
	o.Owner = owner
	pc := mustAcquire(t, p, r, o)
	defer pc.Release()
	session, err := pc.Client().NewSession()
	if err != nil {
		t.Fatal(err)
	}
	_ = session.Close()
	ln, err := pc.Client().Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	owner.Close()
	if _, err = p.Authenticate(context.Background(), r, o); !errors.Is(err, ErrScopeInvalidated) {
		t.Fatal(err)
	}
	if _, err = pc.Client().NewSession(); !errors.Is(err, ErrScopeInvalidated) {
		t.Fatal(err)
	}
	if _, err = ln.Accept(); err == nil {
		t.Fatal("accepted after close")
	}
}

// Ruling ① (K7-4): a recovery never confirms a password: it re-presents a
// password the user already submitted, so there are no new authentication results.
func TestP209RW1CP2RecoverNeverConfirmsPassword(t *testing.T) {
	pool, _, req, opts, _ := cp2PasswordPool(t)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	pc, err := pool.Authenticate(ctx, req, opts)
	if err != nil {
		t.Fatal(err)
	}
	if got := pc.AuthenticationResults(); len(got) != 1 || !got[0].PasswordAccepted || got[0].PromptID != "fixture" {
		t.Fatal("the user's own authentication did not confirm the password")
	}
	pc.Invalidate()
	rc, err := recoverLease(ctx, pool, pc, req, opts)
	if err != nil {
		t.Fatalf("recover: %v", err)
	}
	defer rc.Release()
	if out := rc.AuthenticationResults(); len(out) != 0 {
		t.Fatalf("recovery outcome = %+v, want no password confirmation", out)
	}
}

// Ruling ②: authMethod "password" with a required user certificate cannot be
// satisfied; it is refused before any network packet (zero dials) by
// Authenticate and by ProbeConnection.
func TestP209RW1CP2PasswordWithCertificateRefusedBeforeDial(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "pw", "", nil)
	host, port := srv.addr()
	var dials atomic.Int32
	opts := DialOptions{
		Transport: func(ctx context.Context, addr string, _ TransportHint) (net.Conn, error) {
			dials.Add(1)
			return vnet.Dial(ctx, addr)
		},
		HostKeyCallback: acceptAnyHostKey,
	}
	_, pub, _ := generateTestKey(t, "")
	ca, _, _ := generateTestKey(t, "")
	_, certLine := rw1UserCert(t, ca, pub, "ops")
	opts = fixtureCredentials(opts, CredentialResult{Password: "pw", CertificatePEM: certLine})
	cases := map[string]ConnectionRequest{
		"required inline certificate": {RequireInlineCertificate: true, ExpectedCertificateFingerprint: "SHA256:declared"},
		"certificate material":        {RequireInlineCertificate: true, ExpectedCertificateFingerprint: authorizedKeyFP(certLine)},
		"certificate path":            {CertificatePath: "/nonexistent/id-cert.pub"},
	}
	for name, req := range cases {
		t.Run(name, func(t *testing.T) {
			req.ServerID, req.Host, req.Port, req.Username = "cp2-pw-cert", host, port, "ops"
			req.AuthMethod = "password"
			pool := NewPool()
			defer pool.Close()
			before := dials.Load()
			if pc, err := pool.Authenticate(context.Background(), req, opts); !errors.Is(err, ErrInvalidRequest) {
				if pc != nil {
					pc.Release()
				}
				t.Fatalf("Authenticate err = %v, want ErrInvalidRequest", err)
			}
			if _, err := ProbeConnection(context.Background(), req, opts); !errors.Is(err, ErrInvalidRequest) {
				t.Fatalf("ProbeConnection err = %v, want ErrInvalidRequest", err)
			}
			if got := dials.Load() - before; got != 0 {
				t.Fatalf("refused combination dialed %d times", got)
			}
		})
	}
}

// K5-6: a transit callback that consults the pool must run outside its lock.
func TestP209RW1CP2TransitCallbackOutsidePoolLock(t *testing.T) {
	f := newRW1TransitFixture(t, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			if string(pw) == "hop-pw" {
				return nil, nil
			}
			return nil, errors.New("rejected")
		},
	})
	hop := JumpConfig{ID: "hop", Username: "jump", AuthMethod: "password"}
	first, err := f.authenticate(t, 0, hop, fixturePassword("hop-pw"))
	if err != nil {
		t.Fatal(err)
	}
	defer first.Release()
	var calls, violations atomic.Int32
	probe := func() {
		calls.Add(1)
		done := make(chan struct{})
		go func() { f.pool.ActiveCount(); close(done) }()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			violations.Add(1) // the caller holds the pool lock
		}
	}
	srv := f.targets[1]
	hop.Host, hop.Port = f.hop.host, f.hop.port
	req := rw1Revise(ConnectionRequest{
		ServerID: "rw1-transit-target", Host: srv.host, Port: srv.port, Username: "app",
		AuthMethod: "password", JumpChain: []JumpConfig{hop},
	})
	opts := r1Opts(f.vnet, nil, "rw1-transit")
	opts.HostKeyCallback = func(context.Context, HostKeyCheckInfo) error { probe(); return nil }
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	second, err := f.pool.Authenticate(ctx, req, fixtureCredentials(opts, fixturePassword("hop-pw"), fixturePassword("app-pw")))
	if err != nil {
		t.Fatal(err)
	}
	defer second.Release()
	if calls.Load() == 0 {
		t.Fatal("host key callback was never consulted")
	}
	if violations.Load() != 0 {
		t.Fatalf("host key callback ran under the pool lock (%d of %d calls)", violations.Load(), calls.Load())
	}
	if got := f.hop.handshakes.Load(); got != 1 {
		t.Fatalf("bastion handshakes = %d, want 1 (transit borrowed)", got)
	}
}
