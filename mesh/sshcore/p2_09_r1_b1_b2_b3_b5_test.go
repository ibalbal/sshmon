package sshcore

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestP209R1B1CredentialFreeReconnectIdentityIsolation(t *testing.T) {
	vnet := newMemNet()
	hostSigner, _, _ := generateTestKey(t, "")
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	var authA, authB atomic.Int32
	var activeConns []*ssh.ServerConn
	var mu = make(chan struct{}, 1)
	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PasswordCallback: func(cm ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
						if cm.User() != "ops" {
							return nil, errors.New("bad user")
						}
						switch string(pass) {
						case "PASS_A":
							authA.Add(1)
							return nil, nil
						case "PASS_B":
							authB.Add(1)
							return nil, nil
						default:
							return nil, errors.New("bad pass")
						}
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				mu <- struct{}{}
				activeConns = append(activeConns, sc)
				<-mu
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()
	dropAll := func() {
		mu <- struct{}{}
		cs := activeConns
		activeConns = nil
		<-mu
		for _, sc := range cs {
			_ = sc.Close()
		}
	}

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	for i := 0; i < len(portStr); i++ {
		port = port*10 + int(portStr[i]-'0')
	}

	pool := NewPool()
	defer pool.Close()

	baseReq := ConnectionRequest{ServerID: "srv-b1", Host: host, Port: port, Username: "ops", AuthMethod: "password"}
	reqA := baseReq
	reqB := baseReq

	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	pcA, err := pool.Authenticate(context.Background(), reqA, fixtureCredentials(opts, fixturePassword("PASS_A")))
	if err != nil {
		t.Fatalf("initial A: %v", err)
	}
	pcB, err := pool.Authenticate(context.Background(), reqB, fixtureCredentials(opts, fixturePassword("PASS_B")))
	if err != nil {
		t.Fatalf("initial B: %v", err)
	}
	idA, idB := pcA.Identity(), pcB.Identity()
	pcA.Release()
	pcB.Release()

	// Drop both transports so both must reconnect credential-free.
	dropAll()
	time.Sleep(50 * time.Millisecond)

	// Session A recovers its identity credential-free and answers the prompt with PASS_A.
	optsReconnA := opts
	optsReconnA.Broker = PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "PASS_A"}, nil
	})
	pcA2, err := pool.Recover(context.Background(), idA, TransportChain{}, baseReq, optsReconnA)
	if err != nil {
		t.Fatalf("reconnect A: %v", err)
	}
	defer pcA2.Release()

	// Session B now attempts a credential-free recovery WITHOUT an interactive broker.
	// It MUST NOT borrow Session A's recovered transport.
	pcB2, err := pool.Recover(context.Background(), idB, TransportChain{}, baseReq, opts)
	if err == nil {
		pcB2.Release()
		t.Fatalf("Q47 ISOLATION VIOLATION: Session B (fpB) borrowed Session A's reconnected transport (pcA2.Client == pcB2.Client: %v)", pcA2.entry == pcB2.entry)
	}
}

func TestP209R1B1TargetOnlyDisconnectReusesLiveJumpHop(t *testing.T) {
	vnet := newMemNet()
	jumpSrv := startTestSSHServer(t, vnet, "jumpu", "JUMP_PW", "", nil)
	jHost, jPort := jumpSrv.addr()
	_, targetPub, targetPEM := generateTestKey(t, "")
	targetKeyPath := filepath.Join(t.TempDir(), "target_ed25519")
	if err := os.WriteFile(targetKeyPath, []byte(targetPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	targetSrv := startTestSSHServer(t, vnet, "ops", "", "", targetPub)
	tHost, tPort := targetSrv.addr()

	pool := NewPool()
	defer pool.Close()

	reqWithCreds := ConnectionRequest{
		ServerID:       "srv-jump-reuse",
		Host:           tHost,
		Port:           tPort,
		Username:       "ops",
		AuthMethod:     "privateKey",
		PrivateKeyPath: targetKeyPath,
		JumpChain: []JumpConfig{{
			ID:         "j1",
			Host:       jHost,
			Port:       jPort,
			Username:   "jumpu",
			AuthMethod: "password",
		}},
	}
	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	pc1, err := pool.Authenticate(context.Background(), reqWithCreds, fixtureCredentials(opts, fixturePassword("JUMP_PW")))
	if err != nil {
		t.Fatalf("initial jump acquire: %v", err)
	}
	if jumpSrv.authSuccessCount.Load() != 1 || targetSrv.authSuccessCount.Load() != 1 {
		t.Fatalf("initial counts jump=%d target=%d", jumpSrv.authSuccessCount.Load(), targetSrv.authSuccessCount.Load())
	}
	savedID, savedChain := pc1.Identity(), chainOf(pc1.entry)
	// Also keep jump alive by disconnecting ONLY target!
	targetSrv.dropAllConnections()
	select {
	case <-pc1.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for target disconnect")
	}
	pc1.Release()

	// Credential-free reconnect (jump Password stripped, target uses disk key):
	// Jump transport is still warm in the pool (idleTTL=60s); reconnecting target MUST reuse live jump with 0 jump re-auth!
	reconnReq := reqWithCreds
	reconnReq.JumpChain = []JumpConfig{{
		ID:         "j1",
		Host:       jHost,
		Port:       jPort,
		Username:   "jumpu",
		AuthMethod: "password",
	}}
	pc2, err := pool.Recover(context.Background(), savedID, savedChain, reconnReq, opts)
	if err != nil {
		t.Fatalf("target-only reconnect failed instead of reusing live jump hop: %v", err)
	}
	defer pc2.Release()
	if jumpSrv.authSuccessCount.Load() != 1 {
		t.Fatalf("jump hop re-authenticated (%d times), want 1 (reused live jump)", jumpSrv.authSuccessCount.Load())
	}
}

func TestP209R1B3SinglePasswordPromptAcrossPasswordAndKbdInt(t *testing.T) {
	vnet := newMemNet()
	hostSigner, _, _ := generateTestKey(t, "")
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
						if string(pass) == "good-pw" {
							return nil, nil
						}
						return nil, errors.New("bad password")
					},
					KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
						ans, cerr := client("", "", []string{"ops@host's password:"}, []bool{false})
						if cerr != nil {
							return nil, cerr
						}
						if len(ans) == 1 && ans[0] == "good-pw" {
							return nil, nil
						}
						return nil, errors.New("bad kbdint")
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	for i := 0; i < len(portStr); i++ {
		port = port*10 + int(portStr[i]-'0')
	}

	var promptCount atomic.Int32
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptPassword {
			promptCount.Add(1)
			return PromptResponse{PromptID: item.PromptID, Accepted: false, Reason: "cancelled"}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()

	_, err = pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID:   "srv-b3",
		Host:       host,
		Port:       port,
		Username:   "ops",
		AuthMethod: "password",
	}, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: "sess-b3",
	})
	if err == nil {
		t.Fatal("expected auth cancel error")
	}
	if got := promptCount.Load(); got != 1 {
		t.Fatalf("password prompted %d times across password+keyboard-interactive on single attempt, want 1", got)
	}
}

