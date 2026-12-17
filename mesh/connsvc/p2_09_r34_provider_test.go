package connsvc

import (
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/sshcore"
)

// Exercise the directed provider over the actual reply handler. Only the inbound
// answer may contain material, including when that same reply is rejected later.
func TestP209R34ProviderHopCanaries(t *testing.T) {
	for _, name := range []string{"accepted", "denied"} {
		t.Run(name, func(t *testing.T) {
			checkP209ProviderCanaries(t, name == "accepted")
		})
	}
}

func checkP209ProviderCanaries(t *testing.T, accepted bool) {
	logBuf := &p209LockedBuffer{}
	prev := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug})))
	t.Cleanup(func() { slog.SetDefault(prev) })

	mem := newP209MemNet()
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	const password = "R34_PASSWORD_CANARY_0f12ba53"
	target := conn.ConnectionTarget{ServerID: "r34-target", Host: "198.51.100.33", Port: 22, Username: "ops", AuthMethod: "password"}
	serverPassword := password
	if !accepted {
		serverPassword = "different"
	}
	final := startP209SSHServer(t, p209SSHServerSpec{addr: target.Host + ":22", user: target.Username, password: serverPassword, mem: mem})
	if err := s.trust.Accept(target.Host, 22, final.hostKey, true); err != nil {
		t.Fatal(err)
	}
	ca, pubCA, _ := generateP209Key(t, "r34-ca", "")
	hops := make([]*p209SSHServer, 0, 2)
	credentials := map[string]conn.EndpointCredentials{target.ServerID: {Password: password}}
	canaries := []p209Canary{{label: "target.password", tokens: []string{password}}}
	for _, spec := range []struct{ id, host string }{{"first", "198.51.100.31"}, {"second", "198.51.100.32"}} {
		id, host := spec.id, spec.host
		_, pub, pem := generateP209Key(t, "r34-key-"+id, "")
		keyID := "R34_CERT_CANARY_59df172a_" + id
		cert := signP209UserCert(t, ca, pub, id, keyID)
		credentials[id] = conn.EndpointCredentials{PrivateKeyPEM: pem, CertificatePEM: cert}
		canaries = append(canaries,
			p209Canary{label: id + ".privateKey", tokens: []string{pemBodyCanaryToken(pem)}},
			p209Canary{label: id + ".certificate", tokens: []string{certBodyCanaryToken(cert)}, rawBytes: certBinaryCanarySlices(t, cert, keyID)})
		hop := startP209SSHServer(t, p209SSHServerSpec{addr: host + ":22", user: id, allowedCA: pubCA, allowForward: true, mem: mem})
		hops = append(hops, hop)
		if err := s.trust.Accept(host, 22, hop.hostKey, true); err != nil {
			t.Fatal(err)
		}
		target.JumpChain = append(target.JumpChain, conn.ConnectionHop{
			ID: id, Host: host, Port: 22, Username: id, AuthMethod: "privateKey",
			InlineIdentity: &conn.InlineIdentity{
				Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
				PublicKey:      strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))),
				HasCertificate: true, CertificateFingerprint: p209CertificateFingerprint(t, cert),
			},
		})
	}

	private := make(chan serviceEvent, 32)
	stop, err := s.prompts.RegisterProvider(testProviderKey(t, s), func(kind conn.SSEEventType, data []byte) bool {
		select {
		case private <- serviceEvent{kind: kind, data: append([]byte(nil), data...)}:
			return true
		default:
			t.Error("provider event queue overflow")
			return false
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	_, public := s.events.subscribe(eventCursor{})
	defer s.events.disconnect(public)
	check := func(surface string, raw []byte) {
		t.Helper()
		if hits := scanP209JSON(surface, raw, nil, nil, canaries); len(hits) != 0 {
			t.Fatalf("%s: %v", surface, hits)
		}
	}
	interactive := false
	body := marshalHTTPFixture(t, conn.TestRequest{Target: target, Interactive: &interactive})
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() { done <- requestHTTP(t, s, http.MethodPost, "test", body) }()
	timeout := time.After(8 * time.Second)
	var result *httptest.ResponseRecorder
	var answers, closed, outcomes int
	for result == nil || len(private) > 0 {
		select {
		case result = <-done:
		case <-timeout:
			t.Fatal("provider test timed out")
		case event := <-private:
			check(string(event.kind), event.data)
			switch event.kind {
			case conn.SSEEventPromptClosed:
				closed++
			case conn.SSEEventAuthResult:
				outcomes++
			case conn.SSEEventPrompt:
				var prompt conn.CredentialPrompt
				if err := json.Unmarshal(event.data, &prompt); err != nil || len(prompt.Need) != 1 {
					t.Fatal("invalid credential prompt")
				}
				ep := credentials[prompt.Endpoint.RecordID]
				answer := conn.PromptRespondRequest{Result: sshcore.CredentialAvailable}
				switch prompt.Need[0] {
				case "privateKey":
					answer.PrivateKeyPEM = ep.PrivateKeyPEM
				case "certificatePEM":
					answer.CertificatePEM = ep.CertificatePEM
				case "password":
					answer.Password = ep.Password
				default:
					t.Fatal("unexpected material requested")
				}
				payload := marshalHTTPFixture(t, answer)
				if len(scanP209RawBytes("positive", "$", payload, canaries)) == 0 {
					t.Fatalf("missing canary in %s reply", prompt.Need[0])
				}
				path := "prompts/" + prompt.PromptID
				reply := requestHTTP(t, s, http.MethodPost, path, payload)
				if reply.Code != http.StatusNoContent || reply.Body.Len() != 0 {
					t.Fatalf("provider reply status %d, body length %d", reply.Code, reply.Body.Len())
				}
				answers++
				replay := requestHTTP(t, s, http.MethodPost, path, payload)
				if replay.Code < 400 || replay.Code >= 500 {
					t.Fatalf("duplicate reply status %d", replay.Code)
				}
				check("rejected reply", replay.Body.Bytes())
			}
		}
	}
	check("test response and diagnostics", result.Body.Bytes())
	if answers < 5 || closed != answers || (accepted && outcomes == 0) {
		t.Fatalf("answers=%d closed=%d outcomes=%d status=%d", answers, closed, outcomes, result.Code)
	}
	if hops[0].certAttempts.Load() == 0 || hops[1].certAttempts.Load() == 0 || final.passwordAttempts.Load() == 0 {
		t.Fatal("expected both hop certificates and target password to reach SSH")
	}
	if accepted {
		report := decodeHTTPContract[conn.TestResponse](t, result.Body.Bytes())
		if result.Code != http.StatusOK || !report.Authenticated || !report.OK {
			t.Fatalf("unexpected test result status=%d authenticated=%t", result.Code, report.Authenticated)
		}
	} else {
		failure := decodeHTTPContract[conn.APIError](t, result.Body.Bytes())
		if result.Code < 400 || failure.Code != conn.ErrCodeAuthFailed {
			t.Fatalf("unexpected failure status=%d code=%s", result.Code, failure.Code)
		}
	}
	for len(public.queue) > 0 {
		event := <-public.queue
		if hits := scanP209SSE("public", event.kind, event.data, canaries); len(hits) != 0 {
			t.Fatalf("public event: %v", hits)
		}
	}
	if hits, _ := scanAllP209Holders(s, logBuf, "provider", canaries); len(hits) != 0 {
		t.Fatalf("post-reply holders/logs: %v", hits)
	}
}
