package connsvc

import (
	"bufio"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/md5"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

func generateLegacyRSAPEMForConnsvc(t *testing.T, passphrase string) (ssh.PublicKey, string) {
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
	h := md5.New()
	_, _ = h.Write([]byte(passphrase))
	_, _ = h.Write(iv[:8])
	block, err := aes.NewCipher(h.Sum(nil))
	if err != nil {
		t.Fatal(err)
	}
	padLen := aes.BlockSize - (len(der) % aes.BlockSize)
	padded := make([]byte, len(der)+padLen)
	copy(padded, der)
	for i := len(der); i < len(padded); i++ {
		padded[i] = byte(padLen)
	}
	enc := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(enc, padded)
	raw := pem.EncodeToMemory(&pem.Block{
		Type: "RSA PRIVATE KEY",
		Headers: map[string]string{
			"Proc-Type": "4,ENCRYPTED",
			"DEK-Info":  "AES-128-CBC," + strings.ToUpper(hex.EncodeToString(iv)),
		},
		Bytes: enc,
	})
	return pub, string(raw)
}

// Item 1 [P0/R1]: Cancelling password prompt on a PTY stream against a server that
// also offers 0-question keyboard-interactive MUST terminate with cancelled and start 0 shells.
func TestP209C1R1PasswordCancelZeroShellOnZeroQuestionKbdIntPTY(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	hostSigner, _, _ := generateP209Key(t, "c1-kbd0-host", "")
	var shellsStarted atomic.Int32
	cfg := &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, _ []byte) (*ssh.Permissions, error) {
			return nil, errors.New("reject")
		},
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			if _, err := client("", "", nil, nil); err != nil {
				return nil, err
			}
			return nil, nil
		},
	}
	cfg.AddHostKey(hostSigner)
	ln := mem.Listen("198.51.100.210:22")
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sc, chans, reqs, err := ssh.NewServerConn(c, cfg)
				if err != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for newCh := range chans {
					if newCh.ChannelType() != "session" {
						_ = newCh.Reject(ssh.UnknownChannelType, "no")
						continue
					}
					ch, chReqs, err := newCh.Accept()
					if err != nil {
						continue
					}
					go func() {
						defer ch.Close()
						for r := range chReqs {
							if r.Type == "shell" {
								shellsStarted.Add(1)
							}
							if r.WantReply {
								_ = r.Reply(true, nil)
							}
						}
					}()
				}
			}(raw)
		}
	}()

	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	_ = s.trust.Accept("198.51.100.210", 22, hostSigner.PublicKey(), true)
	installPullProvider(t, s, nil, func(p conn.Prompt) conn.PromptRespondRequest {
		return conn.PromptRespondRequest{Reason: conn.PromptReasonCancelled}
	})
	target := conn.ConnectionTarget{ServerID: "srv-c1-pty-kbd0", Host: "198.51.100.210", Port: 22, Username: "ops", AuthMethod: "password"}
	issued := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)

	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	if shellsStarted.Load() != 0 {
		t.Fatalf("P0 VIOLATION: started %d remote shell(s) after password cancel", shellsStarted.Load())
	}
}

