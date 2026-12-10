package sshcore

import (
	"context"
	"errors"
	"io"
	"net"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

func TestForwardSyncReplacesRouteAndRetiresItsStreams(t *testing.T) {
	network := newMemNet()
	first := startTestSSHServer(t, network, "first-user", "first-password", "", nil)
	second := startTestSSHServer(t, network, "second-user", "second-password", "", nil)
	targetHost, targetPortText, err := net.SplitHostPort(startEchoServer(t, network, "echo:"))
	if err != nil {
		t.Fatal(err)
	}
	targetPort, err := strconv.Atoi(targetPortText)
	if err != nil {
		t.Fatal(err)
	}
	pool := NewPool()
	defer pool.Close()
	manager := NewForwardManager(pool, testForwardReconnectPolicy())
	manager.LocalListen = network.Listen
	defer manager.CloseAll()

	const serverID = "forward-server"
	firstHost, firstPort := first.addr()
	firstRoute := ConnectionRequest{
		ServerID: serverID, Host: firstHost, Port: firstPort,
		Username: "first-user", AuthMethod: "password", Password: "first-password",
		KnownHostsPath: filepath.Join(t.TempDir(), "known_hosts"),
	}
	secondRoute := firstRoute
	secondRoute.Host, secondRoute.Port = second.addr()
	secondRoute.Username = "second-user"
	secondRoute.Password = "second-password"
	rules := []PortForwardRule{{
		ID: "local", Kind: ForwardKindLocal, Enabled: true,
		TargetHost: targetHost, TargetPort: targetPort,
	}}
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true}, nil
	})
	opts := DialOptions{
		Transport:       tcpTransport(network.Dial),
		HostKeyCallback: testKnownHostsCallback(firstRoute.KnownHostsPath, broker, "route-test"),
		Broker:          broker,
		PromptSessionID: "route-test",
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	syncActive := func(route *ConnectionRequest) string {
		t.Helper()
		statuses, err := manager.SyncForwards(ctx, serverID, route, rules, opts)
		if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
			t.Fatalf("sync forward: statuses=%+v, err=%v", statuses, err)
		}
		return statuses[0].BoundAddress
	}
	firstBind := syncActive(&firstRoute)
	if bound := syncActive(&firstRoute); bound != firstBind || first.connCount.Load() != 1 {
		t.Fatalf("same route should reuse listener and SSH transport: address=%q, dials=%d", bound, first.connCount.Load())
	}
	sharedLease, err := pool.Acquire(ctx, firstRoute, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer sharedLease.Release()

	stream, err := network.Dial(ctx, firstBind)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	if _, err := io.WriteString(stream, "ping"); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, len("echo:ping"))
	if _, err := io.ReadFull(stream, buf); err != nil || string(buf) != "echo:ping" {
		t.Fatalf("echo stream: %q, err=%v", buf, err)
	}

	secondBind := syncActive(&secondRoute)
	if secondBind == firstBind || second.connCount.Load() != 1 {
		t.Fatalf("updated route should use replacement transport: address=%q, dials=%d", secondBind, second.connCount.Load())
	}
	if !sharedLease.IsAlive() {
		t.Fatal("route replacement should only release the forwards' lease on a shared SSH transport")
	}
	readDone := make(chan error, 1)
	go func() {
		var b [1]byte
		_, err := stream.Read(b[:])
		readDone <- err
	}()
	select {
	case err := <-readDone:
		if err == nil {
			t.Fatal("retired route's active stream remained readable")
		}
	case <-ctx.Done():
		t.Fatal("retired route's active stream remained open")
	}

	unreachable := secondRoute
	unreachable.Host = "unavailable.example"
	statuses, err := manager.SyncForwards(ctx, serverID, &unreachable, rules, opts)
	if err == nil || len(statuses) != 1 || statuses[0].State != ForwardStateError {
		t.Fatalf("failed replacement should report failure: statuses=%+v, err=%v", statuses, err)
	}
	if got := manager.ListForwards(serverID); len(got) != 0 {
		t.Fatalf("failed route replacement left forwarding rules running: %+v", got)
	}
	if conn, err := network.Dial(ctx, secondBind); err == nil {
		conn.Close()
		t.Fatal("failed route replacement left its previous listener open")
	}
}

func TestForwardCloseCancelsPendingRouteSync(t *testing.T) {
	pool := NewPool()
	defer pool.Close()
	manager := NewForwardManager(pool, testForwardReconnectPolicy())
	defer manager.CloseAll()

	const serverID = "pending-forward"
	request := ConnectionRequest{
		ServerID: serverID, Host: "pending.example", Username: "user",
		AuthMethod: "password", Password: "password",
	}
	rules := []PortForwardRule{{ID: "local", Kind: ForwardKindLocal, Enabled: true, TargetPort: 22}}
	started := make(chan struct{})
	finished := make(chan error, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go func() {
		_, err := manager.SyncForwards(ctx, serverID, &request, rules, DialOptions{
			Transport: tcpTransport(func(dialCtx context.Context, _ string) (net.Conn, error) {
				close(started)
				<-dialCtx.Done()
				return nil, dialCtx.Err()
			}),
		})
		finished <- err
	}()
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("route dial did not start")
	}

	manager.CloseServer(serverID)
	select {
	case err := <-finished:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected close to cancel the in-flight route, got %v", err)
		}
	case <-ctx.Done():
		t.Fatal("close did not cancel the in-flight route")
	}
	if got := manager.ListForwards(serverID); len(got) != 0 {
		t.Fatalf("closed server still has forwards: %+v", got)
	}
}
