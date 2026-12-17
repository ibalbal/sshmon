package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// P2-11 B.11/B.13: concurrent new authentications have undetermined identities,
// so they never coalesce and each authenticates its own bastion leg. Recovery
// of an exact identity then borrows the live transit prefix (I08) and the
// bastion authenticates zero more times.
func TestBastionNewAuthenticationsStayIndependentAndRecoverReusesTransit(t *testing.T) {
	vnet := newMemNet()
	bastion := startTestSSHServer(t, vnet, "jumpops", "jumppass", "654321", nil)
	bHost, bPort := bastion.addr()

	const targetCount = 10
	targets := make([]*testSSHServer, targetCount)
	for i := 0; i < targetCount; i++ {
		targets[i] = startTestSSHServer(t, vnet, "app", "appsecret", "", nil)
	}

	pool := NewPool()
	defer pool.Close()

	broker := newTestPromptBroker()
	var otpPrompts atomic.Int32
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	go func() {
		for {
			items := broker.Poll(ctx, "coalesce-sess", 100*time.Millisecond)
			for _, it := range items {
				switch it.Kind {
				case PromptHostKeyUnknown:
					broker.Respond(PromptResponse{PromptID: it.PromptID, Accepted: true})
				case PromptOneTimeCode:
					otpPrompts.Add(1)
					time.Sleep(40 * time.Millisecond)
					broker.Respond(PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "654321"})
				}
			}
			if ctx.Err() != nil {
				return
			}
		}
	}()

	khFile := filepath.Join(t.TempDir(), "known_hosts")
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khFile, broker, "coalesce-sess"),
		Broker:          broker,
		PromptSessionID: "coalesce-sess",
	}

	var wg sync.WaitGroup
	handles := make([]*PooledClient, targetCount)
	errs := make([]error, targetCount)

	for i := 0; i < targetCount; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			tHost, tPort := targets[idx].addr()
			pc, err := pool.Authenticate(ctx, ConnectionRequest{
				ServerID:       fmt.Sprintf("target-%d", idx),
				Host:           tHost,
				Port:           tPort,
				Username:       "app",
				AuthMethod:     "password",
				KnownHostsPath: khFile,
				JumpChain: []JumpConfig{
					{
						ID:         "shared-bastion-1",
						Host:       bHost,
						Port:       bPort,
						Username:   "jumpops",
						AuthMethod: "password",
					},
				},
			}, fixtureCredentials(opts, fixturePassword("jumppass"), fixturePassword("appsecret")))
			handles[idx] = pc
			errs[idx] = err
		}(i)
	}
	wg.Wait()

	for i, err := range errs {
		if err != nil {
			t.Fatalf("target %d Acquire failed: %v", i, err)
		}
	}
	if got := bastion.connCount.Load(); got != targetCount {
		t.Fatalf("new authentications coalesced on a bastion leg: %d bastion connections for %d targets", got, targetCount)
	}
	if got := otpPrompts.Load(); got != targetCount {
		t.Fatalf("expected one bastion 2FA per independent authentication (%d), got %d", targetCount, got)
	}

	ids := make([]AuthIdentity, targetCount)
	chains := make([]TransportChain, targetCount)
	reqs := make([]ConnectionRequest, targetCount)
	for i := range handles {
		ids[i], chains[i] = handles[i].Identity(), chainOf(handles[i].entry)
		tHost, tPort := targets[i].addr()
		reqs[i] = ConnectionRequest{
			ServerID: fmt.Sprintf("target-%d", i), Host: tHost, Port: tPort, Username: "app", AuthMethod: "password",
			KnownHostsPath: khFile,
			JumpChain:      []JumpConfig{{ID: "shared-bastion-1", Host: bHost, Port: bPort, Username: "jumpops", AuthMethod: "password"}},
		}
		targets[i].dropAllConnections()
		<-handles[i].Done()
		handles[i].Release()
	}
	recoverOpts := opts
	recoverOpts.Broker = PromptFunc(func(_ context.Context, it PromptItem) (PromptResponse, error) {
		if it.JumpHop != nil {
			return PromptResponse{PromptID: it.PromptID, Accepted: false}, nil
		}
		return PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "appsecret"}, nil
	})
	recovered := make([]*PooledClient, targetCount)
	for i := 0; i < targetCount; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			recovered[idx], errs[idx] = pool.Recover(ctx, ids[idx], chains[idx], reqs[idx], recoverOpts)
		}(i)
	}
	wg.Wait()
	for i, err := range errs {
		if err != nil {
			t.Fatalf("target %d recover failed: %v", i, err)
		}
		defer recovered[i].Release()
	}
	if got := bastion.connCount.Load(); got != targetCount {
		t.Fatalf("recovery re-dialed the bastion: %d connections, want %d", got, targetCount)
	}
	if got := otpPrompts.Load(); got != targetCount {
		t.Fatalf("recovery prompted bastion 2FA again: %d prompts, want %d", got, targetCount)
	}
}

