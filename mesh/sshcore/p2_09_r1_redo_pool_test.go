package sshcore

import (
	"bytes"
	"context"
	"errors"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func r1PasswordServer(t *testing.T, vnet *memNet, passwords ...string) *r1Server {
	t.Helper()
	return startR1Server(t, vnet, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			for _, p := range passwords {
				if string(pass) == p {
					return nil, nil
				}
			}
			return nil, errors.New("password rejected")
		},
	})
}

// I03 / user ruling 2: different saved records never share a transport, even
// with the same address, username and key.
func TestP209R1IdentitySeparatesServerIDs(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	_, pub, pemText := generateTestKey(t, "")
	srv := startR1Server(t, vnet, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if bytes.Equal(key.Marshal(), pub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("rejected")
		},
	})
	pool := NewPool()
	defer pool.Close()

	base := ConnectionRequest{Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "privateKey", RequireInlinePrivateKey: true}
	x, y := base, base
	x.ServerID, y.ServerID = "record-x", "record-y"
	pcX, err := r1Dial(context.Background(), pool, x, fixtureCredentials(r1Opts(vnet, nil, ""), CredentialResult{PrivateKeyPEM: pemText}))
	if err != nil {
		t.Fatalf("record X: %v", err)
	}
	defer pcX.Release()
	pcY, err := r1Dial(context.Background(), pool, y, fixtureCredentials(r1Opts(vnet, nil, ""), CredentialResult{PrivateKeyPEM: pemText}))
	if err != nil {
		t.Fatalf("record Y: %v", err)
	}
	defer pcY.Release()
	if srv.handshakes.Load() != 2 {
		t.Fatalf("server handshakes = %d, want 2 (record Y must authenticate separately)", srv.handshakes.Load())
	}
	if pcX.entry == pcY.entry {
		t.Fatal("records X and Y share one SSH transport")
	}
}

// W02 / C1 P0-3 and the session-identifier bypasses: a recovery of identity A
// that ends up authenticating as B (the user typed another password) must not
// be published, and no waiter on that recovery — anonymous background
// forward, same sessionId, or another session of the same ServerID — may
// receive B.
func TestP209R1SessionIdentifiersNeverAuthorizeFlightFollowing(t *testing.T) {
	cases := []struct {
		name   string
		sid    string
		broker bool
	}{
		{name: "anonymousForwardWaiter", sid: "", broker: false},
		{name: "sameSessionID", sid: "sess-init", broker: true},
		{name: "otherSessionSameServerID", sid: "sess-other", broker: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) { r1RunAToBRecovery(t, tc.sid, tc.broker) })
	}
}

// W02 named entry required by the card (background forward recovery has an
// empty PromptSessionID and no broker).
func TestP209R1AnonymousForwardWaiterCannotFollowB(t *testing.T) {
	r1RunAToBRecovery(t, "", false)
}

// W01 / review R6: an explicit holder of A that waits on the recovery keeps A.
func TestP209R1WaiterAKeepsIdentityWhenRecoveryReceivesB(t *testing.T) {
	r1RunAToBRecovery(t, "sess-a-holder", true)
}

