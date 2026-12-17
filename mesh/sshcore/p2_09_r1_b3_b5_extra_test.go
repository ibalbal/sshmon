package sshcore

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestP209R1B3IndependentOTPPreservedAfterPubkey(t *testing.T) {
	vnet := newMemNet()
	_, clientPub, clientPEM := generateTestKey(t, "")
	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostSigner, err := ssh.NewSignerFromKey(hostPriv)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := vnet.Listen("tcp", "127.0.0.1:20301")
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
				var pubOK atomic.Bool
				cfg := &ssh.ServerConfig{
					PublicKeyCallback: func(meta ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
						if meta.User() == "ops" && bytes.Equal(key.Marshal(), clientPub.Marshal()) {
							pubOK.Store(true)
							return nil, &ssh.PartialSuccessError{
								Next: ssh.ServerAuthCallbacks{
									KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
										ans, cerr := client("2FA", "Enter TOTP", []string{"Verification code:"}, []bool{true})
										if cerr != nil {
											return nil, cerr
										}
										if len(ans) == 1 && ans[0] == "123456" {
											return nil, nil
										}
										return nil, errors.New("bad otp")
									},
								},
							}
						}
						return nil, errors.New("bad key")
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

	var otpPrompts atomic.Int32
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptOneTimeCode {
			otpPrompts.Add(1)
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "123456"}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()
	pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID:                "srv-b3-otp",
		Host:                    "127.0.0.1",
		Port:                    20301,
		Username:                "ops",
		AuthMethod:              "privateKey",
		RequireInlinePrivateKey: true,
	}, fixtureCredentials(DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: "sess-b3-otp",
	}, CredentialResult{PrivateKeyPEM: clientPEM}))
	if err != nil {
		t.Fatalf("pubkey + independent OTP auth failed: %v", err)
	}
	defer pc.Release()
	if otpPrompts.Load() != 1 {
		t.Fatalf("otpPrompts = %d, want 1", otpPrompts.Load())
	}
}

