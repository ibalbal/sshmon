package connsvc

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// TestP209CanaryAndAllowlistedDelivery covers R1, R3, R11 (ZERO SSE exemptions, live-holder
// scanning while SSH/PTY are still alive, real-encoding positive controls, keygen+askpass B.2).
func TestP209CanaryAndAllowlistedDelivery(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	logBuf := &p209LockedBuffer{}
	prevLogger := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug})))
	t.Cleanup(func() { slog.SetDefault(prevLogger) })

	mem := newP209MemNet()
	caSigner, caPub, _ := generateP209Key(t, "p209-ca", "")

	const (
		targetPassCanary       = "TGTPW_CANARY_9f1a8c2d7e4b"
		targetPassphraseCanary = "TGTPP_CANARY_7c3d5a9f1b6e"
		hop1PassCanary         = "HOP1PW_CANARY_4b8e2c7d9a1f"
		targetCertIDCanary     = "TGTCERT_CANARY_2e6f9c4a1d8b"
		extCertIDCanary        = "EXTCERT_CANARY_8a5c3f7e2b9d"
	)
	_, targetKeyPub, targetKeyPEM := generateP209Key(t, "TGTKEY_CANARY_3d2a9f7c1e5b", targetPassphraseCanary)
	targetCertPEM := signP209UserCert(t, caSigner, targetKeyPub, "ops", targetCertIDCanary)
	extSigner, extPub, _ := generateP209Key(t, "p209-ext-hw-key", "")
	extCertPEM := signP209UserCert(t, caSigner, extPub, "ops", extCertIDCanary)
	_, hop2KeyPub, hop2KeyPEM := generateP209Key(t, "HOP2KEY_CANARY_6e9b4a2f8c3d", "")

	extCertParsed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(extCertPEM))
	if err != nil {
		t.Fatal(err)
	}
	extCertBlob := extCertParsed.Marshal()
	tgtCertParsed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(targetCertPEM))
	if err != nil {
		t.Fatal(err)
	}
	tgtCertBlob := tgtCertParsed.Marshal()

	canaries := []p209Canary{
		{label: "target.password", tokens: []string{targetPassCanary}},
		{label: "target.privateKeyPEM", tokens: []string{pemBodyCanaryToken(targetKeyPEM)}},
		{label: "target.passphrase", tokens: []string{targetPassphraseCanary}},
		{label: "target.certificatePEM", tokens: []string{certBodyCanaryToken(targetCertPEM)}, rawBytes: certBinaryCanarySlices(t, targetCertPEM, targetCertIDCanary)},
		{label: "target.externalKeyCertificates", tokens: []string{certBodyCanaryToken(extCertPEM)}, rawBytes: certBinaryCanarySlices(t, extCertPEM, extCertIDCanary)},
		{label: "hop1.password", tokens: []string{hop1PassCanary}},
		{label: "hop2.privateKeyPEM", tokens: []string{pemBodyCanaryToken(hop2KeyPEM)}},
	}
	verifyP209CanariesHitRealInputs(t, canaries,
		[]string{targetPassCanary, targetKeyPEM, targetPassphraseCanary, targetCertPEM, extCertPEM, hop1PassCanary, hop2KeyPEM},
		[][]byte{[]byte(targetPassCanary), []byte(targetKeyPEM), []byte(targetPassphraseCanary), tgtCertBlob, extCertBlob, []byte(hop1PassCanary), []byte(hop2KeyPEM)},
	)

	srvPass := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.11:22", user: "ops", password: targetPassCanary, mem: mem})
	srvKeyCert := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.12:22", user: "ops", allowedCA: caPub, mem: mem})
	srvExtCert := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.13:22", user: "ops", allowedCA: caPub, mem: mem})
	srvHop1 := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.21:22", user: "j1", password: hop1PassCanary, allowForward: true, mem: mem})
	srvHop2 := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.22:22", user: "j2", allowedPubs: []ssh.PublicKey{hop2KeyPub}, allowForward: true, mem: mem})
	srvFinal := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.23:22", user: "ops", password: targetPassCanary, mem: mem})

	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	for _, pair := range []struct {
		host string
		key  ssh.PublicKey
	}{
		{"198.51.100.11", srvPass.hostKey}, {"198.51.100.12", srvKeyCert.hostKey},
		{"198.51.100.13", srvExtCert.hostKey}, {"198.51.100.21", srvHop1.hostKey},
		{"198.51.100.22", srvHop2.hostKey}, {"198.51.100.23", srvFinal.hostKey},
	} {
		if err := s.trust.Accept(pair.host, 22, pair.key, true); err != nil {
			t.Fatal(err)
		}
	}

	var scannedRoutes []string
	var scanFindings []string
	recordResponse := func(route string, body []byte, schema any) {
		scannedRoutes = append(scannedRoutes, route)
		scanFindings = append(scanFindings, scanP209JSONSchema(route, body, reflect.TypeOf(schema), canaries)...)
	}

	// Live SSE subscriber + slow-consumer subscriber under -race; freeze raw bytes on receipt!
	snap, sub := s.events.subscribe(eventCursor{})
	t.Cleanup(func() { s.events.disconnect(sub) })
	_, slowSub := s.events.subscribe(eventCursor{})
	t.Cleanup(func() { s.events.disconnect(slowSub) })

	type frozenSSE struct {
		kind conn.SSEEventType
		raw  []byte
	}
	var frozenEvents []frozenSSE
	freeze := func(ev serviceEvent) {
		frozenEvents = append(frozenEvents, frozenSSE{kind: ev.kind, raw: append([]byte(nil), ev.data...)})
	}
	for _, ev := range snap {
		freeze(ev)
	}
	drainLive := func() {
		for {
			select {
			case ev := <-sub.queue:
				freeze(ev)
			default:
				return
			}
		}
	}

	// 1) Target password canary: /plan, /engine-options, /test, /ticket (live PTY kept open!).
	passTarget := conn.ConnectionTarget{ServerID: "srv-pass", Host: "198.51.100.11", Port: 22, Username: "ops", AuthMethod: "password"}
	res := requestHTTP(t, s, http.MethodPost, "plan", marshalHTTPFixture(t, passTarget))
	if res.Code != http.StatusOK {
		t.Fatalf("plan passTarget: %d %s", res.Code, res.Body)
	}
	recordResponse("POST /v1/conn/plan", res.Body.Bytes(), conn.RoutePlan{})

	res = requestHTTP(t, s, http.MethodPost, "engine-options", marshalHTTPFixture(t, conn.EngineOptionsRequest{Target: passTarget}))
	if res.Code != http.StatusOK {
		t.Fatalf("engine-options: %d %s", res.Code, res.Body)
	}
	recordResponse("POST /v1/conn/engine-options", res.Body.Bytes(), conn.EngineOptions{})

	interactiveFalse := false
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: targetPassCanary}})
	res = requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
		Target:      passTarget,
		Interactive: &interactiveFalse,
	}))
	testResp := decodeHTTPContract[conn.TestResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || !testResp.OK || !testResp.Authenticated || srvPass.passwordAttempts.Load() < 1 {
		t.Fatalf("target password canary failed auth: code=%d resp=%+v", res.Code, testResp)
	}
	recordResponse("POST /v1/conn/test (target.password)", res.Body.Bytes(), conn.TestResponse{})

	res = requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, conn.TicketRequest{
		Target:      passTarget,
		Kind:        conn.StreamKindPTY,
		PTY:         &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"},
		Interactive: &interactiveFalse,
	}))
	if res.Code != http.StatusOK {
		t.Fatalf("ticket pty: %d %s", res.Code, res.Body)
	}
	recordResponse("POST /v1/conn/ticket (pty)", res.Body.Bytes(), conn.TicketResponse{})
	ptyTicket := decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
	ptyWire := openP209Stream(t, s, conn.StreamKindPTY, ptyTicket.Ticket)
	_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, ptyWire)
	checkP209PTYRoute(t, ptyWire)
	checkPTYOutputGen(t, ptyWire, 1, 0)
	_ = readStreamFrame(t, ptyWire, proto.PTYFrameData)

	// 2) Target encrypted privateKeyPEM + passphrase + certificatePEM canaries -> real auth.
	keyCertTarget := conn.ConnectionTarget{
		ServerID: "srv-keycert", Host: "198.51.100.12", Port: 22, Username: "ops", AuthMethod: "privateKey",
		InlineIdentity: &conn.InlineIdentity{
			Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
			PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(targetKeyPub))), HasCertificate: true,
			CertificateFingerprint: p209CertificateFingerprint(t, targetCertPEM),
		},
	}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{
		PrivateKeyPEM: targetKeyPEM, Passphrase: targetPassphraseCanary, CertificatePEM: targetCertPEM,
	}})
	res = requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
		Target:      keyCertTarget,
		Interactive: &interactiveFalse,
	}))
	testResp = decodeHTTPContract[conn.TestResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || !testResp.OK || !testResp.Authenticated || srvKeyCert.certAttempts.Load() < 1 {
		t.Fatalf("target key+passphrase+cert canaries failed auth: code=%d resp=%+v", res.Code, testResp)
	}
	recordResponse("POST /v1/conn/test (target.key+passphrase+cert)", res.Body.Bytes(), conn.TestResponse{})

	// 3) ExternalKey certificate canary -> real auth via B.9-2 structured externalSign SSE prompt!
	extTarget := conn.ConnectionTarget{
		ServerID: "srv-ext", Host: "198.51.100.13", Port: 22, Username: "ops", AuthMethod: "privateKey",
		ExternalKeys: []conn.ExternalKey{{KeyRef: "se-canary", PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(extPub))), CertificateFingerprint: p209CertificateFingerprint(t, extCertPEM)}},
	}
	extSid := "p209-ext-sign-session"
	extBody := marshalHTTPFixture(t, conn.TestRequest{
		Target:    extTarget,
		SessionID: extSid,
	})
	privateEvents := p209PrivatePrompts(t, s, "se-canary", extCertPEM)
	extResCh := make(chan *httptest.ResponseRecorder, 1)
	go func() { extResCh <- requestHTTP(t, s, http.MethodPost, "test", extBody) }()
	pendingExtSnapScanned := 0
	for {
		ev := waitP209Event(t, privateEvents)
		var rawObj map[string]any
		if err := json.Unmarshal(ev.data, &rawObj); err != nil {
			t.Fatalf("externalSign prompt JSON invalid: %v", err)
		}
		p := p209DecodePrivatePrompt(t, ev.data)
		if p.SessionID != extSid || p.Kind != sshcore.PromptExternalSign {
			continue
		}
		// R11 pending-prompt snapshot scan: subscribe a fresh SSE client WHILE externalSign is STILL PENDING!
		pendSnap, pendSub := s.events.subscribe(eventCursor{})
		s.events.disconnect(pendSub)
		sawPendingInSnap := false
		for i, sev := range pendSnap {
			scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-pending-ext-snap[%d]:%s", i, sev.kind), sev.kind, sev.data, canaries)...)
			if sev.kind == conn.SSEEventPrompt {
				sp := decodeHTTPContract[conn.Prompt](t, sev.data)
				if sp.PromptID == p.PromptID && sp.Kind == sshcore.PromptExternalSign {
					sawPendingInSnap = true
				}
			}
		}
		if sawPendingInSnap {
			t.Fatal("private externalSign leaked into public snapshot")
		}
		pendingExtSnapScanned = len(pendSnap)
		if _, hasPT := rawObj["promptText"]; hasPT {
			t.Fatal("S1 VIOLATION: externalSign SSE event MUST NOT contain promptText")
		}
		if p.SignRequest == nil {
			t.Fatal("S1 VIOLATION: externalSign SSE event missing signRequest")
		}
		challenge, err := sshcore.BuildRFC4252PublicKeySignPayload(*p.SignRequest, extCertBlob)
		if err != nil {
			t.Fatalf("BuildRFC4252PublicKeySignPayload: %v", err)
		}
		sig, err := extSigner.Sign(rand.Reader, challenge)
		if err != nil {
			t.Fatalf("sign challenge: %v", err)
		}
		ansRes := requestHTTP(t, s, http.MethodPost, "prompts/"+p.PromptID, marshalHTTPFixture(t, conn.PromptRespondRequest{
			Accepted: true, Secret: base64.StdEncoding.EncodeToString(ssh.Marshal(sig)),
		}))
		if ansRes.Code != http.StatusNoContent {
			t.Fatalf("answer externalSign prompt: %d %s", ansRes.Code, ansRes.Body)
		}
		break
	}
	extRes := <-extResCh
	testResp = decodeHTTPContract[conn.TestResponse](t, extRes.Body.Bytes())
	if extRes.Code != http.StatusOK || !testResp.OK || !testResp.Authenticated || srvExtCert.certAttempts.Load() < 1 {
		t.Fatalf("externalKeyCertificate canary failed auth: code=%d resp=%+v", extRes.Code, testResp)
	}
	recordResponse("POST /v1/conn/test (externalKeyCertificates)", extRes.Body.Bytes(), conn.TestResponse{})

	// 3b) R11 pending password prompt snapshot scan (fresh SSE subscriber WHILE password prompt is STILL PENDING!).
	pwSid := "p209-pending-pw-snap"
	passTarget.CredentialRevision = "e635c478-86f3-4ff4-824d-301a2e8ebf00"
	pwResCh := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		pwResCh <- requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
			Target: passTarget, SessionID: pwSid,
		}))
	}()
	pendingPWSnapScanned := 0
	for {
		ev := waitP209Event(t, privateEvents)
		p := p209DecodePrivatePrompt(t, ev.data)
		if p.SessionID != pwSid || p.Kind != sshcore.PromptPassword {
			continue
		}
		pendSnap, pendSub := s.events.subscribe(eventCursor{})
		s.events.disconnect(pendSub)
		sawPWInSnap := false
		for i, sev := range pendSnap {
			scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-pending-pw-snap[%d]:%s", i, sev.kind), sev.kind, sev.data, canaries)...)
			if sev.kind == conn.SSEEventPrompt {
				sp := decodeHTTPContract[conn.Prompt](t, sev.data)
				if sp.PromptID == p.PromptID && sp.Kind == sshcore.PromptPassword {
					sawPWInSnap = true
				}
			}
		}
		if sawPWInSnap {
			t.Fatal("private password prompt leaked into public snapshot")
		}
		pendingPWSnapScanned = len(pendSnap)
		ansRes := requestHTTP(t, s, http.MethodPost, "prompts/"+p.PromptID, marshalHTTPFixture(t, conn.PromptRespondRequest{
			Accepted: false, Reason: conn.PromptReasonCancelled,
		}))
		if ansRes.Code != http.StatusNoContent {
			t.Fatalf("cancel pending password prompt: %d %s", ansRes.Code, ansRes.Body)
		}
		break
	}
	<-pwResCh

	// 4) 2-hop jump chain (hop-1 password + hop-2 privateKeyPEM -> final target password).
	jumpTarget := conn.ConnectionTarget{
		ServerID: "srv-jump2", Host: "198.51.100.23", Port: 22, Username: "ops", AuthMethod: "password",
		JumpChain: []conn.ConnectionHop{
			{ID: "bastion-1", Host: "198.51.100.21", Port: 22, Username: "j1", AuthMethod: "password"},
			{ID: "bastion-2", Host: "198.51.100.22", Port: 22, Username: "j2", AuthMethod: "privateKey",
				InlineIdentity: &conn.InlineIdentity{
					Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519,
					PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(hop2KeyPub))),
				}},
		},
	}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: targetPassCanary}, Hops: map[string]conn.EndpointCredentials{"bastion-1": {Password: hop1PassCanary}, "bastion-2": {PrivateKeyPEM: hop2KeyPEM}}})
	res = requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
		Target:      jumpTarget,
		Interactive: &interactiveFalse,
	}))
	testResp = decodeHTTPContract[conn.TestResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || !testResp.OK || !testResp.Authenticated ||
		srvHop1.passwordAttempts.Load() < 1 || srvHop2.pubkeyAttempts.Load() < 1 || srvFinal.passwordAttempts.Load() < 1 {
		t.Fatalf("2-hop canaries failed auth: code=%d resp=%+v", res.Code, testResp)
	}
	recordResponse("POST /v1/conn/test (2-hop)", res.Body.Bytes(), conn.TestResponse{})

	// 5) Status/inventory routes + B.3 forbidden-credentials routes.
	for _, rc := range []struct {
		path   string
		schema any
	}{
		{"forwards/status", conn.ForwardsStatusResponse{}},
		{"trust", []conn.TrustEntry{}},
		{"pty-sessions", conn.PTYSessionList{}},
	} {
		res = requestHTTP(t, s, http.MethodGet, rc.path, nil)
		recordResponse("GET /v1/conn/"+rc.path, res.Body.Bytes(), rc.schema)
	}
	for _, tc := range []struct{ name, method, path, body string }{
		{"plan", http.MethodPost, "plan", fmt.Sprintf(`{"host":"198.51.100.11","port":22,"username":"ops","credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"engine-options", http.MethodPost, "engine-options", fmt.Sprintf(`{"target":{"host":"198.51.100.11","port":22,"username":"ops"},"credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"cwd", http.MethodPost, "cwd", fmt.Sprintf(`{"sessionId":"s1","credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"trust-delete", http.MethodDelete, "trust", fmt.Sprintf(`{"target":{"host":"198.51.100.11","port":22,"username":"ops"},"credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"ticket-resume", http.MethodPost, "ticket", fmt.Sprintf(`{"kind":"pty","target":{"host":"198.51.100.11","port":22,"username":"ops"},"pty":{"resume":{"ptySessionId":"p1","resumeOffset":0,"attachIntent":"observe"}},"credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"ticket-local", http.MethodPost, "ticket", fmt.Sprintf(`{"kind":"pty","target":{"local":true},"credentials":{"target":{"password":%q}}}`, targetPassCanary)},
		{"forwards-sync-disabled", http.MethodPost, "forwards/sync", fmt.Sprintf(`{"serverId":"srv-pass","rules":[{"id":"r1","enabled":false,"kind":"local","targetPort":80}],"credentials":{"target":{"password":%q}}}`, targetPassCanary)},
	} {
		res = requestHTTP(t, s, tc.method, tc.path, []byte(tc.body))
		apiErr := decodeHTTPContract[conn.APIError](t, res.Body.Bytes())
		if res.Code != http.StatusBadRequest || apiErr.Code != conn.ErrCodeInvalidRequest {
			t.Fatalf("%s with credentials: HTTP %d %+v", tc.name, res.Code, apiErr)
		}
		recordResponse("FORBIDDEN "+tc.name, res.Body.Bytes(), conn.APIError{})
	}

	// 6) LIVE HOLDER SCAN WHILE PTY & POOLED SSH CONNECTIONS ARE STILL ALIVE!
	// Verify the live PTY actually echoes input right now so we know the transport is live.
	if err := frame.NewWriter(ptyWire).WriteData([]byte("live-check")); err != nil {
		t.Fatalf("write live PTY input: %v", err)
	}
	if echo := string(readStreamFrame(t, ptyWire, proto.PTYFrameData)); echo != "live-check" {
		t.Fatalf("live PTY echo = %q", echo)
	}
	drainLive()

	liveHits, liveVisited := scanAllP209Holders(s, logBuf, "LIVE", canaries)
	scanFindings = append(scanFindings, liveHits...)
	for _, mustVisit := range []string{"sshPTYLeg", "PooledClient", "poolEntry", "dialedSSH", "Pool", "ForwardManager", "Session"} {
		if liveVisited[mustVisit] == 0 {
			t.Fatalf("R11 LIVE HOLDER SCAN COVERAGE GAP: did not traverse live %s (visited=%v)", mustVisit, liveVisited)
		}
	}

	// Close live PTY cleanly, then scan frozen live SSE, replay, snapshot, slow-consumer, and post-close holders.
	_ = frame.NewWriter(ptyWire).WriteCloseRequest("req-p209-canary-close")
	readPTYError(t, ptyWire, conn.ErrCodeInternal)
	assertHostedEOF(t, ptyWire)
	drainLive()

	// ZERO SSE exemptions + STRICT structural JSON whitelist for EVERY SSE event!
	for i, ev := range frozenEvents {
		scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-live[%d]:%s", i, ev.kind), ev.kind, ev.raw, canaries)...)
	}
	replayEvents, replaySub := s.events.subscribe(eventCursor{epoch: s.events.epoch, seq: 1})
	s.events.disconnect(replaySub)
	for i, ev := range replayEvents {
		scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-replay[%d]:%s", i, ev.kind), ev.kind, ev.data, canaries)...)
	}
	snapEvents, snapSub := s.events.subscribe(eventCursor{})
	s.events.disconnect(snapSub)
	for i, ev := range snapEvents {
		scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-snapshot[%d]:%s", i, ev.kind), ev.kind, ev.data, canaries)...)
	}
	slowCount := 0
	for {
		select {
		case ev := <-slowSub.queue:
			scanFindings = append(scanFindings, scanP209SSE(fmt.Sprintf("SSE-slow[%d]:%s", slowCount, ev.kind), ev.kind, ev.data, canaries)...)
			slowCount++
		default:
			goto doneSlow
		}
	}
doneSlow:
	postHits, _ := scanAllP209Holders(s, logBuf, "POST-CLOSE", canaries)
	scanFindings = append(scanFindings, postHits...)
	if len(scanFindings) != 0 {
		t.Fatalf("UNEXPECTED CANARY LEAKS (%d):\n%s", len(scanFindings), strings.Join(scanFindings, "\n"))
	}

	// 7) Real-encoding positive controls: all 7 canaries + base64 cert binary + nested unknown key + atomic.Pointer holder.
	positiveDetected := verifyP209PositiveControls(t, canaries, targetPassCanary, extCertBlob)

	// 8) B.2 Allowlist: keygen (scan BOTH SSE AND ALL live holders + slog!).
	kgRes := requestHTTP(t, s, http.MethodPost, "keygen", marshalHTTPFixture(t, conn.KeygenRequest{Comment: "p209-allowlist"}))
	if kgRes.Code != http.StatusOK {
		t.Fatalf("keygen: %d %s", kgRes.Code, kgRes.Body)
	}
	kgPair := decodeHTTPContract[conn.KeygenResponse](t, kgRes.Body.Bytes())
	kgCanary := []p209Canary{{label: "keygen.privateKeyPEM", tokens: []string{pemBodyCanaryToken(kgPair.PrivateKeyPEM)}}}
	if !strings.Contains(kgRes.Body.String(), kgCanary[0].tokens[0]) {
		t.Fatal("keygen response did not contain generated privateKeyPEM")
	}
	drainLive()
	for i, ev := range frozenEvents {
		if hits := scanP209SSE(fmt.Sprintf("SSE-keygen[%d]:%s", i, ev.kind), ev.kind, ev.raw, kgCanary); len(hits) > 0 {
			t.Fatalf("keygen private key leaked into SSE: %v", hits)
		}
	}
	if hits, _ := scanAllP209Holders(s, logBuf, "KEYGEN", kgCanary); len(hits) > 0 {
		t.Fatalf("keygen private key leaked into live holders/slog: %v", hits)
	}

	// 9) B.2 Allowlist: askpass via REAL production OpenSSH process lifecycle (ZERO manual grant.clearAuthAll!).
	verifyP209RealAskpassLifecycle(t, logBuf)

	writeP209EvidenceLog(t, "p2-09-c1-canary.log", append(canaries, kgCanary...), []string{
		"P2-09 Closure-1 Canary Scan, Strict JSON Whitelist & Live Holder Evidence (NO RAW SECRETS)",
		fmt.Sprintf("canaries_exercised_and_authenticated=%d/7 (target.password=%d, target.key+passphrase+cert=%d, externalKeyCertificates=%d, hop1.password=%d, hop2.privateKeyPEM=%d, final.password=%d)",
			len(canaries), srvPass.authSuccesses.Load(), srvKeyCert.authSuccesses.Load(), srvExtCert.authSuccesses.Load(),
			srvHop1.authSuccesses.Load(), srvHop2.authSuccesses.Load(), srvFinal.authSuccesses.Load()),
		"sse_exemptions=0 strict_structural_json_whitelist=true (all SSE event types & HTTP routes; unknown nested keys rejected)",
		fmt.Sprintf("routes_scanned=%d sse_live=%d sse_replay=%d sse_snapshot=%d sse_slow=%d pending_ext_snapshot=%d pending_pw_snapshot=%d",
			len(scannedRoutes), len(frozenEvents), len(replayEvents), len(snapEvents), slowCount, pendingExtSnapScanned, pendingPWSnapScanned),
		fmt.Sprintf("live_holders_traversed_while_connected: sshPTYLeg=%d PooledClient=%d poolEntry=%d dialedSSH=%d Pool=%d ForwardManager=%d ptyhostSession=%d",
			liveVisited["sshPTYLeg"], liveVisited["PooledClient"], liveVisited["poolEntry"], liveVisited["dialedSSH"],
			liveVisited["Pool"], liveVisited["ForwardManager"], liveVisited["Session"]),
		fmt.Sprintf("unexpected_canary_hits=%d", len(scanFindings)),
		fmt.Sprintf("positive_controls: nested_json=%d/%d b64_cert_binary=1/1 unknown_nested_key=1/1 malformed_json=1/1 atomic_pointer_holder=2/2", positiveDetected, len(canaries)),
		"allowlist_b2_keygen: response_body=1 sse_and_all_holders_and_slog=0",
		"allowlist_b2_askpass: real_openssh_process_lifecycle_auto_release=true helper_response=1 post_wait_grant_stderr_sse_slog=0",
		"verdict=PASS",
	})
}

// Capture the exact private wire bytes without relaying any prompt to the
// public event hub. Answer only silent certificate requests automatically.
func p209PrivatePrompts(t *testing.T, s *Service, ref, certificate string) *eventSubscriber {
	t.Helper()
	sub := &eventSubscriber{queue: make(chan serviceEvent, 64), done: make(chan struct{})}
	key := testProviderKey(t, s)
	stop, err := s.prompts.RegisterProvider(key, func(kind conn.SSEEventType, data []byte) bool {
		if kind != conn.SSEEventPrompt {
			return true
		}
		var prompt conn.CredentialPrompt
		if err := json.Unmarshal(data, &prompt); err != nil {
			t.Error(err)
			return false
		}
		if prompt.Kind != "credential" {
			sub.queue <- serviceEvent{kind: kind, data: data}
			return true
		}
		answer := conn.PromptRespondRequest{Result: sshcore.CredentialMissing}
		if prompt.Need[0] == "externalKeyCertificates" && ref != "" {
			answer.Result = sshcore.CredentialAvailable
			answer.ExternalKeyCertificates = map[string]string{ref: certificate}
		}
		go func() { _ = s.prompts.RespondFrom(key, prompt.PromptID, answer) }()
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stop)
	return sub
}

func p209DecodePrivatePrompt(t *testing.T, data []byte) conn.Prompt {
	t.Helper()
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"flightId", "attemptId", "requestIds"} {
		if fields[key] == nil {
			t.Fatalf("missing %s", key)
		}
		delete(fields, key)
	}
	wire, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	return decodeHTTPContract[conn.Prompt](t, wire)
}
