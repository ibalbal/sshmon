package connsvc

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// Tickets carry business ownership only. All teardown paths must release it.
func TestP209PullTicketOwnership(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	newCreds := func(pw string) *providerFixture {
		return &providerFixture{Target: &conn.EndpointCredentials{Password: pw}}
	}

	for _, action := range []string{"expiry", "close", "shutdown"} {
		t.Run(action, func(t *testing.T) {
			s := newHTTPContractService(t, Hooks{})
			target := conn.ConnectionTarget{ServerID: "pending", Host: "198.51.100.1", Port: 22, Username: "ops", AuthMethod: "password"}
			prompts, stop := subscribeTestPrompts(t, s)
			defer stop()
			issued := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "id"}})
			s.mu.Lock()
			tk := s.tickets[issued.Ticket]
			s.mu.Unlock()
			if tk == nil || tk.session.business == nil {
				t.Fatal("missing ticket owner")
			}
			switch action {
			case "expiry":
				s.expireTicket(issued.Ticket)
			case "close":
				res := requestHTTP(t, s, http.MethodPost, "sessions/"+issued.SessionID+"/close", nil)
				if res.Code != http.StatusOK {
					t.Fatal(res.Code)
				}
			case "shutdown":
				s.Close()
			}
			if _, err := s.consume(issued.Ticket, conn.StreamKindExec); err == nil || tk.session.business.owner.Context().Err() == nil || len(prompts) != 0 {
				t.Fatal("released ticket still live or prompted")
			}
		})
	}

	t.Run("4_pool_hit", func(t *testing.T) {
		mem := newP209MemNet()
		srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.40:22", user: "ops", password: "pool-hit-pass", mem: mem})
		s := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		target := conn.ConnectionTarget{ServerID: "srv-pool", Host: "198.51.100.40", Port: 22, Username: "ops", AuthMethod: "password"}
		_ = s.trust.Accept(target.Host, target.Port, srv.hostKey, true)
		interactiveFalse := false

		stop := installPullProvider(t, s, newCreds("pool-hit-pass"))
		t1 := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, Interactive: &interactiveFalse})
		w1 := openP209Stream(t, s, conn.StreamKindPTY, t1.Ticket)
		_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, w1)
		checkP209PTYRoute(t, w1)
		checkPTYOutputGen(t, w1, 1, 0)
		_ = readStreamFrame(t, w1, proto.PTYFrameData)
		defer func() {
			_ = frame.NewWriter(w1).WriteCloseRequest("req-pool-hit-close")
			readPTYError(t, w1, conn.ErrCodeInternal)
		}()

		t2 := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "uname"}, Interactive: &interactiveFalse})
		stop()
		tk2, err := s.consume(t2.Ticket, conn.StreamKindExec)
		if err != nil {
			t.Fatal(err)
		}
		defer s.closeSession(t2.SessionID)
		pc, _, err := s.acquireSSHFor(t.Context(), tk2.session, tk2.session.business, false)
		if err != nil {
			t.Fatalf("second acquire failed: %v", err)
		}
		defer pc.Release()
		if srv.dials.Load() != 1 || srv.authSuccesses.Load() != 1 {
			t.Fatalf("pool reuse redialed: dials=%d auths=%d", srv.dials.Load(), srv.authSuccesses.Load())
		}
	})

	t.Run("5_auth_success_and_live_zero_secret", func(t *testing.T) {
		const pw = "AUTH_OK_LIVE_CANARY_9c12"
		mem := newP209MemNet()
		srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.41:22", user: "ops", password: pw, mem: mem})
		s := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		target := conn.ConnectionTarget{ServerID: "srv-ok", Host: "198.51.100.41", Port: 22, Username: "ops", AuthMethod: "password"}
		_ = s.trust.Accept(target.Host, target.Port, srv.hostKey, true)
		interactiveFalse := false
		installPullProvider(t, s, newCreds(pw))
		issued := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, Interactive: &interactiveFalse})
		wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
		_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
		checkP209PTYRoute(t, wire)
		checkPTYOutputGen(t, wire, 1, 0)
		_ = readStreamFrame(t, wire, proto.PTYFrameData)
		// While PTY + PooledClient are STILL ALIVE and executing commands, zero secret retention!
		if err := frame.NewWriter(wire).WriteData([]byte("alive")); err != nil {
			t.Fatal(err)
		}
		if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "alive" {
			t.Fatalf("live echo = %q", got)
		}
		s.mu.Lock()
		hits := scanP209Value("live-sessions", s.sessions, []p209Canary{{label: "pw", tokens: []string{pw}}})
		s.mu.Unlock()
		if len(hits) > 0 {
			t.Fatalf("secret retained while connection is STILL ALIVE: %v", hits)
		}
		_ = frame.NewWriter(wire).WriteCloseRequest("req-ok-close")
		readPTYError(t, wire, conn.ErrCodeInternal)
	})

	t.Run("6_auth_failure", func(t *testing.T) {
		mem := newP209MemNet()
		srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.42:22", user: "ops", password: "right-password", mem: mem})
		s := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		target := conn.ConnectionTarget{ServerID: "srv-fail", Host: "198.51.100.42", Port: 22, Username: "ops", AuthMethod: "password"}
		_ = s.trust.Accept(target.Host, target.Port, srv.hostKey, true)
		interactiveFalse := false
		installPullProvider(t, s, newCreds("wrong-password"))
		issued := issuePullTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, Interactive: &interactiveFalse})
		wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
		readPTYError(t, wire, conn.ErrCodeAuthFailed)
		assertHostedEOF(t, wire)
	})

	t.Run("7_mid_handshake_cancel_and_timeout_abort", func(t *testing.T) {
		const abortPW = "MID_HANDSHAKE_ABORT_CANARY_77f1"
		mem := newP209MemNet()
		releaseBlock := make(chan struct{})
		defer close(releaseBlock)
		handshakeStarted := make(chan struct{}, 2)
		startP209SSHServer(t, p209SSHServerSpec{
			addr: "198.51.100.43:22", user: "ops", password: abortPW, mem: mem,
			blockHandshake:  releaseBlock,
			onHandshakeHook: func() { handshakeStarted <- struct{}{} },
		})
		s := newHTTPContractService(t, Hooks{
			DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
				c, err := mem.Dial(ctx, addr)
				return c, bypass.Bound{}, err
			},
		})
		target := conn.ConnectionTarget{ServerID: "srv-abort", Host: "198.51.100.43", Port: 22, Username: "ops", AuthMethod: "password"}
		interactiveFalse := false

		installPullProvider(t, s, newCreds(abortPW))
		issued := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: target,
			Exec: &conn.ExecTicketOptions{Command: "id"}, Interactive: &interactiveFalse,
		})
		s.mu.Lock()
		tk := s.tickets[issued.Ticket]
		s.mu.Unlock()
		wire := openP209Stream(t, s, conn.StreamKindExec, issued.Ticket)
		select {
		case <-handshakeStarted:
		case <-time.After(3 * time.Second):
			t.Fatal("mid-handshake server never saw incoming dial")
		}
		// Cancel mid-flight!
		res := requestHTTP(t, s, http.MethodPost, "sessions/"+issued.SessionID+"/close", nil)
		if res.Code != http.StatusOK {
			t.Fatalf("close mid-handshake session: %d %s", res.Code, res.Body)
		}
		_ = wire.Close()
		if tk.session.business.owner.Context().Err() == nil {
			t.Fatal("mid-handshake cancel left owner live")
		}
		s.mu.Lock()
		hits := scanP209Value("post-mid-handshake-abort", s.sessions, []p209Canary{{label: "abortPW", tokens: []string{abortPW}}})
		s.mu.Unlock()
		if len(hits) > 0 {
			t.Fatalf("mid-handshake abort retained secret: %v", hits)
		}

		// 7b. Upgrade failure on non-hijackable ResponseRecorder clears ticket immediately.
		issued2 := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: target,
			Exec: &conn.ExecTicketOptions{Command: "id"}, Interactive: &interactiveFalse,
		})
		s.mu.Lock()
		tk2 := s.tickets[issued2.Ticket]
		s.mu.Unlock()
		req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/exec?ticket="+issued2.Ticket, nil)
		req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
		req.Header.Set("Connection", "Upgrade")
		req.Header.Set("Upgrade", "sshmon-bridge")
		rec := httptest.NewRecorder()
		s.Handler().ServeHTTP(rec, req)
		if rec.Code != http.StatusBadGateway || tk2.session.business.owner.Context().Err() == nil {
			t.Fatalf("upgrade failure leaked owner: %d", rec.Code)
		}

		// 7c. Real handshake timeout (Target.TimeoutSeconds=3, no manual cancel) clears all credentials!
		timeoutTarget := target
		timeoutTarget.TimeoutSeconds = 3
		issued3 := issuePullTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: timeoutTarget,
			Exec: &conn.ExecTicketOptions{Command: "id"}, Interactive: &interactiveFalse,
		})
		s.mu.Lock()
		tk3 := s.tickets[issued3.Ticket]
		s.mu.Unlock()
		wire3 := openP209Stream(t, s, conn.StreamKindExec, issued3.Ticket)
		defer wire3.Close()
		select {
		case <-handshakeStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("timeout server never saw incoming dial")
		}
		doneRead := make(chan struct{})
		go func() {
			defer close(doneRead)
			for {
				if _, _, rerr := frame.Read(wire3); rerr != nil {
					return
				}
			}
		}()
		select {
		case <-doneRead:
		case <-time.After(6 * time.Second):
			t.Fatal("real handshake timeout did not fire within 6s")
		}
		select {
		case <-tk3.session.business.owner.Context().Done():
		case <-time.After(3 * time.Second):
			t.Fatal("timeout left owner live")
		}
		s.mu.Lock()
		sessCopy := make(map[string]*session, len(s.sessions))
		for k, v := range s.sessions {
			sessCopy[k] = v
		}
		s.mu.Unlock()
		if hits := scanP209Value("post-timeout-sessions", sessCopy, []p209Canary{{label: "abortPW", tokens: []string{abortPW}}}); len(hits) > 0 {
			t.Fatalf("handshake timeout retained secret in sessions: %v", hits)
		}
		if hits := scanP209Value("post-timeout-pool", s.pool, []p209Canary{{label: "abortPW", tokens: []string{abortPW}}}); len(hits) > 0 {
			t.Fatalf("handshake timeout retained secret in pool: %v", hits)
		}
	})
}

