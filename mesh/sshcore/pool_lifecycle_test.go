package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func mustAcquire(t *testing.T, pool *Pool, req ConnectionRequest, opts DialOptions) *PooledClient {
	t.Helper()
	pc, err := pool.Authenticate(context.Background(), req, opts)
	if err != nil {
		t.Fatalf("Acquire(%s): %v", req.ServerID, err)
	}
	return pc
}

func waitCount(t *testing.T, counter *atomic.Int32, min int32, label string) {
	t.Helper()
	for dl := time.Now().Add(time.Second); time.Now().Before(dl); time.Sleep(10 * time.Millisecond) {
		if counter.Load() >= min {
			return
		}
	}
	t.Fatalf("%s: got %d, want >= %d", label, counter.Load(), min)
}

func TestPoolEvictIdleOnlyEvictsUnreferenced(t *testing.T) {
	vnet := newMemNet()
	host, port := startTestSSHServer(t, vnet, "ops", "pw", "", nil).addr()
	pool := NewPool()
	defer pool.Close()
	pool.SetIdleTTL(time.Hour)

	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	base := ConnectionRequest{ServerID: "srv-evict", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	active, other := base, base
	other.ServerID = "srv-other"

	pcIdle := mustAcquire(t, pool, base, fixtureCredentials(opts, fixturePassword("pw")))
	pcActive := mustAcquire(t, pool, active, fixtureCredentials(opts, CredentialResult{Password: "pw", Passphrase: "active"}))
	pcOther := mustAcquire(t, pool, other, fixtureCredentials(opts, fixturePassword("pw")))
	pcIdle.Release()
	pcOther.Release()

	if n := pool.EvictIdle("  srv-evict "); n != 1 || pcIdle.IsAlive() {
		t.Fatalf("EvictIdle removed=%d idleAlive=%v, want 1/false", n, pcIdle.IsAlive())
	}
	if !pcActive.IsAlive() || !pcOther.IsAlive() {
		t.Fatal("active entry and other server's idle entry must remain alive")
	}
	if n := pool.EvictIdle("srv-evict"); n != 0 {
		t.Fatalf("EvictIdle with only active entry removed %d, want 0", n)
	}
	pcActive.Release()
	if n := pool.EvictIdle("srv-evict"); n != 1 || pool.ActiveCount() != 1 {
		t.Fatalf("second EvictIdle removed=%d active=%d, want 1/1", n, pool.ActiveCount())
	}
}

func TestPoolBorrowUsesExactIdentity(t *testing.T) {
	vnet := newMemNet()
	host, port := startTestSSHServer(t, vnet, "ops", "pw", "", nil).addr()
	pool := NewPool()
	t.Cleanup(pool.Close)
	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	base := ConnectionRequest{ServerID: "record", Host: host, Port: port, Username: "ops"}
	second := base
	second.ServerID = "record-2"
	firstClient := mustAcquire(t, pool, base, fixtureCredentials(opts, fixturePassword("pw")))
	defer firstClient.Release()
	secondClient := mustAcquire(t, pool, second, fixtureCredentials(opts, fixturePassword("pw")))
	defer secondClient.Release()

	if candidate, err := borrowLease(context.Background(), pool, nil, base); err == nil {
		candidate.Release()
		t.Fatal("an absent identity selected a connection")
	}
	match, err := borrowLease(context.Background(), pool, secondClient, second)
	if err != nil {
		t.Fatalf("the requested identity was not found: %v", err)
	}
	defer match.Release()
	if match.entry != secondClient.entry || match.entry == firstClient.entry {
		t.Fatal("lookup selected a connection with different credentials")
	}
}

func TestPoolMaxConcurrentHandshakesPerServer(t *testing.T) {
	vnet := newMemNet()
	host, port := startTestSSHServer(t, vnet, "ops", "pw", "", nil).addr()
	entered, release := make(chan struct{}, 4), make(chan struct{})
	var inFlight, peak atomic.Int32
	opts := DialOptions{
		HostKeyCallback: acceptAnyHostKey,
		Transport: tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
			cur := inFlight.Add(1)
			for p := peak.Load(); cur > p && !peak.CompareAndSwap(p, cur); p = peak.Load() {
			}
			defer inFlight.Add(-1)
			entered <- struct{}{}
			select {
			case <-release:
				return vnet.Dial(ctx, addr)
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}),
	}
	pool := NewPool()
	defer pool.Close()
	base := ConnectionRequest{ServerID: "srv-sem", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	rSecond, rAlt, rWait := base, base, base
	reqs := []ConnectionRequest{base, rSecond, rAlt}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var wg sync.WaitGroup
	errs := make([]error, len(reqs))
	pcs := make([]*PooledClient, len(reqs))
	for i, r := range reqs {
		wg.Add(1)
		go func(idx int, req ConnectionRequest) {
			defer wg.Done()
			pcs[idx], errs[idx] = pool.Authenticate(ctx, req, fixtureCredentials(opts, fixturePassword("pw")))
		}(i, r)
	}
	for range maxConcurrentHandshakesPerServer {
		select {
		case <-entered:
		case <-ctx.Done():
			t.Fatal("timed out waiting for initial handshakes")
		}
	}
	select {
	case <-entered:
		t.Fatal("3rd concurrent handshake started before a slot was released")
	case <-time.After(60 * time.Millisecond):
	}
	waitCtx, cancelWait := context.WithTimeout(ctx, 40*time.Millisecond)
	defer cancelWait()
	if _, err := pool.Authenticate(waitCtx, rWait, fixtureCredentials(opts, fixturePassword("pw"))); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded for queued waiter, got %v", err)
	}
	close(release)
	wg.Wait()
	for i, err := range errs {
		if err != nil {
			t.Fatalf("Acquire[%d]: %v", i, err)
		}
		pcs[i].Release()
	}
	if got := peak.Load(); got != maxConcurrentHandshakesPerServer {
		t.Fatalf("peak concurrent handshakes = %d, want %d", got, maxConcurrentHandshakesPerServer)
	}
}

