package connsvc

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"

	"testing"
	"testing/synctest"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestP209R1ExternalSignSSEImmutableAndZeroCertBytes(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	caSigner, caPub, _ := generateP209Key(t, "r1-ca", "")
	extSigner, extPub, _ := generateP209Key(t, "r1-ext-key", "")
	const certIDCanary = "R1_EXTCERT_SSE_CANARY_9911"
	extCertLine := signP209UserCert(t, caSigner, extPub, "ops", certIDCanary)
	certPub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(extCertLine))
	if err != nil {
		t.Fatal(err)
	}
	certWireBlob := certPub.Marshal()

	srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.113:22", user: "ops", allowedCA: caPub, mem: mem})
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, derr := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, derr
		},
	})
	_ = s.trust.Accept("198.51.100.113", 22, srv.hostKey, true)

	sub := p209PrivatePrompts(t, s, "se-r1", extCertLine)

	extTarget := conn.ConnectionTarget{
		ServerID: "srv-r1-ext", Host: "198.51.100.113", Port: 22, Username: "ops", AuthMethod: "privateKey",
		ExternalKeys: []conn.ExternalKey{{KeyRef: "se-r1", PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(extPub))), CertificateFingerprint: p209CertificateFingerprint(t, extCertLine)}},
	}
	extSid := "r1-ext-sse-session"
	body := marshalHTTPFixture(t, conn.TestRequest{
		Target:    extTarget,
		SessionID: extSid,
	})

	doneCh := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		doneCh <- requestHTTP(t, s, http.MethodPost, "test", body)
	}()

	var frozenPromptBytes []byte
	var sharedEventSlice []byte
	for {
		ev := waitP209Event(t, sub)
		if ev.kind != conn.SSEEventPrompt {
			continue
		}
		sharedEventSlice = ev.data
		frozenPromptBytes = append([]byte(nil), ev.data...)
		var raw map[string]json.RawMessage
		if err := json.Unmarshal(frozenPromptBytes, &raw); err != nil {
			t.Fatalf("invalid prompt JSON: %v", err)
		}
		var promptID string
		_ = json.Unmarshal(raw["promptId"], &promptID)
		// Respond with cancel so test terminates cleanly either way.
		_ = requestHTTP(t, s, http.MethodPost, "prompts/"+promptID, marshalHTTPFixture(t, conn.PromptRespondRequest{
			Accepted: false,
			Reason:   conn.PromptReasonCancelled,
		}))
		break
	}
	<-doneCh
	_ = extSigner

	// 1. Check live SSE event bytes for ANY cert wire bytes (including inside base64-decoded JSON string fields!).
	var decoded map[string]any
	if err := json.Unmarshal(frozenPromptBytes, &decoded); err != nil {
		t.Fatalf("unmarshal frozen SSE prompt: %v", err)
	}
	if _, hasPromptText := decoded["promptText"]; hasPromptText {
		t.Fatalf("S1 VIOLATION: externalSign SSE event contains promptText field")
	}
	if _, hasSignReq := decoded["signRequest"]; !hasSignReq {
		t.Fatalf("S1 VIOLATION: externalSign SSE event missing structured signRequest")
	}
	var checkB64 func(v any, path string)
	checkB64 = func(v any, path string) {
		switch node := v.(type) {
		case map[string]any:
			for k, val := range node {
				checkB64(val, path+"."+k)
			}
		case []any:
			for i, val := range node {
				checkB64(val, fmt.Sprintf("%s[%d]", path, i))
			}
		case string:
			if strings.Contains(node, certIDCanary) {
				t.Fatalf("S1 VIOLATION: cert canary leaked in SSE %s", path)
			}
			for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding} {
				if raw, derr := enc.DecodeString(node); derr == nil && len(raw) > 0 {
					if bytes.Contains(raw, []byte(certIDCanary)) || bytes.Contains(raw, certWireBlob[:24]) {
						t.Fatalf("S1 VIOLATION: base64-decoded SSE %s contains raw certificate bytes", path)
					}
				}
			}
		}
	}
	checkB64(decoded, "$")

	// 2. Shared event slice MUST remain immutable after promptClosed (no clear(h.replay[idx].data)).
	if !bytes.Equal(sharedEventSlice, frozenPromptBytes) {
		t.Fatalf("S1 VIOLATION: published serviceEvent.data was mutated in place after promptClosed")
	}
}