// Item 3 [P0/Point 3]: Single Auth Per Host across monitor->forwards/sync (with sessionId)
// and quick-connect PTY->SFTP ticket (without credentials), plus B1 cross-identity isolation.
func TestP209C1Point3SingleAuthPerHost(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	caSigner, caPub, _ := generateP209Key(t, "c1-p3-ca", "")
	_, keyPub, keyPEM := generateP209Key(t, "c1-p3-inline", "")
	certPEM := signP209UserCert(t, caSigner, keyPub, "ops", "c1-p3-cert")

	srvPass := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.221:22", user: "ops", passwords: []string{"pw-mon-1", "pw-mon-2"}, mem: mem})
	srvKey := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.222:22", user: "ops", allowedCA: caPub, allowedPubs: []ssh.PublicKey{keyPub}, mem: mem})

	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	s.forwards.LocalListen = func(_, addr string) (net.Listener, error) { return mem.Listen(addr), nil }
	_ = s.trust.Accept("198.51.100.221", 22, srvPass.hostKey, true)
	_ = s.trust.Accept("198.51.100.222", 22, srvKey.hostKey, true)
	interactiveFalse := false

	syncRules := func(t *testing.T, req conn.ForwardsSyncRequest) *httptest.ResponseRecorder {
		t.Helper()
		return requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
	}

	t.Run("monitor_password_to_forwards_sync", func(t *testing.T) {
		target := conn.ConnectionTarget{ServerID: "srv-mon-pw", Host: "198.51.100.221", Port: 22, Username: "ops", AuthMethod: "password"}
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: "pw-mon-1"}})
		monTk := issuePullTicket(t, s, conn.TicketRequest{
			Kind:   conn.StreamKindMonitor,
			Target: target,

			Monitor:     &conn.MonitorTicketOptions{BasicScript: "monitor basic"},
			Interactive: &interactiveFalse,
		})
		monWire := openP209Stream(t, s, conn.StreamKindMonitor, monTk.Ticket)
		defer monWire.Close()
		monLines := bufio.NewReader(monWire)
		_ = readMonitorTestLine(t, monLines)
		authsBefore := srvPass.authSuccesses.Load()

		rules := []sshcore.PortForwardRule{{
			ID: "r-mon-pw", Enabled: true, Kind: sshcore.ForwardKindLocal,
			BindHost: "127.0.0.1", BindPort: 22221, TargetHost: "127.0.0.1", TargetPort: 80,
		}}
		_ = monTk
		res := syncRules(t, conn.ForwardsSyncRequest{
			ServerID: "srv-mon-pw", Target: &target, Rules: rules, Interactive: &interactiveFalse,
		})
		if res.Code != http.StatusOK {
			t.Fatalf("forwards/sync using monitor transport failed: HTTP %d %s", res.Code, res.Body)
		}
		resp := decodeHTTPContract[conn.ForwardsSyncResponse](t, res.Body.Bytes())
		if !resp.OK || len(resp.Statuses) != 1 || resp.Statuses[0].State != sshcore.ForwardStateActive {
			t.Fatalf("forwards/sync status = %+v", resp)
		}
		if srvPass.authSuccesses.Load() != authsBefore {
			t.Fatalf("forwards/sync re-authenticated: auths %d -> %d", authsBefore, srvPass.authSuccesses.Load())
		}
	})

	t.Run("monitor_inline_key_cert_to_forwards_sync", func(t *testing.T) {
		target := conn.ConnectionTarget{
			ServerID: "srv-mon-key", Host: "198.51.100.222", Port: 22, Username: "ops", AuthMethod: "privateKey",
			InlineIdentity: &conn.InlineIdentity{
				Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
				PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(keyPub))), HasCertificate: true,
				CertificateFingerprint: p209CertificateFingerprint(t, certPEM),
			},
		}
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{
			PrivateKeyPEM: keyPEM, CertificatePEM: certPEM,
		}})
		monTk := issuePullTicket(t, s, conn.TicketRequest{
			Kind:   conn.StreamKindMonitor,
			Target: target,

			Monitor:     &conn.MonitorTicketOptions{BasicScript: "monitor basic"},
			Interactive: &interactiveFalse,
		})
		monWire := openP209Stream(t, s, conn.StreamKindMonitor, monTk.Ticket)
		defer monWire.Close()
		monLines := bufio.NewReader(monWire)
		_ = readMonitorTestLine(t, monLines)
		authsBefore := srvKey.authSuccesses.Load()

		rules := []sshcore.PortForwardRule{{
			ID: "r-mon-key", Enabled: true, Kind: sshcore.ForwardKindLocal,
			BindHost: "127.0.0.1", BindPort: 22222, TargetHost: "127.0.0.1", TargetPort: 80,
		}}
		_ = monTk
		res := syncRules(t, conn.ForwardsSyncRequest{
			ServerID: "srv-mon-key", Target: &target, Rules: rules, Interactive: &interactiveFalse,
		})
		if res.Code != http.StatusOK {
			t.Fatalf("inline key/cert forwards/sync using shared transport failed: HTTP %d %s", res.Code, res.Body)
		}
		resp := decodeHTTPContract[conn.ForwardsSyncResponse](t, res.Body.Bytes())
		if !resp.OK || len(resp.Statuses) != 1 || resp.Statuses[0].State != sshcore.ForwardStateActive {
			t.Fatalf("inline forwards/sync status = %+v", resp)
		}
		if srvKey.authSuccesses.Load() != authsBefore {
			t.Fatalf("inline forwards/sync re-authenticated: auths %d -> %d", authsBefore, srvKey.authSuccesses.Load())
		}
	})

	t.Run("quick_connect_pty_inline_key_to_sftp_ticket", func(t *testing.T) {
		target := conn.ConnectionTarget{
			ServerID: "qc-ephemeral-1", Host: "198.51.100.222", Port: 22, Username: "ops", AuthMethod: "privateKey",
			InlineIdentity: &conn.InlineIdentity{
				Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
				PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(keyPub))),
			},
		}
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: keyPEM}})
		ptyTk := issuePullTicket(t, s, conn.TicketRequest{
			Kind:   conn.StreamKindPTY,
			Target: target,

			Interactive: &interactiveFalse,
		})
		ptyWire := openP209Stream(t, s, conn.StreamKindPTY, ptyTk.Ticket)
		_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, ptyWire)
		checkP209PTYRoute(t, ptyWire)
		checkPTYOutputGen(t, ptyWire, 1, 0)
		_ = readStreamFrame(t, ptyWire, proto.PTYFrameData)
		defer func() {
			_ = frame.NewWriter(ptyWire).WriteCloseRequest("req-qc-close")
			readPTYError(t, ptyWire, conn.ErrCodeInternal)
		}()

		authsBefore := srvKey.authSuccesses.Load()
		sftpTk := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindSFTP, Target: target, Interactive: &interactiveFalse,
		})
		sftpWire := openP209Stream(t, s, conn.StreamKindSFTP, sftpTk.Ticket)
		defer sftpWire.Close()
		client, err := sftp.NewClientPipe(sftpWire, sftpWire)
		if err != nil {
			t.Fatalf("sftp over adopted quick-connect transport: %v", err)
		}
		defer client.Close()
		if _, err := client.Getwd(); err != nil {
			t.Fatalf("sftp getwd: %v", err)
		}
		if srvKey.authSuccesses.Load() != authsBefore {
			t.Fatalf("quick-connect SFTP re-authenticated: auths %d -> %d", authsBefore, srvKey.authSuccesses.Load())
		}

		// A different record ID on the same endpoint must authenticate independently.
		otherTarget := target
		otherTarget.ServerID = "qc-ephemeral-other"
		other := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: otherTarget, Interactive: &interactiveFalse})
		otherWire := openP209Stream(t, s, conn.StreamKindSFTP, other.Ticket)
		defer otherWire.Close()
		another, err := sftp.NewClientPipe(otherWire, otherWire)
		if err != nil {
			t.Fatal(err)
		}
		defer another.Close()
		if srvKey.authSuccesses.Load() != authsBefore+1 {
			t.Fatal("distinct record reused original transport")
		}
	})

	t.Run("different_revisions_same_record_authenticate_separately", func(t *testing.T) {
		target := conn.ConnectionTarget{ServerID: "srv-ambig", Host: "198.51.100.221", Port: 22, Username: "ops", AuthMethod: "password"}
		before := srvPass.authSuccesses.Load()
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: "pw-mon-1"}})
		tk1 := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindMonitor, Target: target,

			Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"}, Interactive: &interactiveFalse,
		})
		w1 := openP209Stream(t, s, conn.StreamKindMonitor, tk1.Ticket)
		defer w1.Close()
		r1 := bufio.NewReader(w1)
		_ = readMonitorTestLine(t, r1)

		target.CredentialRevision = testHopRevision("edited")
		installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: "pw-mon-2"}})
		tk2 := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindMonitor, Target: target,

			Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"}, Interactive: &interactiveFalse,
		})
		w2 := openP209Stream(t, s, conn.StreamKindMonitor, tk2.Ticket)
		defer w2.Close()
		r2 := bufio.NewReader(w2)
		_ = readMonitorTestLine(t, r2)

		if srvPass.authSuccesses.Load() != before+2 {
			t.Fatal("changed credential revision reused the previous transport")
		}
	})
}