func TestPoolHandshakeRTTmsAndKeepaliveControls(t *testing.T) {
	if (*PooledClient)(nil).HandshakeRTTms() != -1 || (&PooledClient{}).HandshakeRTTms() != -1 || (&PooledClient{entry: &poolEntry{}}).HandshakeRTTms() != -1 {
		t.Fatal("expected unknown/nil HandshakeRTTms == -1")
	}
	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "pw", "", nil)
	host, port := srv.addr()
	req := ConnectionRequest{ServerID: "srv-rtt", Host: host, Port: port, Username: "ops", AuthMethod: "password"}

	pool := NewPool()
	defer pool.Close()
	pool.SetKeepalivePolicy(10*time.Second, 2*time.Second, 2)
	pool.SetKeepalivePaused(true)
	pc := mustAcquire(t, pool, req, fixtureCredentials(DialOptions{
		HostKeyCallback: acceptAnyHostKey,
		Transport: tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
			time.Sleep(25 * time.Millisecond)
			return vnet.Dial(ctx, addr)
		}),
	}, fixturePassword("pw")))
	defer pc.Release()
	if rtt := pc.HandshakeRTTms(); rtt < 20 {
		t.Fatalf("HandshakeRTTms = %d, want >= 20", rtt)
	}
	pool.TriggerProbeNow() // ignored while paused
	time.Sleep(60 * time.Millisecond)
	if got := srv.keepaliveCount.Load(); got != 0 {
		t.Fatalf("expected 0 keepalive probes while paused, got %d", got)
	}
	pool.SetKeepalivePaused(false)
	pool.TriggerProbeNow() // bypasses interval/2 (5s) throttle
	waitCount(t, &srv.keepaliveCount, 1, "immediate probe after TriggerProbeNow")

	srv2 := startTestSSHServer(t, vnet, "ops", "pw", "", nil)
	h2, p2 := srv2.addr()
	pool2 := NewPool()
	defer pool2.Close()
	pool2.SetKeepalivePolicy(25*time.Millisecond, time.Second, 2)
	pool2.SetKeepalivePaused(true)
	pc2 := mustAcquire(t, pool2, ConnectionRequest{ServerID: "srv-pause", Host: h2, Port: p2, Username: "ops", AuthMethod: "password"}, fixtureCredentials(DialOptions{
		Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey,
	}, fixturePassword("pw")))
	defer pc2.Release()
	time.Sleep(75 * time.Millisecond)
	if got := srv2.keepaliveCount.Load(); got != 0 {
		t.Fatalf("expected 0 periodic probes while paused, got %d", got)
	}
	pool2.SetKeepalivePaused(false)
	waitCount(t, &srv2.keepaliveCount, 1, "periodic probes after unpause")
}

func startChallengeSSHServer(t *testing.T, vnet *memNet, singleQ *atomic.Bool) (string, int) {
	t.Helper()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	hostSigner, _, _ := generateTestKey(t, "")
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(raw net.Conn) {
				cfg := &ssh.ServerConfig{KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
					if singleQ.Load() {
						ans, err := client("OTP", "Enter code", []string{"Verification code: "}, []bool{true})
						if err != nil || len(ans) != 1 || ans[0] != "999111" {
							return nil, errors.New("bad otp")
						}
						return nil, nil
					}
					ans, err := client("MFA Check", "Enter both", []string{"Token A: ", "PIN: "}, []bool{true, false})
					if err != nil || len(ans) != 2 || ans[0] != "tok-1" || ans[1] != "4321" {
						return nil, errors.New("bad challenge")
					}
					return nil, nil
				}}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
				if err != nil {
					_ = raw.Close()
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(c)
		}
	}()
	h, ps, _ := net.SplitHostPort(ln.Addr().String())
	p, _ := strconv.Atoi(ps)
	return h, p
}

