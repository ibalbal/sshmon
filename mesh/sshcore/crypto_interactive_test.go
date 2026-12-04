package sshcore

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

func TestExternalSignerSecureEnclaveP256AndBrokerBridge(t *testing.T) {
	p256Priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate P-256: %v", err)
	}
	sshPub, err := ssh.NewPublicKey(&p256Priv.PublicKey)
	if err != nil {
		t.Fatalf("ssh.NewPublicKey P-256: %v", err)
	}
	pubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sshPub))) + " secure-enclave@mac"

	vnet := newMemNet()
	srv := startTestSSHServer(t, vnet, "seuser", "", "", sshPub)
	sHost, sPort := srv.addr()

	var externalSignCalls atomic.Int32
	broker := NewCallbackPromptBroker(func(ctx context.Context, item PromptItem) (PromptResponse, error) {
		switch item.Kind {
		case PromptHostKeyUnknown:
			return PromptResponse{PromptID: item.PromptID, Accepted: true}, nil
		case PromptExternalSign:
			externalSignCalls.Add(1)
			if item.KeyRef != "se://identity/test-se-p256" {
				return PromptResponse{}, errors.New("unexpected keyRef: " + item.KeyRef)
			}
			challenge, derr := base64.StdEncoding.DecodeString(item.PromptText)
			if derr != nil {
				return PromptResponse{}, derr
			}
			digest := sha256.Sum256(challenge)
			// Return 64-byte IEEE P1363 raw (r || s) just like CryptoKit P256.Signing.ECDSASignature.rawRepresentation!
			r, s, serr := ecdsa.Sign(rand.Reader, p256Priv, digest[:])
			if serr != nil {
				return PromptResponse{}, serr
			}
			var p1363 [64]byte
			r.FillBytes(p1363[:32])
			s.FillBytes(p1363[32:])
			return PromptResponse{
				PromptID: item.PromptID,
				Accepted: true,
				Secret:   base64.StdEncoding.EncodeToString(p1363[:]),
			}, nil
		default:
			return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
		}
	})

	pool := NewPool()
	defer pool.Close()

	pc, err := pool.Acquire(context.Background(), ConnectionRequest{
		ServerID:       "se-server",
		Host:           sHost,
		Port:           sPort,
		Username:       "seuser",
		AuthMethod:     "privateKey",
		PrivateKeyPath: "se://identity/test-se-p256",
		ExternalKeys: []ExternalKeySpec{
			{
				KeyRef:    "se://identity/test-se-p256",
				PublicKey: pubLine,
			},
		},
		KnownHostsPath: filepath.Join(t.TempDir(), "known_hosts"),
	}, DialOptions{
		DirectDial:      vnet.Dial,
		Broker:          broker,
		PromptSessionID: "se-sess-1",
	})
	if err != nil {
		t.Fatalf("Secure Enclave P-256 external signer auth failed: %v", err)
	}
	defer pc.Release()

	if externalSignCalls.Load() == 0 {
		t.Fatal("expected PromptExternalSign challenge to be invoked")
	}
}

