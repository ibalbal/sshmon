package connsvc

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// TestP209PasswordAReconnectScenario verifies Password A reconnect (B2/B3), dual password+kbdint
// single-prompt guarantee, agent fallback; produces p2-09-r1-reconnect.log.
func TestP209PasswordAReconnectScenario(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	synctest.Test(t, runPasswordAReconnectScenario)
}

func runPasswordAReconnectScenario(t *testing.T) {
	const passwordA = "P209_CANARY_ONE_TIME_PASSWORD_A"
	mem := newP209MemNet()
	// Server advertises BOTH password AND keyboard-interactive password prompts (B3) and ALWAYS accepts Password A.
	srv := startP209SSHServer(t, p209SSHServerSpec{
		addr: "198.51.100.50:22", user: "ops", password: passwordA, kbdIntPassword: passwordA, mem: mem,
	})
	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	target := conn.ConnectionTarget{ServerID: "srv-pw-a", Host: "198.51.100.50", Port: 22, Username: "ops", AuthMethod: "password"}
	_ = s.trust.Accept(target.Host, target.Port, srv.hostKey, true)

	// 1. First connect uses one-time Password A.
	stopProvider := installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: passwordA}})
	issued := issuePullTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: target,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color"},
	})
	wire := openP209Stream(t, s, conn.StreamKindPTY, issued.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkP209PTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("initial greeting = %q", got)
	}
	_, pc := s.sessionSSH(issued.SessionID)
	if pc == nil || srv.passwordAttempts.Load() != 1 || srv.authSuccesses.Load() != 1 || srv.shellsStarted.Load() != 1 {
		t.Fatalf("initial state: pc=%v pw=%d ok=%d shells=%d", pc != nil, srv.passwordAttempts.Load(), srv.authSuccesses.Load(), srv.shellsStarted.Load())
	}

	// 2. Detach cleanly; hosted SSHCore PTY stays alive.
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)

	// 3. Force-disconnect SSH transport while detached; trigger reconnect.
	states, stopStates := s.ptyLifecycle.States(issued.SessionID)
	defer stopStates()
	expectState := func(want conn.SessionState) conn.StateEvent {
		t.Helper()
		got := receivePTY(t, states)
		if got.State != want {
			t.Fatalf("ptyLifecycle state = %+v, want %v", got, want)
		}
		return got
	}
	expectState(conn.SessionStateConnected)
	stopProvider()
	_, sub := s.events.subscribe(eventCursor{})
	t.Cleanup(func() { s.events.disconnect(sub) })

	srv.dropAllConns()
	expectState(conn.SessionStateReconnecting)
	// The shell can report EOF before the transport watcher closes the pool
	// entry. Wake only after both have observed the loss, otherwise Recover
	// may borrow the dying client and return a second transient EOF.
	synctest.Wait()
	select {
	case <-pc.Done():
	default:
		t.Fatal("old transport still available after disconnect")
	}
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	expectState(conn.SessionStateConnecting)
	waiting := expectState(conn.SessionStateReconnecting)
	if waiting.Error == nil || waiting.Error.Code != conn.ErrCodeAuthRequired || waiting.RetryInSeconds != 0 {
		t.Fatalf("detached reconnect state = %+v, want reconnecting authRequired without retry", waiting)
	}
	// Confirm while detached Password A is NEVER resubmitted and no new auth/shell happens.
	synctest.Wait()
	if srv.passwordAttempts.Load() != 1 || srv.authSuccesses.Load() != 1 || srv.shellsStarted.Load() != 1 {
		t.Fatalf("detached reconnect unexpectedly reused Password A: pw=%d ok=%d shells=%d",
			srv.passwordAttempts.Load(), srv.authSuccesses.Load(), srv.shellsStarted.Load())
	}

	// 4. Reattach with pty.resume (no credentials) -> server advertises password+kbdint ->
	// MUST emit ONLY ONE password prompt total (B3) -> cancel -> 0 second prompts, 0 new shells!
	private := p209PrivatePrompts(t, s, "", "")
	wire2, sid2, _ := resumeP209SSHFixture(t, s, target, start.PTYSessionID, start.Control.ControlLease)
	waitP209State(t, sub, sid2, conn.SessionStateConnecting)
	replayed := waitP209State(t, sub, sid2, conn.SessionStateReconnecting)
	if replayed.Error == nil || replayed.Error.Code != conn.ErrCodeAuthRequired {
		t.Fatalf("reattach replayed state = %+v, want authRequired", replayed)
	}
	waitP209State(t, sub, sid2, conn.SessionStateConnecting)

	promptsSeen := 0
	var prompt conn.Prompt
	for {
		ev := waitP209Event(t, private)
		p := p209DecodePrivatePrompt(t, ev.data)
		if p.SessionID != sid2 {
			continue
		}
		promptsSeen++
		prompt = p
		break
	}
	if promptsSeen != 1 || prompt.Kind != sshcore.PromptPassword {
		t.Fatalf("promptsSeen=%d kind=%q, want 1 password prompt", promptsSeen, prompt.Kind)
	}
	requestHTTP(t, s, http.MethodPost, "prompts/"+prompt.PromptID, marshalHTTPFixture(t, conn.PromptRespondRequest{Reason: conn.PromptReasonCancelled}))
	readPTYError(t, wire2, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire2)
	synctest.Wait()
	for {
		select {
		case ev := <-private.queue:
			if ev.kind == conn.SSEEventPrompt {
				p := p209DecodePrivatePrompt(t, ev.data)
				if p.SessionID == sid2 {
					t.Fatalf("B3 VIOLATION: unexpected second prompt after cancel across password+kbdint: %+v", p)
				}
			}
		default:
			goto doneDrain
		}
	}