func TestP209R1B2AgentAuthPromptsPasswordWhenServerRequiresPassword(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "ops", "pw-agent-fallback", "", nil)
	host, port := srv.addr()

	var prompts atomic.Int32
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptPassword {
			prompts.Add(1)
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "pw-agent-fallback"}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()

	// Swift .automatic maps to authMethod:"agent". On reconnect with Password:"",
	// when broker != nil and server accepts password, client MUST prompt once via PromptBroker.
	pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID:   "srv-b2-agent",
		Host:       host,
		Port:       port,
		Username:   "ops",
		AuthMethod: "agent",
	}, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: "sess-b2-agent",
	})
	if err != nil {
		t.Fatalf("agent authMethod reconnect failed without prompting password: %v (prompts=%d)", err, prompts.Load())
	}
	defer pc.Release()
	if prompts.Load() != 1 {
		t.Fatalf("prompts = %d, want 1", prompts.Load())
	}
}

func TestP209R1B5DeletedKeyFileAndCertFileLockForwardAuthRequired(t *testing.T) {
	vnet := newMemNet()
	_, pub, pemStr := generateTestKey(t, "")
	keyDir := t.TempDir()
	keyPath := filepath.Join(keyDir, "id_ed25519")
	if err := os.WriteFile(keyPath, []byte(pemStr), 0o600); err != nil {
		t.Fatal(err)
	}
	srv := startTestSSHServer(t, vnet, "ops", "", "", pub)
	host, port := srv.addr()

	pool := NewPool()
	defer pool.Close()
	fm := NewForwardManager(pool, ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return 15 * time.Millisecond },
		StableReset:  time.Second,
	})
	fm.LocalListen = vnet.Listen
	defer fm.CloseAll()

	var dialCalls atomic.Int32
	transport := tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
		dialCalls.Add(1)
		return vnet.Dial(ctx, addr)
	})
	rules := []PortForwardRule{{ID: "r-del", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
	req := &ConnectionRequest{ServerID: "srv-delkey", Host: host, Port: port, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: keyPath}
	statuses, err := fm.SyncForwards(context.Background(), "srv-delkey", poolForwardTransport(pool, req, DialOptions{Transport: transport, HostKeyCallback: acceptAnyHostKey}), rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("initial sync: %+v err=%v", statuses, err)
	}
	boundAddr := statuses[0].BoundAddress

	// Delete the key file from disk and drop SSH connection.
	if err := os.Remove(keyPath); err != nil {
		t.Fatal(err)
	}
	srv.dropAllConnections()

	// Forward MUST classify missing key file as authRequired and STOP retrying!
	deadline := time.Now().Add(1500 * time.Millisecond)
	var finalState string
	for time.Now().Before(deadline) {
		st := fm.ListForwards("srv-delkey")
		if len(st) == 1 {
			finalState = st[0].State
			if finalState == ForwardStateAuthRequired {
				break
			}
		}
		time.Sleep(15 * time.Millisecond)
	}
	if finalState != ForwardStateAuthRequired {
		t.Fatalf("deleted key file forward state = %q, want %q (dials=%d)", finalState, ForwardStateAuthRequired, dialCalls.Load())
	}
	dialsAtLock := dialCalls.Load()
	// Opening a new inbound TCP connection while locked in authRequired MUST NOT trigger any new dial!
	if c, derr := vnet.Dial(context.Background(), boundAddr); derr == nil {
		_ = c.Close()
	}
	time.Sleep(120 * time.Millisecond)
	if got := dialCalls.Load(); got != dialsAtLock {
		t.Fatalf("inbound connection while locked in authRequired triggered %d extra dials (dialsAtLock=%d, now=%d)", got-dialsAtLock, dialsAtLock, got)
	}
	if !strings.EqualFold(fm.ListForwards("srv-delkey")[0].State, ForwardStateAuthRequired) {
		t.Fatalf("state left authRequired without SyncForwards")
	}
}