func TestSSHUserCertificateCompanionExplicitAndCustomIdentityAgent(t *testing.T) {
	// Create a User CA
	_, caPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen CA: %v", err)
	}
	caSigner, err := ssh.NewSignerFromKey(caPriv)
	if err != nil {
		t.Fatalf("ca signer: %v", err)
	}

	// Start a cert-checking SSH server using CertChecker
	vnet := newMemNet()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	hostSigner, _, _ := generateTestKey(t, "")

	checker := &ssh.CertChecker{
		IsUserAuthority: func(auth ssh.PublicKey) bool {
			return bytes.Equal(auth.Marshal(), caSigner.PublicKey().Marshal())
		},
	}

	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				cfg := &ssh.ServerConfig{
					PublicKeyCallback: func(conn ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
						return checker.Authenticate(conn, key)
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					_ = c.Close()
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

	sHost, sPortStr, _ := net.SplitHostPort(ln.Addr().String())
	var sPort int
	_, _ = io.WriteString(io.Discard, sPortStr)
	for i := 0; i < len(sPortStr); i++ {
		sPort = sPort*10 + int(sPortStr[i]-'0')
	}

	signUserCert := func(pub ssh.PublicKey, principal string) string {
		cert := &ssh.Certificate{
			Key:             pub,
			Serial:          42,
			CertType:        ssh.UserCert,
			KeyId:           "cert-" + principal,
			ValidPrincipals: []string{principal},
			ValidAfter:      uint64(time.Now().Add(-5 * time.Minute).Unix()),
			ValidBefore:     uint64(time.Now().Add(1 * time.Hour).Unix()),
		}
		if err := cert.SignCert(rand.Reader, caSigner); err != nil {
			t.Fatalf("sign cert: %v", err)
		}
		return string(ssh.MarshalAuthorizedKey(cert))
	}

	opts := DialOptions{
		DirectDial: vnet.Dial,
		CustomHostKeyCallback: func(_ context.Context, _ bool, _ string, _ int, _ string, _ net.Addr, _ ssh.PublicKey, _ *PromptBroker, _ string) error {
			return nil
		},
	}

	// Case 1: Companion `<key>-cert.pub` auto-discovery + multi-IdentityFile fallback
	keyDir := t.TempDir()
	_, userPub1, userPEM1 := generateTestKey(t, "")
	keyPath1 := filepath.Join(keyDir, "id_ed25519")
	if err := os.WriteFile(keyPath1, []byte(userPEM1), 0o600); err != nil {
		t.Fatalf("write key: %v", err)
	}
	if err := os.WriteFile(keyPath1+"-cert.pub", []byte(signUserCert(userPub1, "alice")), 0o644); err != nil {
		t.Fatalf("write cert: %v", err)
	}

	pool := NewPool()
	defer pool.Close()

	pc1, err := pool.Acquire(context.Background(), ConnectionRequest{
		ServerID:   "cert-companion",
		Host:       sHost,
		Port:       sPort,
		Username:   "alice",
		AuthMethod: "privateKey",
		IdentityFiles: []string{
			filepath.Join(keyDir, "nonexistent_id_rsa"),
			keyPath1,
		},
	}, opts)
	if err != nil {
		t.Fatalf("companion -cert.pub + multi-IdentityFile auth failed: %v", err)
	}
	pc1.Release()

	// Case 2: Custom `IdentityAgent` Unix socket + explicit `CertificatePEM` bound to agent key!
	shortDir, err := os.MkdirTemp("/tmp", "smag-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	defer os.RemoveAll(shortDir)
	agentSock := filepath.Join(shortDir, "custom-1p.sock")

	keyring := agent.NewKeyring()
	agPubRaw, agPrivRaw, _ := ed25519.GenerateKey(rand.Reader)
	if err := keyring.Add(agent.AddedKey{PrivateKey: agPrivRaw, Comment: "1p-agent-key"}); err != nil {
		t.Fatalf("keyring add: %v", err)
	}
	agSSHPub, _ := ssh.NewPublicKey(agPubRaw)
	explicitCert := signUserCert(agSSHPub, "bob")

	agLn, err := net.Listen("unix", agentSock)
	if err != nil {
		t.Fatalf("listen agent unix: %v", err)
	}
	defer agLn.Close()
	// Verify DiscoverAgentSockets detects real AF_UNIX sockets
	t.Setenv("SSH_AUTH_SOCK", agentSock)
	discovered := DiscoverAgentSockets()
	foundCustomSock := false
	for _, cand := range discovered {
		if cand.Path == agentSock {
			foundCustomSock = true
			break
		}
	}
	if !foundCustomSock {
		t.Fatalf("expected DiscoverAgentSockets to discover %s, got %+v", agentSock, discovered)
	}

	prevAgentDial := agentDialUnix
	agentDialUnix = func(sock string) (net.Conn, error) {
		if ExpandPath(sock) != agentSock {
			return nil, errors.New("unexpected agent socket: " + sock)
		}
		c1, c2 := newMemConnPair("sshcore-client", agentSock)
		go func() {
			defer c2.Close()
			_ = agent.ServeAgent(keyring, c2)
		}()
		return c1, nil
	}
	defer func() { agentDialUnix = prevAgentDial }()

	pc2, err := pool.Acquire(context.Background(), ConnectionRequest{
		ServerID:       "cert-custom-agent",
		Host:           sHost,
		Port:           sPort,
		Username:       "bob",
		AuthMethod:     "agent",
		IdentityAgent:  agentSock,
		CertificatePEM: explicitCert,
	}, opts)
	if err != nil {
		t.Fatalf("custom IdentityAgent + explicit CertificatePEM failed: %v", err)
	}
	pc2.Release()

	// Verify IdentityAgent="none" strictly disables agent access
	if signers, _, ok := collectAgentSignersWithConfig("none"); ok || len(signers) != 0 {
		t.Fatalf("expected IdentityAgent=none to return zero signers, got %d", len(signers))
	}

	// Case 3: FIDO2 sk-ssh-ed25519@openssh.com stub extraction
	skRawPub, _, _ := ed25519.GenerateKey(rand.Reader)
	skWirePub := ssh.Marshal(struct {
		KeyType     string
		PubBytes    []byte
		Application string
	}{
		KeyType:     ssh.KeyAlgoSKED25519,
		PubBytes:    skRawPub,
		Application: "ssh:",
	})
	var stubBody bytes.Buffer
	stubBody.WriteString("openssh-key-v1\x00")
	writeWireStr := func(b []byte) {
		var l [4]byte
		binary.BigEndian.PutUint32(l[:], uint32(len(b)))
		stubBody.Write(l[:])
		stubBody.Write(b)
	}
	writeWireStr([]byte("none"))
	writeWireStr([]byte("none"))
	writeWireStr(nil)
	var oneKey [4]byte
	binary.BigEndian.PutUint32(oneKey[:], 1)
	stubBody.Write(oneKey[:])
	writeWireStr(skWirePub)
	writeWireStr([]byte("dummy-private-handle"))
	skPEM := pem.EncodeToMemory(&pem.Block{Type: "OPENSSH PRIVATE KEY", Bytes: stubBody.Bytes()})

	extractedSK, ok := extractFIDO2SKPublicKeyFromPrivateKeyStub(skPEM, "")
	if !ok || extractedSK.Type() != ssh.KeyAlgoSKED25519 {
		t.Fatalf("expected sk-ssh-ed25519@openssh.com public key extraction from openssh-key-v1 stub, ok=%v pub=%v", ok, extractedSK)
	}
}

func TestInteractiveUTF8NegotiationPersistentTmuxAndBulkPoolLane(t *testing.T) {
	// 1. Sanitization & persistent session command wrapping
	if got := SanitizePersistentSessionName("work'; rm -rf /; #"); got != "workrm-rf" {
		t.Fatalf("unexpected sanitized session name: %q", got)
	}
	plan := SelectBestUTF8Locale("", "POSIX", "C", []string{"C", "C.utf8", "en_US.utf8"})
	if plan.Lang != "en_US.UTF-8" || !plan.ProbedAvailable || plan.DefaultIsUTF8 {
		t.Fatalf("unexpected locale plan: %+v", plan)
	}
	cmd := BuildInteractiveShellCommand(plan, false, PersistentSessionTmux, "dev-main")
	if !strings.Contains(cmd, "export LANG='en_US.UTF-8' LC_CTYPE='en_US.UTF-8'") ||
		!strings.Contains(cmd, "exec tmux new-session -A -s 'dev-main'") {
		t.Fatalf("unexpected tmux shell command: %s", cmd)
	}
	autoCmd := BuildInteractiveShellCommand(plan, true, PersistentSessionAuto, "ops")
	if !strings.Contains(autoCmd, "tmux new-session -A -s 'ops'") || !strings.Contains(autoCmd, "zellij attach -c 'ops'") {
		t.Fatalf("unexpected auto persistent command: %s", autoCmd)
	}

	// 2. Bulk vs Interactive pool lane isolation + CWD probe
	vnet := newMemNet()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	hostSigner, _, _ := generateTestKey(t, "")
	var tcpConns atomic.Int32
	var localeProbes atomic.Int32

	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			tcpConns.Add(1)
			go func(c net.Conn) {
				cfg := &ssh.ServerConfig{
					PasswordCallback: func(cm ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
						if cm.User() == "dev" && string(p) == "pw" {
							return nil, nil
						}
						return nil, errors.New("denied")
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					_ = c.Close()
					return
				}
				defer sc.Close()
				go func() {
					for r := range reqs {
						if r.WantReply {
							_ = r.Reply(true, nil)
						}
					}
				}()
				for newCh := range chans {
					ch, creqs, err := newCh.Accept()
					if err != nil {
						continue
					}
					go func(channel ssh.Channel, rc <-chan *ssh.Request) {
						for r := range rc {
							switch r.Type {
							case "pty-req", "env":
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
							case "shell":
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
								go func() {
									_, _ = io.WriteString(channel, "READY\n")
									_ = channel.Close()
								}()
							case "exec":
								var ep struct{ Command string }
								_ = ssh.Unmarshal(r.Payload, &ep)
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
								go func(cmdStr string) {
									defer channel.Close()
									if strings.Contains(cmdStr, "---AVAIL---") {
										localeProbes.Add(1)
										_, _ = io.WriteString(channel, "CUR_LANG=C\nCUR_CTYPE=C\n---AVAIL---\nC.UTF-8\nen_US.UTF-8\n")
									} else {
										_, _ = io.WriteString(channel, "/srv/deployments/api\n")
									}
									var st [4]byte
									_, _ = channel.SendRequest("exit-status", false, st[:])
								}(ep.Command)
							default:
								if r.WantReply {
									_ = r.Reply(false, nil)
								}
							}
						}
					}(ch, creqs)
				}
			}(raw)
		}
	}()

	sHost, sPortStr, _ := net.SplitHostPort(ln.Addr().String())
	var sPort int
	for i := 0; i < len(sPortStr); i++ {
		sPort = sPort*10 + int(sPortStr[i]-'0')
	}

	opts := DialOptions{
		DirectDial: vnet.Dial,
		CustomHostKeyCallback: func(_ context.Context, _ bool, _ string, _ int, _ string, _ net.Addr, _ ssh.PublicKey, _ *PromptBroker, _ string) error {
			return nil
		},
	}

	pool := NewPool()
	defer pool.Close()

	baseReq := ConnectionRequest{
		ServerID:   "srv-lanes",
		Host:       sHost,
		Port:       sPort,
		Username:   "dev",
		AuthMethod: "password",
		Password:   "pw",
	}

	pcInteractive, err := pool.Acquire(context.Background(), baseReq, opts)
	if err != nil {
		t.Fatalf("Acquire interactive failed: %v", err)
	}
	defer pcInteractive.Release()

	bulkReq := baseReq
	bulkReq.PoolLane = PoolLaneBulk
	pcBulk, err := pool.Acquire(context.Background(), bulkReq, opts)
	if err != nil {
		t.Fatalf("Acquire bulk failed: %v", err)
	}
	defer pcBulk.Release()

	if pcInteractive.Client() == pcBulk.Client() || tcpConns.Load() != 2 {
		t.Fatalf("expected dedicated TCP/SSH transport for bulk lane (tcpConns=%d)", tcpConns.Load())
	}

	// ActiveClient must prefer interactive lane over bulk lane
	active, ok := pool.ActiveClient("srv-lanes")
	if !ok {
		t.Fatal("expected ActiveClient")
	}
	if active.Lane() != PoolLaneInteractive {
		t.Fatalf("expected ActiveClient to prefer interactive lane, got %q", active.Lane())
	}
	active.Release()

	// NegotiateUTF8Locale must cache on poolEntry across multiple interactive sessions
	p1 := NegotiateUTF8Locale(context.Background(), pcInteractive, "")
	p2 := NegotiateUTF8Locale(context.Background(), pcInteractive, "")
	if p1.Lang != "en_US.UTF-8" || p2.Lang != "en_US.UTF-8" || localeProbes.Load() != 1 {
		t.Fatalf("expected 1 cached locale probe, got probes=%d plan=%+v", localeProbes.Load(), p1)
	}

	// Out-of-band CWD probe
	cwd, err := ProbeInteractiveCWD(context.Background(), pool, "srv-lanes")
	if err != nil || cwd != "/srv/deployments/api" {
		t.Fatalf("unexpected ProbeInteractiveCWD result: cwd=%q err=%v", cwd, err)
	}
}