func TestKeyboardInteractiveChallengeBatchingAndTrustGuards(t *testing.T) {
	vnet := newMemNet()
	var singleQ atomic.Bool
	host, port := startChallengeSSHServer(t, vnet, &singleQ)
	req := ConnectionRequest{ServerID: "srv-challenge", Host: host, Port: port, Username: "u", AuthMethod: "automatic"}
	dial := func(hk HostKeyCallbackFunc, fn PromptFunc) (*PooledClient, error) {
		pool := NewPool()
		t.Cleanup(pool.Close)
		return pool.Authenticate(context.Background(), req, DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: hk, Broker: fn})
	}
	if _, err := dial(nil, func(context.Context, PromptItem) (PromptResponse, error) {
		return PromptResponse{Accepted: true, Answers: []string{"tok-1", "4321"}}, nil
	}); !errors.Is(err, ErrHostKeyUnknown) {
		t.Fatalf("nil HostKeyCallback: got %v, want ErrHostKeyUnknown", err)
	}
	var got PromptItem
	var calls atomic.Int32
	d, err := dial(acceptAnyHostKey, func(_ context.Context, item PromptItem) (PromptResponse, error) {
		calls.Add(1)
		got = item
		return PromptResponse{Accepted: true, Answers: []string{"tok-1", "4321"}}, nil
	})
	if err != nil {
		t.Fatalf("batched challenge failed: %v", err)
	}
	d.Invalidate()
	if calls.Load() != 1 || got.Kind != PromptChallenge || got.Title != "MFA Check" || got.Instruction != "Enter both" ||
		got.ServerID != "srv-challenge" || got.JumpHop != nil || len(got.Questions) != 2 ||
		got.Questions[0] != (PromptQuestion{Text: "Token A:", Echo: true}) ||
		got.Questions[1] != (PromptQuestion{Text: "PIN:", Echo: false}) {
		t.Fatalf("unexpected batched challenge (calls=%d): %+v", calls.Load(), got)
	}
	if _, err := dial(acceptAnyHostKey, func(context.Context, PromptItem) (PromptResponse, error) {
		return PromptResponse{Accepted: true, Answers: []string{"only-one"}}, nil
	}); !errors.Is(err, ErrAuthFailed) {
		t.Fatalf("wrong answer len: got %v, want ErrAuthFailed", err)
	}
	if _, err := dial(acceptAnyHostKey, func(context.Context, PromptItem) (PromptResponse, error) {
		return PromptResponse{Accepted: false}, nil
	}); !errors.Is(err, ErrPromptCancelled) {
		t.Fatalf("cancelled challenge: got %v, want ErrPromptCancelled", err)
	}
	singleQ.Store(true)
	d2, err := dial(acceptAnyHostKey, func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind != PromptOneTimeCode || item.ServerID != "srv-challenge" {
			return PromptResponse{}, fmt.Errorf("unexpected item: %+v", item)
		}
		return PromptResponse{Accepted: true, Answers: []string{"999111"}}, nil
	})
	if err != nil {
		t.Fatalf("single-question Answers[0] failed: %v", err)
	}
	d2.Invalidate()
	for _, sentinel := range []error{ErrHostKeyRevoked, ErrAuthFailed, ErrPassphraseRequired} {
		if !isForwardTerminalFailure(sentinel) {
			t.Fatalf("expected isForwardTerminalFailure(%v) == true", sentinel)
		}
	}
	if !isForwardHostKeyFailure(ErrHostKeyRevoked) || isForwardAuthFailure(ErrHostKeyRevoked) {
		t.Fatal("ErrHostKeyRevoked should classify as host-key failure, not auth failure")
	}
	for _, sentinel := range []error{ErrAuthFailed, ErrPassphraseRequired} {
		if !isForwardAuthFailure(sentinel) || isForwardHostKeyFailure(sentinel) {
			t.Fatalf("%v should classify as auth failure, not host-key failure", sentinel)
		}
	}
	if err := classifyHandshakeError(fmt.Errorf("wrap: %w", ErrHostKeyRevoked)); !errors.Is(err, ErrHostKeyRevoked) {
		t.Fatalf("expected ErrHostKeyRevoked pass-through, got %v", err)
	}
}
