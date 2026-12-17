package connsvc

import (
	"bufio"
	"net"
	"net/http/httptest"
	"strconv"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestPullAttachedPTYWaitsForProvider(t *testing.T) {
	t.Run("reconnect", func(t *testing.T) { testPullAttachedPTY(t, false) })
	t.Run("retired", func(t *testing.T) { testPullAttachedPTY(t, true) })
}

func testPullAttachedPTY(t *testing.T, retire bool) {
	const password = "test-secret"
	fixture := newPTYSSHFixture(t, password, nil)
	var dials atomic.Int32
	s, target := newPTYStreamService(t, func() *ptySSHFixture { dials.Add(1); return fixture })
	target.AuthMethod = "password"
	trustPTYFixture(t, s, target, fixture)
	stop := installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: password}})
	id, first, pc, lease := detachSSHFixture(t, s, target)
	wire, sid, _ := resumeSSHFixture(t, s, target, id, lease)
	stop()
	states, cancel := s.ptyLifecycle.States(first.SessionID)
	defer cancel()
	expect := func(want conn.SessionState) conn.StateEvent {
		t.Helper()
		got := receivePTY(t, states)
		if got.State != want {
			t.Fatalf("got %+v, want %v", got, want)
		}
		return got
	}
	expect(conn.SessionStateConnected)
	pc.Invalidate()
	expect(conn.SessionStateReconnecting)
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	expect(conn.SessionStateConnecting)
	waiting := expect(conn.SessionStateReconnecting)
	if waiting.Error == nil || waiting.Error.Code != conn.ErrCodeAuthRequired || waiting.Error.Reason != conn.AuthRequiredCredentialsRequired || waiting.RetryInSeconds != 0 {
		t.Fatalf("waiting: %+v", waiting)
	}
	before := dials.Load()
	if retire {
		entry, _ := s.sessionSSH(sid)
		s.pool.Retire(entry.hosted.business.owner.Key())
		failed := expect(conn.SessionStateFailed)
		if failed.Error == nil || failed.Error.Reason != conn.AuthRequiredConfigChanged || dials.Load() != before {
			t.Fatalf("retired: %+v, new dials=%d", failed, dials.Load()-before)
		}
		return
	}
	prompts := watchPTYProvider(t, s)
	expect(conn.SessionStateConnecting)
	p := receivePTY(t, prompts)
	if p.Kind != "credential" || p.RequestIDs[0] != "resume" {
		t.Fatalf("wrong recovery source: %+v", p)
	}
	answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: password})
	expect(conn.SessionStateConnected)
	if c := nextPeerPTYControl[proto.PTYControlPayload](t, wire); c.Type != conn.PTYControlTypeShellReplaced {
		t.Fatalf("control: %+v", c)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting || len(prompts) != 0 || dials.Load() != before+1 {
		t.Fatalf("data=%q extra prompts=%d new dials=%d", got, len(prompts), dials.Load()-before)
	}
	if err := frame.NewWriter(wire).WriteCloseRequest("close-after-recovery"); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeInternal)
	assertHostedEOF(t, wire)
}

func TestPullMonitorAndForwardWaitForProvider(t *testing.T) {
	for _, kind := range []string{"monitor", "forward"} {
		t.Run(kind, func(t *testing.T) {
			const password = "test-secret"
			addr, key, accepted := startAuxiliarySSHServerWithConfig(t, &ssh.ServerConfig{
				PasswordCallback: func(_ ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
					if string(p) != password {
						return nil, sshcore.ErrAuthFailed
					}
					return nil, nil
				},
			}, serveAuxiliarySSHChannel)
			host, rawPort, _ := net.SplitHostPort(addr)
			port, _ := strconv.Atoi(rawPort)
			target := conn.ConnectionTarget{ServerID: "pull", Host: host, Port: port, Username: "fixture", AuthMethod: "password", CredentialRevision: testTargetRevision}
			s := newHTTPContractService(t, Hooks{})
			if err := s.trust.Accept(host, port, key, false); err != nil {
				t.Fatal(err)
			}
			stop := installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: password}})
			var lines *bufio.Reader
			sid := "forward-recovery"
			if kind == "monitor" {
				ticket := requestAuxiliaryTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindMonitor, Target: target, RequestID: kind, Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"}})
				sid = ticket.SessionID
				wire := openTestStream(t, s, conn.StreamKindMonitor, ticket.Ticket)
				lines = bufio.NewReader(wire)
				readMonitorPreamble(t, lines)
				readMonitorTestLine(t, lines)
			} else {
				r := httptest.NewRequest("POST", "/", nil)
				r.Header.Set("AirTTY-Instance", testProviderKey(t, s).Instance)
				req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, RequestID: kind, Rules: []sshcore.PortForwardRule{{ID: "local", Enabled: true, Kind: sshcore.ForwardKindLocal, BindHost: "127.0.0.1", TargetHost: "localhost", TargetPort: 1234}}}
				if result, err := s.syncForwards(r, sid, req, false); err != nil || !result.OK {
					t.Fatalf("setup: %v %+v", err, result)
				}
			}
			stop()
			_, sub := s.events.subscribe(eventCursor{})
			defer s.events.disconnect(sub)
			receivePTY(t, accepted).Close()
			for {
				state := waitP209State(t, sub, sid, conn.SessionStateReconnecting)
				if state.Error != nil && state.Error.Reason == conn.AuthRequiredCredentialsRequired {
					break
				}
			}
			prompts := watchPTYProvider(t, s)
			p := receivePTY(t, prompts)
			if p.Kind != "credential" || p.RequestIDs[0] != kind {
				t.Fatalf("wrong recovery source: %+v", p)
			}
			answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: password})
			if lines != nil {
				readMonitorTestLine(t, lines)
				if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"basic"}` {
					t.Fatalf("monitor: %s", got)
				}
			} else {
				waitP209State(t, sub, sid, conn.SessionStateConnected)
			}
			if len(prompts) != 0 {
				t.Fatal("duplicate provider pull")
			}
		})
	}
}