func TestMultiHopJumpChainMeshCompositionAndCycleDetection(t *testing.T) {
	_, err := EffectiveJumpChain(ConnectionRequest{
		Host: "10.0.3.10", Port: 22, Username: "root",
		JumpChain: []JumpConfig{
			{ID: "hop-a", Host: "10.0.1.1", Port: 22, Username: "ops"},
			{ID: "hop-b", Host: "10.0.2.1", Port: 22, Username: "ops"},
			{ID: "hop-a", Host: "10.0.1.1", Port: 22, Username: "ops"},
		},
	})
	if !errors.Is(err, ErrInvalidRequest) {
		t.Fatalf("expected cycle error wrapping ErrInvalidRequest, got %v", err)
	}

	_, err = EffectiveJumpChain(ConnectionRequest{
		Host: "10.0.3.10", Port: 22, Username: "root",
		JumpChain: []JumpConfig{{Host: "10.0.3.10", Port: 22, Username: "root"}},
	})
	if !errors.Is(err, ErrInvalidRequest) {
		t.Fatalf("expected self-loop jump chain to fail with ErrInvalidRequest, got %v", err)
	}
	_, err = EffectiveJumpChain(ConnectionRequest{
		Host: "10.0.3.10", Port: 22, Username: "root",
		JumpChain: []JumpConfig{{ID: "hop-self", Host: "10.0.3.10", Port: 22, Username: "root"}},
	})
	if !errors.Is(err, ErrInvalidRequest) {
		t.Fatalf("expected self-loop jump chain with hop ID to fail with ErrInvalidRequest, got %v", err)
	}
	_, err = EffectiveJumpChain(ConnectionRequest{
		Host: "192.0.2.30", Port: 22, Username: "ops",
		JumpChain: []JumpConfig{{}, {Host: "192.0.2.20", Username: "bastion"}},
	})
	if !errors.Is(err, ErrInvalidRequest) {
		t.Fatalf("expected incomplete jump chain to be rejected, got %v", err)
	}

	meshVNet := newMemNet()
	hop1 := startTestSSHServer(t, meshVNet, "j1", "p1", "", nil)
	hop2 := startTestSSHServer(t, meshVNet, "j2", "p2", "", nil)
	target := startTestSSHServer(t, meshVNet, "prod", "prodpass", "", nil)

	h1Host, h1Port := hop1.addr()
	h2Host, h2Port := hop2.addr()
	tHost, tPort := target.addr()

	var meshDialCalls atomic.Int32
	opts := DialOptions{
		Transport: testMeshTransport{subnet: func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error) {
			if peerNodeID != "connector-hk" {
				return nil, fmt.Errorf("unexpected peerNodeID %q", peerNodeID)
			}
			meshDialCalls.Add(1)
			return meshVNet.Dial(ctx, targetAddr)
		}}.fn(),
		HostKeyCallback: acceptAnyHostKey,
	}

	req := ConnectionRequest{
		ServerID: "prod-via-mesh-and-2hops", Host: tHost, Port: tPort,
		Username: "prod", AuthMethod: "password",
		PeerNodeID: "connector-hk", PeerRoute: PeerRouteSubnetTCP,
		JumpChain: []JumpConfig{
			{ID: "hop-1", Host: h1Host, Port: h1Port, Username: "j1", AuthMethod: "password"},
			{ID: "hop-2", Host: h2Host, Port: h2Port, Username: "j2", AuthMethod: "password"},
		},
	}

	pool := NewPool()
	defer pool.Close()

	pc, err := pool.Authenticate(context.Background(), req, fixtureCredentials(opts, fixturePassword("p1"), fixturePassword("p2"), fixturePassword("prodpass")))
	if err != nil {
		t.Fatalf("Acquire Mesh + 2-hop JumpChain failed: %v", err)
	}
	defer pc.Release()

	if meshDialCalls.Load() != 1 || hop1.connCount.Load() != 1 || hop2.connCount.Load() != 1 || target.connCount.Load() != 1 {
		t.Fatalf("unexpected hop dial counts: mesh=%d hop1=%d hop2=%d target=%d",
			meshDialCalls.Load(), hop1.connCount.Load(), hop2.connCount.Load(), target.connCount.Load())
	}

	report := TestConnection(context.Background(), req, fixtureCredentials(opts, fixturePassword("p1"), fixturePassword("p2"), fixturePassword("prodpass")))
	if !report.OK || !report.Authenticated {
		t.Fatalf("TestConnection Mesh + 2-hop JumpChain failed: %+v", report)
	}
}