type failingResponseWriter struct {
	header http.Header
	status int
}

func (w *failingResponseWriter) Header() http.Header {
	if w.header == nil {
		w.header = make(http.Header)
	}
	return w.header
}
func (w *failingResponseWriter) WriteHeader(code int) { w.status = code }
func (w *failingResponseWriter) Write([]byte) (int, error) {
	return 0, errors.New("simulated client disconnect during ticket response write")
}

func TestP209R1S7TicketResponseWriteFailureRevokesTicket(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	target := conn.ConnectionTarget{ServerID: "write-failure", Host: "198.51.100.1", Port: 22, Username: "ops", AuthMethod: "password", CredentialRevision: testTargetRevision}
	body := marshalHTTPFixture(t, conn.TicketRequest{
		Kind:      conn.StreamKindExec,
		Target:    target,
		RequestID: "write-fail",
		Exec:      &conn.ExecTicketOptions{Command: "id"},
	})
	req := httptest.NewRequest(http.MethodPost, "/v1/conn/ticket", bytes.NewReader(body))
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Content-Type", "application/json")
	fw := &failingResponseWriter{}
	s.Handler().ServeHTTP(fw, req)

	if fw.status != http.StatusOK {
		t.Fatalf("ticket failed before response write: %d", fw.status)
	}
	s.mu.Lock()
	sessCount := len(s.sessions)
	ticketCount := len(s.tickets)
	s.mu.Unlock()
	if sessCount != 0 || ticketCount != 0 {
		t.Fatalf("S7 VIOLATION: ticket response write failure leaked sessions=%d tickets=%d", sessCount, ticketCount)
	}
}

func TestP209R1S7DeployKeyClearsSecretsAtAuthBoundary(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	_, hostPriv, _ := generateP209Key(t, "host", "")
	_ = hostPriv
	hostSigner, _, _ := generateP209Key(t, "host", "")
	_, deployPub, _ := generateP209Key(t, "deploy", "")
	deployPubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(deployPub)))

	execEntered := make(chan struct{})
	releaseExec := make(chan struct{})
	ln := mem.Listen("198.51.100.144:22")
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				cfg := &ssh.ServerConfig{
					PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
						if string(pass) == "DEPLOY_AUTH_SECRET_7788" {
							return nil, nil
						}
						return nil, errors.New("denied")
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, err := ssh.NewServerConn(c, cfg)
				if err != nil {
					return
				}
				defer sc.Close()
				go ssh.DiscardRequests(reqs)
				for newCh := range chans {
					ch, creqs, err := newCh.Accept()
					if err != nil {
						continue
					}
					go func(ch ssh.Channel, rc <-chan *ssh.Request) {
						defer ch.Close()
						for r := range rc {
							if r.Type == "exec" {
								if r.WantReply {
									_ = r.Reply(true, nil)
								}
								_, _ = io.Copy(io.Discard, ch)
								close(execEntered)
								<-releaseExec
								_, _ = io.WriteString(ch, "DEPLOYED\n")
								_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
								return
							}
							if r.WantReply {
								_ = r.Reply(false, nil)
							}
						}
					}(ch, creqs)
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
	_ = s.trust.Accept("198.51.100.144", 22, hostSigner.PublicKey(), true)

	creds := &providerFixture{Target: &conn.EndpointCredentials{Password: "DEPLOY_AUTH_SECRET_7788"}}
	target := conn.ConnectionTarget{ServerID: "srv-deploy-s7", Host: "198.51.100.144", Port: 22, Username: "ops", AuthMethod: "password"}

	stop := installPullProvider(t, s, creds)
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		done <- requestHTTP(t, s, http.MethodPost, "deploy-key", marshalHTTPFixture(t, conn.DeployKeyRequest{Target: target, PublicKey: deployPubLine}))
	}()

	select {
	case <-execEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for post-auth deploy script to start")
	}

	// The provider can disconnect while the post-auth script is still running.
	stop()
	hits := scanP209Value("deploy-pool", s.pool, []p209Canary{{label: "deploy", tokens: []string{creds.Target.Password}}})
	close(releaseExec)
	res := <-done
	if len(hits) > 0 || res.Code != http.StatusOK {
		t.Fatalf("post-auth deploy: HTTP %d hits=%v", res.Code, hits)
	}
}

