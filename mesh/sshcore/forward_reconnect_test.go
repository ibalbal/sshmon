package sshcore

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

type fakeForwardEnv struct {
	mu       sync.Mutex
	sleeping bool
	wakeSeq  uint64
	ch       chan struct{}
}

func (e *fakeForwardEnv) state() (bool, uint64, <-chan struct{}) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.sleeping, e.wakeSeq, e.ch
}
func (e *fakeForwardEnv) transition(sleeping, bumpWake bool) {
	e.mu.Lock()
	e.sleeping = sleeping
	if bumpWake {
		e.wakeSeq++
	}
	close(e.ch)
	e.ch = make(chan struct{})
	e.mu.Unlock()
}

// advanceForwardClock runs inside a synctest bubble. Wait for the watcher to
// install its timer, advance fake time and drain the resulting work.
func advanceForwardClock(delay time.Duration) {
	synctest.Wait()
	<-time.After(delay)
	synctest.Wait()
}

func checkForwardActive(t *testing.T, fm *ForwardManager, srv *testSSHServer, sid string, wantConns int32, desc string) {
	t.Helper()
	synctest.Wait()
	st := fm.ListForwards(sid)
	if got := srv.connCount.Load(); got != wantConns || len(st) != 1 || st[0].State != ForwardStateActive {
		t.Fatalf("%s: connections=%d want=%d statuses=%+v", desc, got, wantConns, st)
	}
}

func testForwardReconnectPolicy() ForwardReconnectPolicy {
	return ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return time.Second },
		StableReset:  time.Second,
	}
}

func startForwardReconnectFixture(t *testing.T, vnet *memNet, serverID string, policy ForwardReconnectPolicy, transport TransportFunc, hostKey HostKeyCallbackFunc) (*testSSHServer, *ForwardManager) {
	t.Helper()
	_, pub, pemStr := generateTestKey(t, "")
	keyPath := filepath.Join(t.TempDir(), "id_ed25519")
	if err := os.WriteFile(keyPath, []byte(pemStr), 0o600); err != nil {
		t.Fatalf("write test key: %v", err)
	}
	srv := startTestSSHServer(t, vnet, "ops", "", "", pub)
	host, port := srv.addr()
	pool := NewPool()
	t.Cleanup(pool.Close)
	fm := NewForwardManager(pool, policy)
	fm.LocalListen = vnet.Listen
	t.Cleanup(fm.CloseAll)
	if transport == nil {
		transport = tcpTransport(vnet.Dial)
	}
	if hostKey == nil {
		hostKey = acceptAnyHostKey
	}
	req := &ConnectionRequest{ServerID: serverID, Host: host, Port: port, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: keyPath}
	rules := []PortForwardRule{{ID: "r1", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
	if _, err := fm.SyncForwards(context.Background(), serverID, poolForwardTransport(pool, req, DialOptions{Transport: transport, HostKeyCallback: hostKey}), rules); err != nil {
		t.Fatalf("SyncForwards: %v", err)
	}
	return srv, fm
}

func TestForwardReconnectPolicyRequired(t *testing.T) {
	valid := testForwardReconnectPolicy()
	for _, tc := range []struct {
		name   string
		policy ForwardReconnectPolicy
	}{
		{"missing backoff", ForwardReconnectPolicy{StableReset: valid.StableReset}},
		{"missing stable reset", ForwardReconnectPolicy{BackoffDelay: valid.BackoffDelay}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			defer func() {
				if recover() == nil {
					t.Fatalf("NewForwardManager accepted %s", tc.name)
				}
			}()
			NewForwardManager(nil, tc.policy)
		})
	}
	clamped := NewForwardManager(nil, ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return -5 * time.Second },
		StableReset:  valid.StableReset,
	})
	if got := clamped.backoffDelay(1); got != 0 {
		t.Fatalf("negative backoffDelay = %v, want 0", got)
	}
}

func TestForwardReconnectBackoffAndStableReset(t *testing.T) {
	synctest.Test(t, testForwardReconnectBackoffAndStableReset)
}

