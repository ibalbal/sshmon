package sshcore

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/md5"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func generateLegacyEncryptedRSAPEM(t *testing.T, passphrase string) (ssh.PublicKey, string) {
	t.Helper()
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	pub, err := ssh.NewPublicKey(&priv.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	der := x509.MarshalPKCS1PrivateKey(priv)
	iv := make([]byte, aes.BlockSize)
	if _, err := rand.Read(iv); err != nil {
		t.Fatal(err)
	}
	// OpenSSL EVP_BytesToKey (MD5) for AES-128-CBC legacy PEM encryption.
	h := md5.New()
	_, _ = h.Write([]byte(passphrase))
	_, _ = h.Write(iv[:8])
	key := h.Sum(nil)
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	padLen := aes.BlockSize - (len(der) % aes.BlockSize)
	padded := make([]byte, len(der)+padLen)
	copy(padded, der)
	for i := len(der); i < len(padded); i++ {
		padded[i] = byte(padLen)
	}
	encrypted := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(encrypted, padded)
	pemBytes := pem.EncodeToMemory(&pem.Block{
		Type: "RSA PRIVATE KEY",
		Headers: map[string]string{
			"Proc-Type": "4,ENCRYPTED",
			"DEK-Info":  "AES-128-CBC," + strings.ToUpper(hex.EncodeToString(iv)),
		},
		Bytes: encrypted,
	})
	return pub, string(pemBytes)
}

func startCustomAuthServer(t *testing.T, vnet *memNet, cfg *ssh.ServerConfig) (host string, port int, authOK *atomic.Int32) {
	t.Helper()
	hostSigner, _, _ := generateTestKey(t, "")
	cfg.AddHostKey(hostSigner)
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	authOK = &atomic.Int32{}
	go func() {
		for {
			raw, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sc, chans, reqs, serr := ssh.NewServerConn(c, cfg)
				if serr != nil {
					return
				}
				authOK.Add(1)
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for ch := range chans {
					_ = ch.Reject(ssh.UnknownChannelType, "none")
				}
			}(raw)
		}
	}()
	h, portStr, _ := net.SplitHostPort(ln.Addr().String())
	p := 0
	for i := 0; i < len(portStr); i++ {
		p = p*10 + int(portStr[i]-'0')
	}
	return h, p, authOK
}

// Item 1a [P0/R1]: Forged/bad external signature MUST fail with ErrAuthFailed
// and NEVER fall through to a configured valid password.
func TestP209C1R1ExternalBadSigAbortsNoPasswordFallback(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	vnet := newMemNet()
	_, extPub, _ := generateTestKey(t, "")
	var pwAttempts atomic.Int32
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if string(key.Marshal()) == string(extPub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("wrong key")
		},
		PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			pwAttempts.Add(1)
			if string(pass) == "valid-fallback-pw" {
				return nil, nil
			}
			return nil, errors.New("wrong pw")
		},
	}
	host, port, authOK := startCustomAuthServer(t, vnet, cfg)

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptExternalSign {
			var forged [64]byte
			forged[0] = 0x55
			return PromptResponse{
				PromptID: item.PromptID,
				Accepted: true,
				Secret:   base64.StdEncoding.EncodeToString(forged[:]),
			}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()

	req := ConnectionRequest{
		ServerID:   "srv-c1-r1-badsig",
		Host:       host,
		Port:       port,
		Username:   "ops",
		AuthMethod: "automatic",
		ExternalKeys: []ExternalKeySpec{{
			KeyRef:    "se://forged-key",
			PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(extPub))),
		}},
	}
	pc, err := pool.Authenticate(context.Background(), req, fixtureCredentials(DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: "sess-c1-r1-badsig",
	}, fixturePassword("valid-fallback-pw")))
	if pc != nil {
		pc.Release()
	}
	if !errors.Is(err, ErrAuthFailed) {
		t.Fatalf("forged external signature with valid password fallback: err=%v, want ErrAuthFailed (pwAttempts=%d authOK=%d)", err, pwAttempts.Load(), authOK.Load())
	}
	if pwAttempts.Load() != 0 || authOK.Load() != 0 {
		t.Fatalf("forged external signature fell through to fallback auth: pwAttempts=%d authOK=%d, want (0, 0)", pwAttempts.Load(), authOK.Load())
	}
}