func TestJumpHopIndicesAndServerIDThreaded(t *testing.T) {
	vnet := newMemNet()
	hop0 := startTestSSHServer(t, vnet, "j0", "p0", "", nil)
	hop1 := startTestSSHServer(t, vnet, "j1", "p1", "", nil)
	target := startTestSSHServer(t, vnet, "t", "pt", "", nil)
	h0Host, h0Port := hop0.addr()
	h1Host, h1Port := hop1.addr()
	tHost, tPort := target.addr()

	var mu sync.Mutex
	var seen []string
	record := func(_ context.Context, info HostKeyCheckInfo) error {
		mu.Lock()
		defer mu.Unlock()
		hop := "nil"
		if info.JumpHop != nil {
			hop = strconv.Itoa(*info.JumpHop)
		}
		seen = append(seen, fmt.Sprintf("%s:%v:%s", info.ServerID, info.IsJump, hop))
		return nil
	}
	req := ConnectionRequest{
		ServerID: "srv-chain", Host: tHost, Port: tPort, Username: "t", AuthMethod: "password",
		JumpChain: []JumpConfig{
			{ID: "h0", Host: h0Host, Port: h0Port, Username: "j0", AuthMethod: "password"},
			{ID: "h1", Host: h1Host, Port: h1Port, Username: "j1", AuthMethod: "password"},
		},
	}
	pool := NewPool()
	defer pool.Close()
	mustAcquire(t, pool, req, fixtureCredentials(DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: record}, fixturePassword("p0"), fixturePassword("p1"), fixturePassword("pt"))).Release()
	want := "[srv-chain:true:0 srv-chain:true:1 srv-chain:false:nil]"
	if fmt.Sprint(seen) != want {
		t.Fatalf("pool jump hops = %v, want %s", seen, want)
	}
	seen = nil
	if rep := TestConnection(context.Background(), req, fixtureCredentials(DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: record}, fixturePassword("p0"), fixturePassword("p1"), fixturePassword("pt"))); !rep.OK {
		t.Fatalf("probe failed: %+v", rep)
	}
	if fmt.Sprint(seen) != want {
		t.Fatalf("probe jump hops = %v, want %s", seen, want)
	}
}