func testForwardReconnectBackoffAndStableReset(t *testing.T) {
	var attemptsMu sync.Mutex
	var attempts []int
	var failNextDials atomic.Int32
	vnet := newMemNet()
	policy := ForwardReconnectPolicy{
		BackoffDelay: func(attempt int) time.Duration {
			attemptsMu.Lock()
			attempts = append(attempts, attempt)
			attemptsMu.Unlock()
			return 10 * time.Millisecond
		},
		StableReset: 30 * time.Second,
	}
	transport := tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
		if failNextDials.Add(-1) >= 0 {
			return nil, errors.New("transient dial failure")
		}
		return vnet.Dial(ctx, addr)
	})
	srv, fm := startForwardReconnectFixture(t, vnet, "srv-backoff", policy, transport, nil)
	advanceForwardClock(10 * time.Second)
	failNextDials.Store(2)
	srv.dropAllConnections()
	advanceForwardClock(30 * time.Millisecond)
	checkForwardActive(t, fm, srv, "srv-backoff", 2, "reconnect after 2 failures")
	advanceForwardClock(29 * time.Second)
	failNextDials.Store(0)
	srv.dropAllConnections()
	advanceForwardClock(10 * time.Millisecond)
	checkForwardActive(t, fm, srv, "srv-backoff", 3, "reconnect after brief disconnect")
	advanceForwardClock(30 * time.Second)
	srv.dropAllConnections()
	advanceForwardClock(10 * time.Millisecond)
	checkForwardActive(t, fm, srv, "srv-backoff", 4, "reconnect after stable reset")

	attemptsMu.Lock()
	got := append([]int(nil), attempts...)
	attemptsMu.Unlock()
	if want := []int{1, 2, 3, 4, 1}; !reflect.DeepEqual(got, want) {
		t.Fatalf("attempts = %v, want %v", got, want)
	}
}

func TestForwardReconnectSleepPauseAndWakeNetworkChanged(t *testing.T) {
	synctest.Test(t, testForwardReconnectSleepPauseAndWakeNetworkChanged)
}

func testForwardReconnectSleepPauseAndWakeNetworkChanged(t *testing.T) {
	env := &fakeForwardEnv{ch: make(chan struct{})}
	var delayNs atomic.Int64
	delayNs.Store(int64(100 * time.Millisecond))
	attemptCh := make(chan int, 16)

	policy := ForwardReconnectPolicy{
		BackoffDelay: func(attempt int) time.Duration {
			attemptCh <- attempt
			return time.Duration(delayNs.Load())
		},
		StableReset: time.Second,
		EnvState:    env.state,
	}
	srv, fm := startForwardReconnectFixture(t, newMemNet(), "srv-env", policy, nil, nil)

	// 1. Sleep pauses an active 100ms timer past its deadline; wake retries immediately.
	srv.dropAllConnections()
	synctest.Wait()
	if len(attemptCh) != 1 || <-attemptCh != 1 {
		t.Fatal("expected first backoff before sleep")
	}
	env.transition(true, false)
	advanceForwardClock(200 * time.Millisecond)
	if got := srv.connCount.Load(); got != 1 {
		t.Fatalf("expected sleep to pause retry, connCount=%d", got)
	}
	env.transition(false, true)
	checkForwardActive(t, fm, srv, "srv-env", 2, "wake immediate reconnect")

	// 2. Disconnecting while already sleeping pauses until wake, then bypasses 10s backoff.
	delayNs.Store(int64(10 * time.Second))
	env.transition(true, false)
	srv.dropAllConnections()
	synctest.Wait()
	if got := srv.connCount.Load(); got != 2 || len(attemptCh) != 0 {
		t.Fatalf("expected sleep pause before backoff, connCount=%d attempts=%d", got, len(attemptCh))
	}
	env.transition(false, true)
	checkForwardActive(t, fm, srv, "srv-env", 3, "wake bypasses 10s backoff")
	if len(attemptCh) != 1 || <-attemptCh != 2 {
		t.Fatal("expected second attempt on wake")
	}

	// 3. networkChanged interrupts a 10s backoff timer immediately.
	srv.dropAllConnections()
	synctest.Wait()
	if len(attemptCh) != 1 || <-attemptCh != 3 || srv.connCount.Load() != 3 {
		t.Fatal("expected third backoff before networkChanged")
	}
	env.transition(false, true)
	checkForwardActive(t, fm, srv, "srv-env", 4, "networkChanged immediate reconnect")
}