// Item 1b [P0/R1]: Cancelling password prompt MUST abort the whole attempt even
// when the server offers a 0-question keyboard-interactive auth method.
func TestP209C1R1PasswordCancelAbortsZeroQuestionKbdInt(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	vnet := newMemNet()
	var kbdZeroCalled atomic.Int32
	cfg := &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, _ []byte) (*ssh.Permissions, error) {
			return nil, errors.New("reject")
		},
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			kbdZeroCalled.Add(1)
			if _, err := client("", "", nil, nil); err != nil {
				return nil, err
			}
			return nil, nil
		},
	}
	host, port, authOK := startCustomAuthServer(t, vnet, cfg)

	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptPassword {
			return PromptResponse{PromptID: item.PromptID, Accepted: false, Reason: "cancelled"}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})

	pool := NewPool()
	defer pool.Close()

	pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID:   "srv-c1-r1-kbd0",
		Host:       host,
		Port:       port,
		Username:   "ops",
		AuthMethod: "password",
	}, DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: acceptAnyHostKey,
		Broker:          broker,
		PromptSessionID: "sess-c1-r1-kbd0",
	})
	if pc != nil {
		pc.Release()
	}
	if !errors.Is(err, ErrPromptCancelled) {
		t.Fatalf("password cancel with 0-question kbdint: err=%v, want ErrPromptCancelled (authOK=%d kbd0=%d)", err, authOK.Load(), kbdZeroCalled.Load())
	}
	if authOK.Load() != 0 {
		t.Fatalf("0-question keyboard-interactive succeeded after password cancel: authOK=%d", authOK.Load())
	}
}

// Item 1c & 6b [P0/R1/R9]: agent branch MUST propagate passphrase cancel and
// ErrInvalidRequest (legacy encrypted PEM public key mismatch) instead of swallowing them.
func TestP209C1R1AgentBranchPropagatesCancelAndMismatch(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	vnet := newMemNet()
	cfg := &ssh.ServerConfig{
		// Offer publickey so the lazy agent branch actually needs the inline key.
		PublicKeyCallback: func(ssh.ConnMetadata, ssh.PublicKey) (*ssh.Permissions, error) { return nil, errors.New("reject") },
		PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if string(pass) == "fallback-pw" {
				return nil, nil
			}
			return nil, errors.New("reject")
		},
	}
	host, port, authOK := startCustomAuthServer(t, vnet, cfg)

	t.Run("passphrase_cancel_not_swallowed", func(t *testing.T) {
		_, _, encPEM := generateTestKey(t, "enc-pp")
		broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
			if item.Kind == PromptPassphrase {
				return PromptResponse{PromptID: item.PromptID, Accepted: false, Reason: "cancelled"}, nil
			}
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "fallback-pw"}, nil
		})
		pool := NewPool()
		defer pool.Close()

		pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
			ServerID:                "srv-c1-agent-cancel",
			Host:                    host,
			Port:                    port,
			Username:                "ops",
			AuthMethod:              "agent",
			RequireInlinePrivateKey: true,
		}, fixtureCredentials(DialOptions{
			Transport:       tcpTransport(vnet.Dial),
			HostKeyCallback: acceptAnyHostKey,
			Broker:          broker,
			PromptSessionID: "sess-c1-agent-cancel",
		}, CredentialResult{PrivateKeyPEM: encPEM, Password: "fallback-pw"}))
		if pc != nil {
			pc.Release()
		}
		if !errors.Is(err, ErrPromptCancelled) {
			t.Fatalf("agent branch passphrase cancel: err=%v, want ErrPromptCancelled (authOK=%d)", err, authOK.Load())
		}
	})

	t.Run("legacy_encrypted_pem_mismatch_not_swallowed", func(t *testing.T) {
		_, wrongExpectedPub, _ := generateTestKey(t, "")
		_, legacyPEM := generateLegacyEncryptedRSAPEM(t, "legacy-pp")
		broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
			if item.Kind == PromptPassphrase {
				return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "legacy-pp"}, nil
			}
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Secret: "fallback-pw"}, nil
		})
		pool := NewPool()
		defer pool.Close()

		pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
			ServerID:                "srv-c1-agent-mismatch",
			Host:                    host,
			Port:                    port,
			Username:                "ops",
			AuthMethod:              "agent",
			RequireInlinePrivateKey: true,
			ExpectedPublicKey:       strings.TrimSpace(string(ssh.MarshalAuthorizedKey(wrongExpectedPub))),
		}, fixtureCredentials(DialOptions{
			Transport:       tcpTransport(vnet.Dial),
			HostKeyCallback: acceptAnyHostKey,
			Broker:          broker,
			PromptSessionID: "sess-c1-agent-mismatch",
		}, CredentialResult{PrivateKeyPEM: legacyPEM, Password: "fallback-pw"}))
		if pc != nil {
			pc.Release()
		}
		if !errors.Is(err, ErrInvalidRequest) {
			t.Fatalf("agent branch legacy encrypted PEM mismatch: err=%v, want ErrInvalidRequest", err)
		}
	})
}