func TestP209R1B2ExternalKeyCertNeverDowngradesToBareKeyOnReconnect(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	caSigner, caPub, _ := generateP209Key(t, "b2-ca", "")
	extSigner, extPub, _ := generateP209Key(t, "b2-ext", "")
	extCertLine := signP209UserCert(t, caSigner, extPub, "ops", "b2-ext-cert")

	// Server accepts BOTH cert AND bare pubkey — so if reconnect downgrades to bare key, it would wrongly succeed!
	srv := startP209SSHServer(t, p209SSHServerSpec{
		addr:        "198.51.100.155:22",
		user:        "ops",
		allowedPubs: []ssh.PublicKey{extPub},
		allowedCA:   caPub,
		mem:         mem,
	})
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	_ = s.trust.Accept("198.51.100.155", 22, srv.hostKey, true)

	extTarget := conn.ConnectionTarget{
		ServerID: "srv-b2-ext", Host: "198.51.100.155", Port: 22, Username: "ops", AuthMethod: "privateKey",
		ExternalKeys: []conn.ExternalKey{{KeyRef: "se-b2", PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(extPub))), CertificateFingerprint: p209CertificateFingerprint(t, extCertLine)}},
	}

	certParsed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(extCertLine))
	if err != nil {
		t.Fatal(err)
	}
	extCertBlob := certParsed.Marshal()

	// Sign externalSign prompts using B.9-2 structured signRequest.
	stop := installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{ExternalKeyCertificates: map[string]string{"se-b2": extCertLine}}}, func(p conn.Prompt) conn.PromptRespondRequest {
		if p.SignRequest != nil {
			challenge, err := sshcore.BuildRFC4252PublicKeySignPayload(*p.SignRequest, extCertBlob)
			if err == nil {
				if sig, err := extSigner.Sign(rand.Reader, challenge); err == nil {
					return conn.PromptRespondRequest{Accepted: true, Secret: base64.StdEncoding.EncodeToString(ssh.Marshal(sig))}
				}
			}
		}
		return conn.PromptRespondRequest{Reason: conn.PromptReasonCancelled}
	})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: extTarget,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"},
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkP209PTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	_ = readStreamFrame(t, wire, proto.PTYFrameData)
	if srv.certAttempts.Load() < 1 {
		t.Fatalf("initial auth did not use external key certificate")
	}

	stop()
	// Because certificate was required on initial auth and is now missing, it MUST NOT downgrade to bare pubkey!
	authBefore := srv.authSuccesses.Load()
	srv.dropAllConns()

	// Wait for either a shellReplaced (BUG: downgraded to bare key!) or PTY error / authRequired.
	_ = wire.SetReadDeadline(time.Now().Add(2 * time.Second))
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			break
		}
		if kind == proto.PTYFrameControl {
			var header struct{ Type string }
			_ = json.Unmarshal(payload, &header)
			if header.Type == conn.PTYControlTypeRoute || header.Type == conn.PTYControlTypeOutputGeneration {
				if srv.authSuccesses.Load() > authBefore {
					t.Fatalf("B2 VIOLATION: external key silently downgraded from certificate to bare public key on reconnect!")
				}
			}
			if header.Type == conn.PTYControlTypeError {
				var perr conn.PTYErrorControlMessage
				_ = json.Unmarshal(payload, &perr)
				if perr.Error.Code != conn.ErrCodeAuthRequired {
					t.Fatalf("B2 reconnect error code = %q, want authRequired", perr.Error.Code)
				}
				return
			}
		}
	}
	if srv.authSuccesses.Load() > authBefore {
		t.Fatalf("B2 VIOLATION: external key silently downgraded from certificate to bare public key on reconnect (auths %d -> %d)!", authBefore, srv.authSuccesses.Load())
	}
}