// Item 6b [P1/R9]: OpenSSH askpass handler MUST verify that a supplied passphrase
// decrypts the staged legacy encrypted PEM to declared inlineIdentity.publicKey.
func TestP209C1R9OpenSSHAskpassRejectsMismatchedLegacyEncryptedPEM(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	_, declaredPub, _ := generateP209Key(t, "declared-key", "")
	_, wrongLegacyPEM := generateLegacyRSAPEMForConnsvc(t, "legacy-pass-1")

	dir := t.TempDir()
	fakeSSH := filepath.Join(dir, "fake-ssh.sh")
	if err := os.WriteFile(fakeSSH, []byte("#!/bin/sh\necho \"TOKEN=${AIRTTY_HELPER_TOKEN}\"\ncat >/dev/null\nexit 0\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	s := newHTTPContractService(t, Hooks{
		StateDir:      dir,
		Caps:          conn.PlatformCaps{OpenSSH: true},
		SSHConfig:     fakeOpenSSHResolver{exe: fakeSSH},
		Executable:    "/bin/sh",
		ControlSocket: filepath.Join(dir, "ctrl.sock"),
		PTYHost:       ptyhost.NewHost(),
	})

	target := conn.ConnectionTarget{
		ServerID: "srv-c1-r9-openssh", Host: "198.51.100.230", Port: 22, Username: "ops", AuthMethod: "privateKey",
		InlineIdentity: &conn.InlineIdentity{
			Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
			PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(declaredPub))),
		},
	}
	ctx, cancel := context.WithCancel(s.ctx)
	defer cancel()
	entry := &session{
		id: "sess-c1-r9-openssh", kind: conn.StreamKindExec, target: target,
		plan:        conn.RoutePlan{Target: target, Candidates: []conn.RouteStep{{Kind: proto.RouteDirect, Engine: proto.EngineOpenSSH}}},
		interactive: true, ctx: ctx, cancel: cancel,
	}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: wrongLegacyPEM}}, func(p conn.Prompt) conn.PromptRespondRequest {
		return conn.PromptRespondRequest{Accepted: true, Secret: "legacy-pass-1"}
	})
	attachOpenSSHBusiness(t, s, entry)
	s.mu.Lock()
	s.sessions[entry.id] = entry
	s.mu.Unlock()
	defer s.closeSession(entry.id)

	// Launch with legacy encrypted PEM and NO initial passphrase (deferred verification).
	proc, err := s.launchOpenSSH(ctx, entry, "", openssh.Script, "")
	if err != nil {
		t.Fatalf("launchOpenSSH: %v", err)
	}
	defer proc.Close()

	line, err := bufio.NewReader(proc.Stdout()).ReadString('\n')
	if err != nil || !strings.HasPrefix(line, "TOKEN=") {
		t.Fatalf("read helper token: %q err=%v", line, err)
	}
	token := strings.TrimSpace(strings.TrimPrefix(line, "TOKEN="))

	askReq := httptest.NewRequest(http.MethodPost, openssh.InternalAskpassPath, strings.NewReader(`{"prompt":"Enter passphrase for key 'target.key': "}`))
	askReq.Header.Set(openssh.HelperTokenHeader, token)
	askReq.Header.Set("Content-Type", "application/json")
	askRec := httptest.NewRecorder()
	s.Handler().ServeHTTP(askRec, askReq)

	if askRec.Code == http.StatusOK {
		t.Fatalf("R9 VIOLATION: OpenSSH askpass returned HTTP 200 passphrase for mismatched legacy encrypted PEM")
	}
	apiErr := decodeHTTPContract[conn.APIError](t, askRec.Body.Bytes())
	if apiErr.Code != conn.ErrCodeInvalidRequest {
		t.Fatalf("askpass error code = %s, want invalidRequest", apiErr.Code)
	}
	_ = proc.Stdin().Close()
	_, _ = proc.Wait()
}

func p209CertificateFingerprint(t *testing.T, certLine string) string {
	t.Helper()
	pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(certLine))
	if err != nil {
		t.Fatalf("parse certificate: %v", err)
	}
	return ssh.FingerprintSHA256(pub)
}
