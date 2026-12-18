package sshcore

import (
	"context"
	"testing"
	"time"
)

func TestP209C1Point3ForwardManagerBorrowsLiveIdentity(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "monitor-secret-pw", "", nil)
	host, port := srv.addr()

	pool := NewPool()
	defer pool.Close()

	// Monitor authenticates once with password.
	authReq := ConnectionRequest{
		ServerID:   "srv-c1-fwd-adopt",
		Host:       host,
		Port:       port,
		Username:   "ops",
		AuthMethod: "password",
	}
	pc, err := pool.Authenticate(context.Background(), authReq, fixtureCredentials(DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
	}, fixturePassword("monitor-secret-pw")))
	if err != nil {
		t.Fatalf("initial monitor acquire: %v", err)
	}
	defer pc.Release()
	if srv.authSuccessCount.Load() != 1 {
		t.Fatalf("initial auth count = %d, want 1", srv.authSuccessCount.Load())
	}

	fm := NewForwardManager(pool, ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return 50 * time.Millisecond },
		StableReset:  time.Second,
	})
	fm.LocalListen = vnet.Listen
	defer fm.CloseAll()

	// Forward sync receives a credential-free req plus the authenticated identity of the live monitor.
	credFreeReq := authReq

	rules := []PortForwardRule{{
		ID: "r-adopt", Enabled: true, Kind: ForwardKindLocal,
		BindHost: "127.0.0.1", BindPort: 0, TargetHost: "127.0.0.1", TargetPort: 80,
	}}
	statuses, err := fm.SyncForwards(context.Background(), "srv-c1-fwd-adopt", ForwardTransport{
		Acquire: func(ctx context.Context) (*PooledClient, error) { return borrowLease(ctx, pool, pc, credFreeReq) },
	}, rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("forward sync on the live generation failed: statuses=%+v err=%v", statuses, err)
	}
	if srv.authSuccessCount.Load() != 1 {
		t.Fatalf("SyncForwards triggered re-auth: authSuccessCount=%d, want 1", srv.authSuccessCount.Load())
	}
}