func TestForwardReconnectStopsOnAuthAndHostKeyFailures(t *testing.T) {
	for _, tc := range []struct {
		name       string
		hostKeyErr error
		rotateAuth bool
		wantState  string
	}{
		{name: "auth_failed", rotateAuth: true, wantState: ForwardStateAuthRequired},
		{name: "host_key_changed", hostKeyErr: ErrHostKeyChanged, wantState: ForwardStateError},
		{name: "host_key_revoked", hostKeyErr: ErrHostKeyRevoked, wantState: ForwardStateError},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var failReconnect atomic.Bool
				var reconnectDials atomic.Int32
				vnet := newMemNet()
				badAddr := startTestSSHServer(t, vnet, "ops", "rotated", "", nil).listener.Addr().String()
				sid := "srv-" + tc.name
				transport := tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
					if failReconnect.Load() {
						reconnectDials.Add(1)
						if tc.rotateAuth {
							return vnet.Dial(ctx, badAddr)
						}
					}
					return vnet.Dial(ctx, addr)
				})
				hostKey := func(context.Context, HostKeyCheckInfo) error {
					if failReconnect.Load() && tc.hostKeyErr != nil {
						return tc.hostKeyErr
					}
					return nil
				}
				policy := ForwardReconnectPolicy{
					BackoffDelay: func(int) time.Duration { return 15 * time.Millisecond },
					StableReset:  time.Second,
				}
				srvOK, fm := startForwardReconnectFixture(t, vnet, sid, policy, transport, hostKey)
				failReconnect.Store(true)
				srvOK.dropAllConnections()
				advanceForwardClock(15 * time.Millisecond)
				if st := fm.ListForwards(sid); len(st) != 1 || st[0].State != tc.wantState {
					t.Fatalf("expected terminal %s, got %+v", tc.wantState, st)
				}
				advanceForwardClock(time.Second)
				if got := reconnectDials.Load(); got != 1 {
					t.Fatalf("expected 1 %s reconnect attempt, got %d", tc.name, got)
				}
			})
		})
	}
}

func TestForwardProviderWaitOutlivesDialDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		vnet := newMemNet()
		srv := startTestSSHServer(t, vnet, "ops", "secret-A", "", nil)
		host, port := srv.addr()
		pool := NewPool()
		defer pool.Close()
		fm := NewForwardManager(pool, ForwardReconnectPolicy{
			BackoffDelay: func(int) time.Duration { return 15 * time.Millisecond },
			StableReset:  time.Second,
		})
		fm.LocalListen = vnet.Listen
		defer fm.CloseAll()

		opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
		rules := []PortForwardRule{{ID: "r-pw", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
		req := &ConnectionRequest{ServerID: "srv-pw", Host: host, Port: port, Username: "ops", AuthMethod: "password"}

		transport := poolForwardTransport(pool, req, fixtureCredentials(opts, fixturePassword("secret-A")))
		var recovers atomic.Int32

		ready := make(chan struct{})
		transport.Recover = func(ctx context.Context) (*PooledClient, error) {
			recovers.Add(1)
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-ready:
				return nil, ErrAuthRequired
			}
		}
		if _, err := fm.SyncForwards(context.Background(), req.ServerID, transport, rules); err != nil {
			t.Fatal(err)
		}
		srv.dropAllConnections()
		advanceForwardClock(15 * time.Millisecond)
		advanceForwardClock(time.Minute)
		if got := recovers.Load(); got != 1 {
			t.Fatalf("provider wait started %d attempts", got)
		}
		close(ready)
		synctest.Wait()
		if got := fm.ListForwards(req.ServerID); len(got) != 1 || got[0].State != ForwardStateAuthRequired {
			t.Fatalf("provider wait did not resume: %+v", got)
		}
	})
}

func TestForwardReconnectPasswordEntersAuthRequiredAndRecoversOnNextSync(t *testing.T) {
	synctest.Test(t, testForwardReconnectPasswordEntersAuthRequiredAndRecoversOnNextSync)
}