func serveHungMockAgentConn(c net.Conn, pub ssh.PublicKey, signStarted chan<- struct{}, release <-chan struct{}) {
	defer c.Close()
	pubBlob := pub.Marshal()
	for {
		var lenBuf [4]byte
		if _, err := io.ReadFull(c, lenBuf[:]); err != nil {
			return
		}
		n := binary.BigEndian.Uint32(lenBuf[:])
		if n == 0 || n > 1<<20 {
			return
		}
		msg := make([]byte, n)
		if _, err := io.ReadFull(c, msg); err != nil {
			return
		}
		switch msg[0] {
		case 11: // SSH_AGENTC_REQUEST_IDENTITIES
			// SSH_AGENT_IDENTITIES_ANSWER (12): uint32(1) || string(pubBlob) || string("hung")
			body := make([]byte, 0, 1+4+4+len(pubBlob)+4+4)
			body = append(body, 12, 0, 0, 0, 1)
			body = binary.BigEndian.AppendUint32(body, uint32(len(pubBlob)))
			body = append(body, pubBlob...)
			body = binary.BigEndian.AppendUint32(body, 4)
			body = append(body, "hung"...)
			var hdr [4]byte
			binary.BigEndian.PutUint32(hdr[:], uint32(len(body)))
			if _, err := c.Write(append(hdr[:], body...)); err != nil {
				return
			}
		case 13: // SSH_AGENTC_SIGN_REQUEST -> hang until release!
			select {
			case signStarted <- struct{}{}:
			default:
			}
			<-release
			return
		default:
			// SSH_AGENT_FAILURE (5)
			_, _ = c.Write([]byte{0, 0, 0, 1, 5})
		}
	}
}

// Item 5 [P1]: Cancelling handshake while Unix ssh-agent hangs during SIGN MUST
// return promptly, close agent conn, revoke auth state, and not block unboundedly.
func TestP209C1Item5HungAgentCancelReturnsPromptly(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	_, pub, _ := generateTestKey(t, "")
	sockPath := filepath.Join("/tmp", fmt.Sprintf("p209-c1-hung-%d-%d.sock", os.Getpid(), time.Now().UnixNano()))
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix agent socket: %v", err)
	}
	release := make(chan struct{})
	t.Cleanup(func() {
		close(release)
		_ = ln.Close()
		_ = os.Remove(sockPath)
	})
	signStarted := make(chan struct{}, 2)
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go serveHungMockAgentConn(c, pub, signStarted, release)
		}
	}()
	// If the test sandbox blocks AF_UNIX connect, bridge via in-process net.Pipe
	// (which still exercises agent.NewClient, SetDeadline, and Close unblocking).
	if probe, derr := net.DialTimeout("unix", sockPath, 200*time.Millisecond); derr == nil {
		_ = probe.Close()
	} else {
		prevDial := agentDialUnix
		agentDialUnix = func(sock string) (net.Conn, error) {
			if ExpandPath(sock) != sockPath {
				return nil, fmt.Errorf("unexpected agent socket %s", sock)
			}
			c1, c2 := net.Pipe()
			go serveHungMockAgentConn(c2, pub, signStarted, release)
			return c1, nil
		}
		t.Cleanup(func() { agentDialUnix = prevDial })
	}

	vnet := newMemNet()
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if string(key.Marshal()) == string(pub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("wrong key")
		},
	}
	host, port, _ := startCustomAuthServer(t, vnet, cfg)

	pool := NewPool()
	defer pool.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() {
		pc, aerr := pool.Authenticate(ctx, ConnectionRequest{
			ServerID:      "srv-c1-hung-agent",
			Host:          host,
			Port:          port,
			Username:      "ops",
			AuthMethod:    "agent",
			IdentityAgent: sockPath,
		}, DialOptions{
			Transport:       tcpTransport(vnet.Dial),
			HostKeyCallback: acceptAnyHostKey,
		})
		if pc != nil {
			pc.Release()
		}
		done <- aerr
	}()

	select {
	case <-signStarted:
	case aerr := <-done:
		t.Fatalf("Acquire returned early before hung agent Sign: %v", aerr)
	case <-time.After(3 * time.Second):
		t.Fatal("hung agent never received Sign request")
	}

	cancelAt := time.Now()
	cancel()

	select {
	case aerr := <-done:
		if aerr == nil {
			t.Fatal("expected cancelled error from hung agent handshake")
		}
		if elapsed := time.Since(cancelAt); elapsed > time.Second {
			t.Fatalf("cancel on hung agent took %v, want < 1s", elapsed)
		}
	case <-time.After(1500 * time.Millisecond):
		t.Fatal("Acquire blocked unboundedly on cancel while Unix ssh-agent hung in Sign")
	}
}