func TestP209R1B5DeletedCertFileAndBackgroundHostKeyCallback(t *testing.T) {
	vnet := newMemNet()
	caSigner, caPub, _ := generateTestKey(t, "")
	_, userPub, userPEM := generateTestKey(t, "")

	cert := &ssh.Certificate{
		Key:             userPub,
		CertType:        ssh.UserCert,
		KeyId:           "fwd-cert-user",
		ValidPrincipals: []string{"ops"},
		ValidAfter:      uint64(time.Now().Add(-time.Minute).Unix()),
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := cert.SignCert(rand.Reader, caSigner); err != nil {
		t.Fatal(err)
	}
	certLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(cert))) + "\n"

	dir := t.TempDir()
	keyPath := filepath.Join(dir, "id_ed25519")
	certPath := filepath.Join(dir, "id_ed25519-explicit.pub")
	if err := os.WriteFile(keyPath, []byte(userPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(certPath, []byte(certLine), 0o600); err != nil {
		t.Fatal(err)
	}

	// Server accepts ONLY CA-signed certs.
	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostSigner, err := ssh.NewSignerFromKey(hostPriv)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := vnet.Listen("tcp", "127.0.0.1:20302")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	var (
		mu          sync.Mutex
		activeConns []*ssh.ServerConn
	)
	dropAll := func() {
		mu.Lock()
		cs := activeConns
		activeConns = nil
		mu.Unlock()
		for _, c := range cs {
			_ = c.Close()
		}
	}
	defer dropAll()

	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PublicKeyCallback: func(meta ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
						cCert, ok := key.(*ssh.Certificate)
						if !ok {
							return nil, errors.New("cert required")
						}
						checker := &ssh.CertChecker{
							IsUserAuthority: func(auth ssh.PublicKey) bool {
								return bytes.Equal(auth.Marshal(), caPub.Marshal())
							},
						}
						if err := checker.CheckCert(meta.User(), cCert); err != nil {
							return nil, err
						}
						return nil, nil
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				mu.Lock()
				activeConns = append(activeConns, sc)
				mu.Unlock()
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()

	pool := NewPool()
	defer pool.Close()
	fm := NewForwardManager(pool, ForwardReconnectPolicy{
		BackoffDelay: func(int) time.Duration { return 15 * time.Millisecond },
		StableReset:  time.Second,
	})
	fm.LocalListen = vnet.Listen
	defer fm.CloseAll()

	var dialCalls, interactiveHKCalls, bgHKCalls atomic.Int32
	transport := tcpTransport(func(ctx context.Context, addr string) (net.Conn, error) {
		dialCalls.Add(1)
		return vnet.Dial(ctx, addr)
	})
	rules := []PortForwardRule{{ID: "r-cert", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: 9999}}
	req := &ConnectionRequest{
		ServerID:        "srv-delcert",
		Host:            "127.0.0.1",
		Port:            20302,
		Username:        "ops",
		AuthMethod:      "privateKey",
		PrivateKeyPath:  keyPath,
		CertificatePath: certPath,
	}
	opts := DialOptions{
		Transport:       transport,
		Broker:          PromptFunc(func(context.Context, PromptItem) (PromptResponse, error) { return PromptResponse{}, ErrPromptCancelled }),
		PromptSessionID: "interactive-sync-session",
		HostKeyCallback: func(context.Context, HostKeyCheckInfo) error {
			interactiveHKCalls.Add(1)
			return nil
		},
		BackgroundHostKeyCallback: func(context.Context, HostKeyCheckInfo) error {
			bgHKCalls.Add(1)
			return nil
		},
	}

	statuses, err := fm.SyncForwards(context.Background(), "srv-delcert", poolForwardTransport(pool, req, opts), rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("initial sync: %+v err=%v", statuses, err)
	}
	if interactiveHKCalls.Load() != 1 || bgHKCalls.Load() != 0 {
		t.Fatalf("initial HK calls: interactive=%d bg=%d, want (1, 0)", interactiveHKCalls.Load(), bgHKCalls.Load())
	}
	boundAddr := statuses[0].BoundAddress

	// 1) Drop connection while cert file exists -> background reconnect MUST use BackgroundHostKeyCallback, NOT interactive HK!
	dropAll()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if bgHKCalls.Load() >= 1 && fm.ListForwards("srv-delcert")[0].State == ForwardStateActive {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if bgHKCalls.Load() < 1 || interactiveHKCalls.Load() != 1 {
		t.Fatalf("background reconnect HK isolation failed: interactive=%d bg=%d", interactiveHKCalls.Load(), bgHKCalls.Load())
	}

	// 2) Delete certificate file & drop connection -> MUST lock in authRequired, 0 dials on inbound connection!
	if err := os.Remove(certPath); err != nil {
		t.Fatal(err)
	}
	dropAll()
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if fm.ListForwards("srv-delcert")[0].State == ForwardStateAuthRequired {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if got := fm.ListForwards("srv-delcert")[0].State; got != ForwardStateAuthRequired {
		t.Fatalf("deleted cert forward state = %q, want %q", got, ForwardStateAuthRequired)
	}
	dialsAtLock := dialCalls.Load()
	if c, derr := vnet.Dial(context.Background(), boundAddr); derr == nil {
		_ = c.Close()
	}
	time.Sleep(120 * time.Millisecond)
	if got := dialCalls.Load(); got != dialsAtLock {
		t.Fatalf("inbound connection while locked triggered extra dials: %d -> %d", dialsAtLock, got)
	}

	// 3) Restore cert file and re-run SyncForwards -> recovers cleanly to active!
	if err := os.WriteFile(certPath, []byte(certLine), 0o600); err != nil {
		t.Fatal(err)
	}
	statuses, err = fm.SyncForwards(context.Background(), "srv-delcert", poolForwardTransport(pool, req, opts), rules)
	if err != nil || len(statuses) != 1 || statuses[0].State != ForwardStateActive {
		t.Fatalf("recovery SyncForwards failed: %+v err=%v", statuses, err)
	}
}

func TestP209R1B1ConcurrentReconnectsAndDistinctHopCredentials(t *testing.T) {
	vnet := newMemNet()
	_, jumpHostPriv, _ := ed25519.GenerateKey(rand.Reader)
	jumpHostSigner, _ := ssh.NewSignerFromKey(jumpHostPriv)
	_, targetHostPriv, _ := ed25519.GenerateKey(rand.Reader)
	targetHostSigner, _ := ssh.NewSignerFromKey(targetHostPriv)

	jumpLn, err := vnet.Listen("tcp", "127.0.0.1:20310")
	if err != nil {
		t.Fatal(err)
	}
	defer jumpLn.Close()
	targetLn, err := vnet.Listen("tcp", "127.0.0.1:20311")
	if err != nil {
		t.Fatal(err)
	}
	defer targetLn.Close()

	// Jump server accepts BOTH jump-pw-A and jump-pw-B and forwards direct-tcpip.
	go func() {
		for {
			raw, aerr := jumpLn.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
						if string(pass) == "jump-pw-A" || string(pass) == "jump-pw-B" {
							return nil, nil
						}
						return nil, errors.New("bad jump pw")
					},
				}
				cfg.AddHostKey(jumpHostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for newCh := range chans {
					if newCh.ChannelType() != "direct-tcpip" {
						_ = newCh.Reject(ssh.UnknownChannelType, "only forward")
						continue
					}
					up, derr := vnet.Dial(context.Background(), "127.0.0.1:20311")
					if derr != nil {
						_ = newCh.Reject(ssh.ConnectionFailed, derr.Error())
						continue
					}
					ch, creqs, aerr := newCh.Accept()
					if aerr != nil {
						_ = up.Close()
						continue
					}
					go ssh.DiscardRequests(creqs)
					go func() {
						defer ch.Close()
						defer up.Close()
						done := make(chan struct{})
						go func() {
							defer close(done)
							buf := make([]byte, 4096)
							for {
								n, rerr := ch.Read(buf)
								if n > 0 {
									_, _ = up.Write(buf[:n])
								}
								if rerr != nil {
									return
								}
							}
						}()
						buf := make([]byte, 4096)
						for {
							n, rerr := up.Read(buf)
							if n > 0 {
								_, _ = ch.Write(buf[:n])
							}
							if rerr != nil {
								break
							}
						}
						<-done
					}()
				}
			}(raw)
		}
	}()

	// Target server accepts key auth.
	_, targetPub, targetPEM := generateTestKey(t, "")
	keyPath := filepath.Join(t.TempDir(), "target_id")
	if err := os.WriteFile(keyPath, []byte(targetPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			raw, aerr := targetLn.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
						if bytes.Equal(key.Marshal(), targetPub.Marshal()) {
							return nil, nil
						}
						return nil, errors.New("bad target key")
					},
				}
				cfg.AddHostKey(targetHostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for newCh := range chans {
					_ = newCh.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()

	pool := NewPool()
	defer pool.Close()
	mkReq := func(srvID string) ConnectionRequest {
		return ConnectionRequest{
			ServerID:       srvID,
			Host:           "127.0.0.1",
			Port:           20311,
			Username:       "ops",
			AuthMethod:     "privateKey",
			PrivateKeyPath: keyPath,
			JumpChain: []JumpConfig{{
				ID: "bastion", Host: "127.0.0.1", Port: 20310, Username: "jump", AuthMethod: "password",
			}},
		}
	}
	opts := DialOptions{Transport: tcpTransport(vnet.Dial), HostKeyCallback: acceptAnyHostKey}
	pcA, err := pool.Authenticate(context.Background(), mkReq("srv-A"), fixtureCredentials(opts, fixturePassword("jump-pw-A")))
	if err != nil {
		t.Fatalf("acquire A: %v", err)
	}
	pcB, err := pool.Authenticate(context.Background(), mkReq("srv-B"), fixtureCredentials(opts, fixturePassword("jump-pw-B")))
	if err != nil {
		t.Fatalf("acquire B: %v", err)
	}
	idA, idB := pcA.Identity(), pcB.Identity()
	chainA, chainB := chainOf(pcA.entry), chainOf(pcB.entry)
	hopA, okA := idA.prefix(0)
	hopB, okB := idB.prefix(0)
	if idA.Equal(idB) || !okA || !okB || hopA.Equal(hopB) {
		t.Fatalf("distinct hop credentials collided: target equal=%v hop equal=%v", idA.Equal(idB), hopA.Equal(hopB))
	}

	// Evict BOTH target transports while keeping both jump hops alive, then concurrently reconnect credential-free!
	pcA.Invalidate()
	pcB.Invalidate()

	var wg sync.WaitGroup
	var pcA2, pcB2 *PooledClient
	var errA, errB error
	wg.Add(2)
	go func() {
		defer wg.Done()
		pcA2, errA = pool.Recover(context.Background(), idA, chainA, mkReq("srv-A"), opts)
	}()
	go func() {
		defer wg.Done()
		pcB2, errB = pool.Recover(context.Background(), idB, chainB, mkReq("srv-B"), opts)
	}()
	wg.Wait()
	if errA != nil || errB != nil {
		t.Fatalf("concurrent reconnect failed: errA=%v errB=%v", errA, errB)
	}
	defer pcA2.Release()
	defer pcB2.Release()
	if pcA2.entry == pcB2.entry || !pcA2.Identity().Equal(idA) || !pcB2.Identity().Equal(idB) {
		t.Fatalf("concurrent reconnect broke hop credential isolation: same=%v", pcA2.entry == pcB2.entry)
	}
}