func testForwardReconnectPasswordEntersAuthRequiredAndRecoversOnNextSync(t *testing.T) {
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "secret-A", "", nil)
	host, port := srv.addr()
	pool := NewPool()
	defer pool.Close()
	fm := NewForwardManager(pool, ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return 15 * time.Millisecond },
		StableReset:  time.Second,
	})
	fm.LocalListen = vnet.Listen
	defer fm.CloseAll()

	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	rules := []PortForwardRule{{ID: "r-pw", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
	req := &ConnectionRequest{ServerID: "srv-pw", Host: host, Port: port, Username: "ops", AuthMethod: "password"}

	transport := poolForwardTransport(pool, req, fixtureCredentials(opts, fixturePassword("secret-A")))
	var recovers atomic.Int32
	recoverRoute := transport.Recover
	transport.Recover = func(ctx context.Context) (*PooledClient, error) {
		recovers.Add(1)
		return recoverRoute(ctx)
	}
	statuses, err := fm.SyncForwards(context.Background(), "srv-pw", transport, rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("initial password sync: statuses=%+v err=%v", statuses, err)
	}
	if srv.connCount.Load() != 1 || srv.passwordAttempts.Load() != 1 || srv.authSuccessCount.Load() != 1 {
		t.Fatalf("initial counts = (conns=%d, pw=%d, ok=%d), want (1, 1, 1)", srv.connCount.Load(), srv.passwordAttempts.Load(), srv.authSuccessCount.Load())
	}

	// Disconnect: ForwardManager does not hold Password, so it must NOT re-authenticate
	// automatically with secret-A; it enters authRequired and stops retrying.
	srv.dropAllConnections()
	advanceForwardClock(15 * time.Millisecond)
	if st := fm.ListForwards("srv-pw"); len(st) != 1 || st[0].State != ForwardStateAuthRequired {
		t.Fatalf("expected authRequired, got %+v", st)
	}
	// The route is locked in authRequired: any further demand for a live
	// client (new local traffic, the watcher) returns the recorded error
	// without another recovery attempt (deterministic; no timed wait).
	fm.mu.Lock()
	route := fm.servers["srv-pw"].route
	fm.mu.Unlock()
	for range 3 {
		if c, err := fm.ensureLiveClient(context.Background(), route); err == nil || c != nil {
			t.Fatalf("live client demand after authRequired: client=%v err=%v, want the recorded failure", c != nil, err)
		}
	}
	if recovers.Load() != 1 {
		t.Fatalf("recovery attempts = %d, want exactly 1 before locking authRequired", recovers.Load())
	}
	if srv.passwordAttempts.Load() != 1 || srv.authSuccessCount.Load() != 1 {
		t.Fatalf("server received unexpected password reconnect (pw=%d, ok=%d)", srv.passwordAttempts.Load(), srv.authSuccessCount.Load())
	}
	if srv.connCount.Load() != 2 {
		t.Fatalf("expected exactly 1 terminal reconnect probe before stopping, got connCount=%d", srv.connCount.Load())
	}

	// Next SyncForwards supplying secret-A recovers to active.
	req2 := &ConnectionRequest{ServerID: "srv-pw", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	statuses, err = fm.SyncForwards(context.Background(), "srv-pw", poolForwardTransport(pool, req2, fixtureCredentials(opts, fixturePassword("secret-A"))), rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("recovery sync: statuses=%+v err=%v", statuses, err)
	}
	if srv.passwordAttempts.Load() != 2 || srv.authSuccessCount.Load() != 2 || srv.connCount.Load() != 3 {
		t.Fatalf("recovery counts = (conns=%d, pw=%d, ok=%d), want (3, 2, 2)", srv.connCount.Load(), srv.passwordAttempts.Load(), srv.authSuccessCount.Load())
	}

	// Exact-identity reuse: a holder of the authenticated identity borrows the
	// live transport without dialing or authenticating again.
	pcA, err := pool.Authenticate(context.Background(), *req2, fixtureCredentials(DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}, fixturePassword("secret-A")))
	if err != nil {
		t.Fatalf("authenticate: %v", err)
	}
	defer pcA.Release()
	conns, oks := srv.connCount.Load(), srv.authSuccessCount.Load()
	pc, err := borrowLease(context.Background(), pool, pcA, *req2)
	if err != nil {
		t.Fatalf("borrow of the authenticated identity failed: %v", err)
	}
	defer pc.Release()
	if srv.connCount.Load() != conns || srv.authSuccessCount.Load() != oks || !pc.Identity().Equal(pcA.Identity()) {
		t.Fatalf("expected exact-identity borrow without dialing (conns=%d→%d, ok=%d→%d)", conns, srv.connCount.Load(), oks, srv.authSuccessCount.Load())
	}
}