doneDrain:
	if srv.passwordAttempts.Load() != 1 || srv.authSuccesses.Load() != 1 || srv.shellsStarted.Load() != 1 {
		t.Fatalf("after cancel: pw=%d ok=%d shells=%d, want (1, 1, 1)",
			srv.passwordAttempts.Load(), srv.authSuccesses.Load(), srv.shellsStarted.Load())
	}

	// 5. Verify B2 agent authMethod (Swift .automatic) reconnect prompts password once when server requires password.
	srvAgent := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.51:22", user: "ops", password: passwordA, mem: mem})
	_ = s.trust.Accept("198.51.100.51", 22, srvAgent.hostKey, true)
	agentTarget := conn.ConnectionTarget{ServerID: "srv-agent-fb", Host: "198.51.100.51", Port: 22, Username: "ops", AuthMethod: "agent"}
	agentSid := "p209-agent-fallback-test"
	agentPrompts := 0
	installPullProvider(t, s, nil, func(p conn.Prompt) conn.PromptRespondRequest {
		if p.SessionID == agentSid && p.Kind == sshcore.PromptPassword {
			agentPrompts++
		}
		return conn.PromptRespondRequest{Accepted: true, Secret: passwordA}
	})
	agentRes := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{Target: agentTarget, SessionID: agentSid}))
	agentTestResp := decodeHTTPContract[conn.TestResponse](t, agentRes.Body.Bytes())
	if agentRes.Code != http.StatusOK || !agentTestResp.OK || agentPrompts != 1 {
		t.Fatalf("agent authMethod password prompt failed: code=%d resp=%+v prompts=%d", agentRes.Code, agentTestResp, agentPrompts)
	}

	writeP209EvidenceLog(t, "p2-09-c1-reconnect.log", []p209Canary{{label: "passwordA", tokens: []string{passwordA}}}, []string{
		"P2-09 Closure-1 Reconnect, Prompt Dedup Evidence (NO RAW SECRETS)",
		"initial_connect: password_attempts=1 auth_successes=1 shells_started=1",
		fmt.Sprintf("detached_disconnect: state=%s error_code=%s retry_in_seconds=%d password_attempts=%d auth_successes=%d",
			waiting.State, waiting.Error.Code, waiting.RetryInSeconds, srv.passwordAttempts.Load(), srv.authSuccesses.Load()),
		fmt.Sprintf("reattach_and_cancel_password_plus_kbdint: prompts_emitted=%d prompt_kind=%s post_cancel_shells=%d post_cancel_password_attempts=%d",
			promptsSeen, prompt.Kind, srv.shellsStarted.Load(), srv.passwordAttempts.Load()),
		fmt.Sprintf("agent_authmethod_password_fallback: prompts_emitted=%d authenticated=%v", agentPrompts, agentTestResp.Authenticated),
		"verdict=PASS",
	})
}

