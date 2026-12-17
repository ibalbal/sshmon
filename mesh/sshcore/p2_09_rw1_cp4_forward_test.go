package sshcore

import (
	"context"
	"io"
	"net"
	"strconv"
	"testing"
	"time"
)

func TestP209RW1CP4ForwardUsesAcquiredGeneration(t *testing.T) {
	pool, srv, req, opts, network := cp2PasswordPool(t)
	a := mustAcquire(t, pool, req, opts)
	defer a.Release()
	b := mustAcquire(t, pool, req, opts)
	defer b.Release()
	if !a.Identity().Equal(b.Identity()) || a.entry == b.entry || srv.authSuccessCount.Load() != 2 {
		t.Fatal("need two independently authenticated transports for the same identity")
	}
	first, second := a, b
	host, portText, err := net.SplitHostPort(startEchoServer(t, network, "echo:"))
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		t.Fatal(err)
	}
	rules := []PortForwardRule{{ID: "local", Kind: ForwardKindLocal, Enabled: true, TargetHost: host, TargetPort: port}}
	manager := NewForwardManager(pool, testForwardReconnectPolicy())
	manager.LocalListen = network.Listen
	defer manager.CloseAll()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	bind := func(pc *PooledClient) string {
		t.Helper()
		statuses, err := manager.SyncForwards(ctx, req.ServerID, ForwardTransport{
			Acquire: func(ctx context.Context) (*PooledClient, error) {
				return borrowLease(ctx, pool, pc, req)
			},
		}, rules)
		if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
			t.Fatalf("sync forward: statuses=%+v err=%v", statuses, err)
		}
		return statuses[0].BoundAddress
	}
	calls := func(pc *PooledClient) int {
		pool.mu.Lock()
		defer pool.mu.Unlock()
		n := 0
		for owner := range pc.entry.scope.owners {
			n += len(owner.resources)
		}
		return n
	}
	old := bind(first)
	if bind(first) != old {
		t.Fatal("borrowing the same generation should preserve its listener")
	}
	current := bind(second)
	beforeA, beforeB := calls(first), calls(second)
	stream, err := network.Dial(ctx, current)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	if err := stream.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(stream, "ping"); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, len("echo:ping"))
	if _, err := io.ReadFull(stream, buf); err != nil || string(buf) != "echo:ping" {
		t.Fatalf("forwarded echo: %q, err=%v", buf, err)
	}
	if da, db := calls(first)-beforeA, calls(second)-beforeB; da != 0 || db == 0 {
		t.Fatalf("direct-tcpip registrations after sync B: A=%d B=%d, want only B", da, db)
	}
	if !a.IsAlive() || !b.IsAlive() || srv.authSuccessCount.Load() != 2 {
		t.Fatal("route switch must preserve both owners' transports without reauthentication")
	}
}
