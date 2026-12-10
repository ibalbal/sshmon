package sshcore

import (
	"context"
	"errors"
	"net"
	"reflect"
	"sync"
	"sync/atomic"
	"testing"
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
func waitForwardCond(t *testing.T, timeout time.Duration, check func() bool, desc string) {
	t.Helper()
	for deadline := time.Now().Add(timeout); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if check() {
			return
		}
	}
	t.Fatalf("timed out waiting for %s", desc)
}

func waitForwardActive(t *testing.T, fm *ForwardManager, srv *testSSHServer, sid string, wantConns int32, timeout time.Duration, desc string) {
	t.Helper()
	waitForwardCond(t, timeout, func() bool {
		st := fm.ListForwards(sid)
		return srv.connCount.Load() >= wantConns && len(st) > 0 && st[0].State == ForwardStateActive
	}, desc)
}

func waitAttempt(t *testing.T, ch <-chan int, desc string) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for %s", desc)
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
	srv := startTestSSHServer(t, vnet, "ops", "secret", "", nil)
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
	req := &ConnectionRequest{ServerID: serverID, Host: host, Port: port, Username: "ops", AuthMethod: "password", Password: "secret"}
	rules := []PortForwardRule{{ID: "r1", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
	if _, err := fm.SyncForwards(context.Background(), serverID, req, rules, DialOptions{Transport: transport, HostKeyCallback: hostKey}); err != nil {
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
	var nowMu sync.Mutex
	now := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)
	getNow := func() time.Time { nowMu.Lock(); defer nowMu.Unlock(); return now }
	advance := func(d time.Duration) { nowMu.Lock(); now = now.Add(d); nowMu.Unlock() }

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
		Now:         getNow,
	}
	transport := tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
		if failNextDials.Add(-1) >= 0 {
			return nil, errors.New("transient dial failure")
		}
		return vnet.Dial(ctx, addr)
	})
	srv, fm := startForwardReconnectFixture(t, vnet, "srv-backoff", policy, transport, nil)
	advance(10 * time.Second)
	failNextDials.Store(2)
	srv.dropAllConnections()
	waitForwardActive(t, fm, srv, "srv-backoff", 2, 4*time.Second, "reconnect after 2 failures")
	advance(29 * time.Second)
	failNextDials.Store(0)
	srv.dropAllConnections()
	waitForwardActive(t, fm, srv, "srv-backoff", 3, 4*time.Second, "reconnect after brief disconnect")
	advance(30 * time.Second)
	srv.dropAllConnections()
	waitForwardActive(t, fm, srv, "srv-backoff", 4, 4*time.Second, "reconnect after stable reset")

	attemptsMu.Lock()
	got := append([]int(nil), attempts...)
	attemptsMu.Unlock()
	if want := []int{1, 2, 3, 4, 1}; !reflect.DeepEqual(got, want) {
		t.Fatalf("attempts = %v, want %v", got, want)
	}
}

func TestForwardReconnectSleepPauseAndWakeNetworkChanged(t *testing.T) {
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
	waitAttempt(t, attemptCh, "attempt 1")
	env.transition(true, false)
	time.Sleep(200 * time.Millisecond)
	if got := srv.connCount.Load(); got != 1 {
		t.Fatalf("expected sleep to pause retry, connCount=%d", got)
	}
	env.transition(false, true)
	waitForwardActive(t, fm, srv, "srv-env", 2, 2*time.Second, "wake immediate reconnect")

	// 2. Disconnecting while already sleeping pauses until wake, then bypasses 10s backoff.
	delayNs.Store(int64(10 * time.Second))
	env.transition(true, false)
	srv.dropAllConnections()
	time.Sleep(80 * time.Millisecond)
	if got := srv.connCount.Load(); got != 2 || len(attemptCh) != 0 {
		t.Fatalf("expected sleep pause before backoff, connCount=%d attempts=%d", got, len(attemptCh))
	}
	env.transition(false, true)
	waitForwardActive(t, fm, srv, "srv-env", 3, 2*time.Second, "wake bypasses 10s backoff")
	<-attemptCh

	// 3. networkChanged interrupts a 10s backoff timer immediately.
	srv.dropAllConnections()
	waitAttempt(t, attemptCh, "attempt before networkChanged")
	time.Sleep(20 * time.Millisecond)
	env.transition(false, true)
	waitForwardActive(t, fm, srv, "srv-env", 4, 2*time.Second, "networkChanged immediate reconnect")
}

func TestForwardReconnectStopsOnAuthAndHostKeyFailures(t *testing.T) {
	for _, tc := range []struct {
		name       string
		hostKeyErr error
		rotateAuth bool
	}{
		{name: "auth_failed", rotateAuth: true},
		{name: "host_key_changed", hostKeyErr: ErrHostKeyChanged},
		{name: "host_key_revoked", hostKeyErr: ErrHostKeyRevoked},
	} {
		t.Run(tc.name, func(t *testing.T) {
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
			waitForwardCond(t, 2*time.Second, func() bool {
				st := fm.ListForwards(sid)
				return len(st) > 0 && st[0].State == ForwardStateError
			}, "terminal error state")
			time.Sleep(120 * time.Millisecond)
			if got := reconnectDials.Load(); got != 1 {
				t.Fatalf("expected 1 %s reconnect attempt, got %d", tc.name, got)
			}
		})
	}
}