func TestP209ForwardMissingKeyLock(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	synctest.Test(t, func(t *testing.T) {
		mem := newP209MemNet()
		s := newHTTPContractService(t, Hooks{DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		}})
		installPullProvider(t, s, nil)
		// 6. Verify B5 deleted key file locks forward in authRequired with 0 extra dials until next forwards/sync.
		_, fwdPub, fwdPEM := generateP209Key(t, "fwd-b5", "")
		keyPath := filepath.Join(t.TempDir(), "fwd_id_ed25519")
		if err := os.WriteFile(keyPath, []byte(fwdPEM), 0o600); err != nil {
			t.Fatal(err)
		}
		srvFwd := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.52:22", user: "ops", allowedPubs: []ssh.PublicKey{fwdPub}, mem: mem})
		_ = s.trust.Accept("198.51.100.52", 22, srvFwd.hostKey, true)
		s.forwards.LocalListen = func(_, addr string) (net.Listener, error) { return mem.Listen(addr), nil }
		fwdTarget := conn.ConnectionTarget{ServerID: "srv-fwd-b5", Host: "198.51.100.52", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: keyPath}
		fwdRules := []sshcore.PortForwardRule{{ID: "r-b5", Enabled: true, Kind: sshcore.ForwardKindLocal, BindHost: "127.0.0.1", BindPort: 21052, TargetHost: "127.0.0.1", TargetPort: 80}}
		syncRes := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, conn.ForwardsSyncRequest{
			ServerID: "srv-fwd-b5", Target: &fwdTarget, Rules: fwdRules,
		}))
		if syncRes.Code != http.StatusOK {
			t.Fatalf("forwards/sync initial: %d %s", syncRes.Code, syncRes.Body)
		}
		if err := os.Remove(keyPath); err != nil {
			t.Fatal(err)
		}
		srvFwd.dropAllConns()
		synctest.Wait()
		s.NotifyEnvironment(conn.EnvNetworkChanged)
		synctest.Wait()
		if st := s.forwards.ListForwards("srv-fwd-b5"); len(st) != 1 || st[0].State != sshcore.ForwardStateAuthRequired {
			t.Fatalf("B5 deleted key file forward did not lock in authRequired: %+v", st)
		}
		dialsAtLock := srvFwd.dials.Load()
		c, err := mem.Dial(context.Background(), "127.0.0.1:21052")
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		synctest.Wait()
		if n, err := c.Read(make([]byte, 1)); n != 0 || err != io.EOF {
			t.Fatalf("locked forward read = %d, %v, want EOF", n, err)
		}
		inboundExtraDials := srvFwd.dials.Load() - dialsAtLock
		if inboundExtraDials != 0 {
			t.Fatalf("B5 inbound connection triggered dials while locked: %d -> %d", dialsAtLock, srvFwd.dials.Load())
		}
		// Restore key file and re-sync -> recovers cleanly to active!
		if err := os.WriteFile(keyPath, []byte(fwdPEM), 0o600); err != nil {
			t.Fatal(err)
		}
		syncRes2 := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, conn.ForwardsSyncRequest{
			ServerID: "srv-fwd-b5", Target: &fwdTarget, Rules: fwdRules,
		}))
		syncResp2 := decodeHTTPContract[conn.ForwardsSyncResponse](t, syncRes2.Body.Bytes())
		if syncRes2.Code != http.StatusOK || !syncResp2.OK || len(syncResp2.Statuses) != 1 || !strings.EqualFold(syncResp2.Statuses[0].State, sshcore.ForwardStateActive) {
			t.Fatalf("B5 recovery sync failed: %d %+v", syncRes2.Code, syncResp2)
		}

		// Invalidate a live forward, then force the backoff path to wake.
		state, release, err := s.forwardRules.acquire(context.Background(), fwdTarget.ServerID)
		if err != nil {
			t.Fatal(err)
		}
		key := state.business.owner.Key()
		release()
		mem.mu.Lock()
		ln := mem.listeners["127.0.0.1:21052"]
		mem.mu.Unlock()
		before := srvFwd.dials.Load()
		s.pool.Invalidate(key)
		synctest.Wait()
		s.NotifyEnvironment(conn.EnvNetworkChanged)
		synctest.Wait()
		select {
		case <-ln.closed:
		default:
			t.Fatal("invalidated route left its listener open")
		}
		if got := srvFwd.dials.Load(); got != before {
			t.Fatalf("invalidated forward redialed: %d -> %d", before, got)
		}
		res := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, conn.ForwardsSyncRequest{
			ServerID: fwdTarget.ServerID, Target: &fwdTarget, Rules: fwdRules,
		}))
		restarted := decodeHTTPContract[conn.ForwardsSyncResponse](t, res.Body.Bytes())
		if res.Code != http.StatusOK || !restarted.OK || len(restarted.Statuses) != 1 || restarted.Statuses[0].State != sshcore.ForwardStateActive || srvFwd.dials.Load() != before+1 {
			t.Fatalf("explicit resync after invalidation: %d %+v, dials=%d", res.Code, restarted, srvFwd.dials.Load())
		}

	})
}