func r1RunAToBRecovery(t *testing.T, waiterSID string, waiterBroker bool) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := r1PasswordServer(t, vnet, "pw-a", "pw-b")
	pool := NewPool()
	defer pool.Close()

	reqA := ConnectionRequest{ServerID: "srv-r1-w", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "password"}
	pcA, err := r1Dial(context.Background(), pool, reqA, fixtureCredentials(r1Opts(vnet, nil, ""), fixturePassword("pw-a")))
	if err != nil {
		t.Fatalf("authenticate A: %v", err)
	}
	idA := r1IdentityOf(pcA)
	pcA.Invalidate()

	entered, release := make(chan struct{}), make(chan struct{})
	initBroker := &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
		close(entered)
		<-release
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "pw-b"}, nil
	}}
	noCreds := reqA
	type result struct {
		pc  *PooledClient
		err error
	}
	initCh, waitCh := make(chan result, 1), make(chan result, 1)
	go func() {
		pc, err := r1Recover(context.Background(), pool, idA, noCreds, r1Opts(vnet, initBroker, "sess-init"))
		initCh <- result{pc, err}
	}()
	<-entered

	waiter := &scopeWait{Context: context.Background(), joined: make(chan struct{})}
	waiterAsked := make(chan struct{}, 1)
	var waiterOpts DialOptions
	if waiterBroker {
		waiterOpts = r1Opts(vnet, &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
			waiterAsked <- struct{}{}
			return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
		}}, waiterSID)
	} else {
		waiterOpts = r1Opts(vnet, nil, waiterSID)
	}
	go func() {
		pc, err := r1Recover(waiter, pool, idA, noCreds, waiterOpts)
		waitCh <- result{pc, err}
	}()
	<-waiter.joined
	close(release)

	got := <-initCh
	if got.pc != nil {
		got.pc.Release()
		t.Errorf("recovery of A published the transport authenticated as B")
	}
	if !errors.Is(got.err, ErrAuthRequired) {
		t.Errorf("recovery A→B: err=%v, want ErrAuthRequired", got.err)
	}
	select {
	case w := <-waitCh:
		if w.pc != nil {
			w.pc.Release()
			t.Errorf("waiter (sid=%q) received a transport after A→B", waiterSID)
		}
		if !errors.Is(w.err, ErrAuthRequired) || len(waiterAsked) != 0 {
			t.Errorf("waiter (sid=%q) err=%v prompts=%d, want shared identity failure without new prompts", waiterSID, w.err, len(waiterAsked))
		}
	case <-time.After(10 * time.Second):
		t.Fatal("waiter did not finish")
	}
	if n := pool.ActiveCount(); n != 0 {
		t.Errorf("pool holds %d transports after A→B, want 0", n)
	}
}

// Requests without immutable credential revisions use isolated connection keys.
func TestP209R1MissingRevisionsIsolateFlights(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := r1PasswordServer(t, vnet, "pw-a")
	pool := NewPool()
	defer pool.Close()

	entered, release := make(chan struct{}), make(chan struct{})
	first := &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
		close(entered)
		<-release
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "pw-a"}, nil
	}}
	secondAsked := make(chan struct{}, 4)
	second := &r1PromptCounter{fn: func(item PromptItem) (PromptResponse, error) {
		secondAsked <- struct{}{}
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "pw-a"}, nil
	}}
	req := ConnectionRequest{ServerID: "srv-r1-w03", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "password"}
	type result struct {
		pc  *PooledClient
		err error
	}
	c1, c2 := make(chan result, 1), make(chan result, 1)
	go func() {
		pc, err := r1Dial(context.Background(), pool, req, r1Opts(vnet, first, "sess-w03-1"))
		c1 <- result{pc, err}
	}()
	<-entered
	go func() {
		pc, err := r1Dial(context.Background(), pool, req, r1Opts(vnet, second, "sess-w03-2"))
		c2 <- result{pc, err}
	}()
	select {
	case <-secondAsked:
	case <-time.After(5 * time.Second):
		close(release)
		t.Fatal("request without a revision followed a different flight")
	}
	close(release)
	r1, r2 := <-c1, <-c2
	for _, r := range []result{r1, r2} {
		if r.err != nil {
			t.Errorf("unresolved request failed: %v", r.err)
		}
		if r.pc != nil {
			defer r.pc.Release()
		}
	}
	if second.count() != 1 {
		t.Errorf("second unresolved request prompts = %d, want 1 (it must not follow the first request's flight)", second.count())
	}
	if srv.handshakes.Load() != 2 {
		t.Errorf("server handshakes = %d, want 2 independent attempts", srv.handshakes.Load())
	}
}