func TestP209R1B2InlinePrivateKeyReconnectClassifiesAuthRequired(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	synctest.Test(t, testInlinePrivateKeyReconnect)
}

func testInlinePrivateKeyReconnect(t *testing.T) {
	mem := newP209MemNet()
	_, keyPub, keyPEM := generateP209Key(t, "b2-inline", "")
	keyPubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(keyPub)))
	srv := startP209SSHServer(t, p209SSHServerSpec{
		addr:        "198.51.100.156:22",
		user:        "ops",
		allowedPubs: []ssh.PublicKey{keyPub},
		mem:         mem,
	})
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	_ = s.trust.Accept("198.51.100.156", 22, srv.hostKey, true)

	target := conn.ConnectionTarget{
		ServerID: "srv-b2-inline", Host: "198.51.100.156", Port: 22, Username: "ops", AuthMethod: "privateKey",
		InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519, PublicKey: keyPubLine},
	}
	stop := installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: keyPEM}})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: target,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"},
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkP209PTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	_ = readStreamFrame(t, wire, proto.PTYFrameData)

	states, cancel := s.ptyLifecycle.States(issued.SessionID)
	defer cancel()
	expect := func(want conn.SessionState) conn.StateEvent {
		t.Helper()
		got := receivePTY(t, states)
		if got.State != want {
			t.Fatalf("PTY state = %+v, want %v", got, want)
		}
		return got
	}
	expect(conn.SessionStateConnected)
	stop()
	srv.dropAllConns()
	expect(conn.SessionStateReconnecting)
	// Let both the transport watcher and shell observe the disconnect.
	synctest.Wait()
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	expect(conn.SessionStateConnecting)
	// Section 8 reports missing material as a recoverable state, not a terminal frame.
	waiting := expect(conn.SessionStateReconnecting)
	if waiting.Error == nil || waiting.Error.Code != conn.ErrCodeAuthRequired ||
		waiting.Error.Reason != conn.AuthRequiredCredentialsRequired || waiting.RetryInSeconds != 0 {
		t.Fatalf("waiting for inline key: %+v", waiting)
	}
	synctest.Wait()
	if srv.authSuccesses.Load() != 1 || srv.shellsStarted.Load() != 1 {
		t.Fatal("reused inline key while the provider was absent")
	}

	prompts := watchPTYProvider(t, s)
	expect(conn.SessionStateConnecting)
	p := receivePTY(t, prompts)
	if p.Kind != "credential" || len(p.Need) != 1 || p.Need[0] != "privateKey" {
		t.Fatalf("unexpected recovery prompt: %+v", p)
	}
	answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, PrivateKeyPEM: keyPEM})
	expect(conn.SessionStateConnected)
	if c := nextPeerPTYControl[proto.PTYControlPayload](t, wire); c.Type != conn.PTYControlTypeShellReplaced {
		t.Fatalf("unexpected control: %+v", c)
	}
	checkP209PTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("replacement shell greeting = %q", got)
	}
	synctest.Wait()
	if len(prompts) != 0 || srv.authSuccesses.Load() != 2 || srv.shellsStarted.Load() != 2 {
		t.Fatal("expected exactly one private key pull and one replacement shell")
	}
}
