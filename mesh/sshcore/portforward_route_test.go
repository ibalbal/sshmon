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

func TestForwardSyncReplacesRouteAndDrainsItsStreams(t *testing.T) {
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
		Username: "first-user", AuthMethod: "password",
		KnownHostsPath: filepath.Join(t.TempDir(), "known_hosts"),
	}
	secondRoute := firstRoute
	secondRoute.Host, secondRoute.Port = second.addr()
	secondRoute.Username = "second-user"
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

	syncActive := func(route *ConnectionRequest, password string) string {
		t.Helper()
		statuses, err := manager.SyncForwards(ctx, serverID, poolForwardTransport(pool, route, fixtureCredentials(opts, CredentialResult{Password: password})), rules)
		if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
			t.Fatalf("sync forward: statuses=%+v, err=%v", statuses, err)
		}
		return statuses[0].BoundAddress
	}
	initialBind := syncActive(&firstRoute, "first-password")
	// A repeated sync with material is a new authentication (P2-11 B.12); the
	// resulting generation must replace the route even for the same identity.
	firstBind := syncActive(&firstRoute, "first-password")
	if firstBind == initialBind || first.connCount.Load() != 2 {
		t.Fatalf("new generation should replace the route listener: address=%q, dials=%d", firstBind, first.connCount.Load())
	}
	sharedLease, err := pool.Authenticate(ctx, firstRoute, fixtureCredentials(opts, fixturePassword("first-password")))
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

	target, portText, err := net.SplitHostPort(startEchoServer(t, network, "next:"))
	if err != nil {
		t.Fatal(err)
	}
	rules[0].TargetHost = target
	rules[0].TargetPort, err = strconv.Atoi(portText)
	if err != nil {
		t.Fatal(err)
	}
	secondBind := syncActive(&secondRoute, "second-password")
	if secondBind == firstBind || second.connCount.Load() != 1 {
		t.Fatalf("updated route should use replacement transport: address=%q, dials=%d", secondBind, second.connCount.Load())
	}
	next, err := network.Dial(ctx, secondBind)
	if err != nil {
		t.Fatal(err)
	}
	defer next.Close()
	if _, err := io.WriteString(next, "ping"); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(next, buf); err != nil || string(buf) != "next:ping" {
		t.Fatalf("new inbound stream used stale configuration: %q, err=%v", buf, err)
	}
	if !sharedLease.IsAlive() {
		t.Fatal("route replacement should only release the forwards' lease on a shared SSH transport")
	}
	if err := stream.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(stream, "pong"); err != nil {
		t.Fatalf("established stream interrupted on route change: %v", err)
	}
	if _, err := io.ReadFull(stream, buf); err != nil || string(buf) != "echo:pong" {
		t.Fatalf("old stream after route switch: %q, err=%v", buf, err)
	}
	if c, err := network.Dial(ctx, firstBind); err == nil {
		c.Close()
		t.Fatal("old route accepted a new stream")
	}

	unreachable := secondRoute
	unreachable.Host = "unavailable.example"
	replacement := poolForwardTransport(pool, &unreachable, fixtureCredentials(opts, fixturePassword("second-password")))
	acquire := replacement.Acquire
	replacement.Acquire = func(ctx context.Context) (*PooledClient, error) {
		if c, err := network.Dial(ctx, secondBind); err == nil {
			c.Close()
			t.Fatal("old listener accepted inbound during configuration change")
		}
		return acquire(ctx)
	}
	statuses, err := manager.SyncForwards(ctx, serverID, replacement, rules)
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
		AuthMethod: "password",
	}
	rules := []PortForwardRule{{ID: "local", Kind: ForwardKindLocal, Enabled: true, TargetPort: 22}}
	started := make(chan struct{})
	finished := make(chan error, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go func() {
		_, err := manager.SyncForwards(ctx, serverID, poolForwardTransport(pool, &request, fixtureCredentials(DialOptions{
			Transport: tcpTransport(func(dialCtx context.Context, _ string) (net.Conn, error) {
				close(started)
				<-dialCtx.Done()
				return nil, dialCtx.Err()
			}),
		}, fixturePassword("password"))), rules)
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

func TestForwardInvalidationDuringListen(t *testing.T) {
	network := newMemNet()
	server := startTestSSHServer(t, network, "ops", "password", "", nil)
	host, port := server.addr()
	req := ConnectionRequest{ServerID: "listen", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	opts := fixtureCredentials(DialOptions{Transport: tcpTransport(network.Dial), HostKeyCallback: acceptAnyHostKey}, fixturePassword("password"))
	pool := NewPool()
	defer pool.Close()
	manager := NewForwardManager(pool, testForwardReconnectPolicy())
	defer manager.CloseAll()
	owner, err := pool.BeginBusiness(req, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer owner.Close()
	opts.Owner = owner
	var address string
	manager.LocalListen = func(n, addr string) (net.Listener, error) {
		ln, err := network.Listen(n, addr)
		if err == nil {
			address = ln.Addr().String()
			pool.Invalidate(owner.Key())
		}
		return ln, err
	}
	ctx := context.Background()
	rules := []PortForwardRule{{ID: "listener", Kind: ForwardKindLocal, Enabled: true, TargetHost: "localhost", TargetPort: 22}}
	status, err := manager.SyncForwards(ctx, req.ServerID, poolForwardTransport(pool, &req, opts), rules)
	if address == "" || err == nil || len(status) != 1 || status[0].State == ForwardStateActive {
		t.Fatalf("invalidated during listener creation: %q %v %v", address, status, err)
	}
	if c, err := network.Dial(ctx, address); err == nil {
		c.Close()
		t.Fatal("late listener was published")
	}
}