func TestP209R1CWDContract(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	srv := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.166:22", user: "ops", password: "cwd-pw", mem: mem})
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	_ = s.trust.Accept("198.51.100.166", 22, srv.hostKey, true)

	// 1. Valid {sessionId} succeeds on live pooled client.
	interactiveFalse := false
	target := conn.ConnectionTarget{ServerID: "srv-cwd", Host: "198.51.100.166", Port: 22, Username: "ops", AuthMethod: "password"}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: "cwd-pw"}})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:        conn.StreamKindPTY,
		Target:      target,
		Interactive: &interactiveFalse,
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkP209PTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	_ = readStreamFrame(t, wire, proto.PTYFrameData)

	res := requestHTTP(t, s, http.MethodPost, "cwd", marshalHTTPFixture(t, conn.CWDRequest{SessionID: issued.SessionID}))
	if res.Code != http.StatusOK {
		t.Fatalf("cwd valid session: HTTP %d %s", res.Code, res.Body)
	}
	cwdResp := decodeHTTPContract[conn.CWDResponse](t, res.Body.Bytes())
	if !cwdResp.OK || cwdResp.SessionID != issued.SessionID || cwdResp.CWD == "" {
		t.Fatalf("cwd response = %+v", cwdResp)
	}

	// 2. Request credentials are unknown fields and must yield 400 invalidRequest.
	res = requestHTTP(t, s, http.MethodPost, "cwd", []byte(`{"sessionId":"`+issued.SessionID+`","credentials":{"target":{"password":"nope"}}}`))
	apiErr := decodeHTTPContract[conn.APIError](t, res.Body.Bytes())
	if res.Code != http.StatusBadRequest || apiErr.Code != conn.ErrCodeInvalidRequest {
		t.Fatalf("cwd with credentials: HTTP %d %+v, want 400 invalidRequest", res.Code, apiErr)
	}

	// 3. Unavailable/missing/closed session triggers 0 new TCP/SSH dials or auth attempts!
	dialsBefore := srv.dials.Load()
	authsBefore := srv.passwordAttempts.Load()

	res = requestHTTP(t, s, http.MethodPost, "cwd", marshalHTTPFixture(t, conn.CWDRequest{SessionID: "nonexistent-session"}))
	if res.Code != http.StatusNotFound {
		t.Fatalf("cwd missing session: HTTP %d %s, want 404", res.Code, res.Body)
	}
	unconnIssued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: target,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24},
	})
	res = requestHTTP(t, s, http.MethodPost, "cwd", marshalHTTPFixture(t, conn.CWDRequest{SessionID: unconnIssued.SessionID}))
	if res.Code == http.StatusOK {
		t.Fatalf("cwd on unconnected session unexpectedly succeeded: %s", res.Body)
	}
	if r := requestHTTP(t, s, http.MethodPost, "sessions/"+unconnIssued.SessionID+"/close", nil); r.Code != http.StatusOK {
		t.Fatalf("close unconnected session: HTTP %d %s", r.Code, r.Body)
	}
	if r := requestHTTP(t, s, http.MethodPost, "sessions/"+issued.SessionID+"/close", nil); r.Code != http.StatusOK {
		t.Fatalf("close session: HTTP %d %s", r.Code, r.Body)
	}
	res = requestHTTP(t, s, http.MethodPost, "cwd", marshalHTTPFixture(t, conn.CWDRequest{SessionID: issued.SessionID}))
	if res.Code == http.StatusOK {
		t.Fatalf("cwd on closed session unexpectedly succeeded: %s", res.Body)
	}
	if srv.dials.Load() != dialsBefore || srv.passwordAttempts.Load() != authsBefore {
		t.Fatalf("cwd triggered implicit dial/auth: dials %d->%d auths %d->%d",
			dialsBefore, srv.dials.Load(), authsBefore, srv.passwordAttempts.Load())
	}
}
