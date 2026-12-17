//go:build darwin

package connsvc

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestHostedOpenSSHPTYAskpassDetachAndControlMaster(t *testing.T) {
	const password = "fixture-password"
	f := newPTYSSHFixture(t, password, nil)
	s, _ := newOpenSSHIntegration(t, f.addr, Hooks{})
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventStreamWithCursor(t, server, eventCursor{}, "primary")
	readTestSnapshot(t, events)
	target := sshFixtureTarget(f.addr)
	target.AuthMethod = "password"
	issue := func(resume *conn.PTYResumeOptions) conn.TicketResponse {
		return issueStreamTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindPTY, Target: target,
			PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color", Resume: resume},
		})
	}
	first := issue(nil)
	wire := openTestStream(t, s, conn.StreamKindPTY, first.Ticket)
	answerOpenSSHFixturePrompt(t, s, events, first.SessionID, "hostKeyUnknown", "")
	answerOpenSSHFixturePrompt(t, s, events, first.SessionID, "password", password)
	start := readOpenSSHPTYStartSession(t, wire, false)
	id := start.PTYSessionID
	output := readPTYFixtureText(t, wire, ptyGreeting)
	host, port, _ := conn.TrustName(target)
	if result, err := s.trust.Check(host, port, f.key); err != nil || result != conn.TrustKnown {
		t.Fatalf("OpenSSH acceptance not visible in FileTrustStore: %s %v", result, err)
	}
	physical := s.hooks.PTYHost.Lookup(id)
	metadata := physical.AttachmentMetadata().(*openSSHPTY)
	token := metadata.token
	socket := metadata.grant.master.ControlSocket()
	if !fixtureSocketPresent(socket) {
		t.Fatalf("ControlMaster did not create %s", socket)
	}
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	if s.hooks.PTYHost.Lookup(id) != physical {
		t.Fatal("detach ended the OpenSSH PTY")
	}

	waitForOpenSSHState(t, events, first.SessionID, conn.SessionStateClosed)
	result := httptest.NewRecorder()
	s.Handler().ServeHTTP(result, helperAskpassTestRequest(token))
	assertHTTPAPIError(t, result, http.StatusBadRequest, conn.ErrCodeAuthRequired)

	resume := issue(&conn.PTYResumeOptions{
		PTYSessionID: id, ResumeOffset: uint64(len(output)),
		AttachIntent: conn.PTYAttachIntentAuto, ControlLease: start.Control.ControlLease,
	})
	wire = openTestStream(t, s, conn.StreamKindPTY, resume.Ticket)
	if got := readOpenSSHPTYStart(t, wire, true); got != id {
		t.Fatalf("resume PTY ID %s, want %s", got, id)
	}
	s.mu.Lock()
	bound := metadata.grant.binding.sessionID
	s.mu.Unlock()
	if bound != resume.SessionID {
		t.Fatalf("helper prompt owner = %q, want %q", bound, resume.SessionID)
	}
	writer := frame.NewWriter(wire)
	if err := writer.WriteData([]byte("reattached\n")); err != nil {
		t.Fatal(err)
	}
	readPTYFixtureText(t, wire, "reattached")
	if err := writer.WriteCloseRequest("req-openssh-close"); err != nil {
		t.Fatal(err)
	}
	readHostedFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
	select {
	case <-physical.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("OpenSSH PTY process was not reaped")
	}
	waitForOpenSSHState(t, events, resume.SessionID, conn.SessionStateClosed)
	assertHelperHTTPRejected(t, s, token)
	checkMasterReusedAndEvicted(t, s, target, socket)
}

func fixtureSocketPresent(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode()&os.ModeSocket != 0
}

func readOpenSSHPTYStart(t *testing.T, wire io.Reader, resumed bool) string {
	t.Helper()
	return readOpenSSHPTYStartSession(t, wire, resumed).PTYSessionID
}

func readOpenSSHPTYStartSession(t *testing.T, wire io.Reader, resumed bool) conn.PTYSessionControlMessage {
	t.Helper()
	got := decodeHTTPContract[conn.PTYSessionControlMessage](t, readHostedFrame(t, wire, proto.PTYFrameControl))
	if got.Type != conn.PTYControlTypeSession || got.PTYSessionID == "" || got.Resumed != resumed ||
		got.ReplayUntil < got.ReplayFrom || !got.Control.Valid() || got.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("OpenSSH PTY session preamble: %+v", got)
	}
	r := decodeHTTPContract[conn.PTYRouteControlMessage](t, readHostedFrame(t, wire, proto.PTYFrameControl))
	if r.Type != conn.PTYControlTypeRoute {
		t.Fatalf("OpenSSH PTY route preamble: %+v", r)
	}
	assertOpenSSHStreamRoute(t, r.Route)
	return got
}

func readPTYFixtureText(t *testing.T, wire io.Reader, marker string) string {
	t.Helper()
	var out strings.Builder
	for !strings.Contains(strings.ReplaceAll(out.String(), "\r", ""), marker) {
		kind, data, err := frame.Read(wire)
		if err != nil {
			t.Fatalf("PTY output %q before %q: %v", out.String(), marker, err)
		}
		if kind == proto.PTYFrameData {
			out.Write(data)
		}
	}
	return out.String()
}

func answerOpenSSHFixturePrompt(t *testing.T, s *Service, events *eventTestStream, id, kind, value string) {
	t.Helper()
	for {
		ev := events.next(t)
		if ev.kind == conn.SSEEventState {
			state := decodeHTTPContract[conn.StateEvent](t, ev.data)
			if state.SessionID == id && state.State != conn.SessionStateConnecting {
				t.Fatalf("expected %s prompt before state %+v", kind, state)
			}
		}
		if ev.kind != conn.SSEEventPrompt {
			continue
		}
		var p struct{ PromptID, Kind, SessionID string }
		if err := json.Unmarshal(ev.data, &p); err != nil {
			t.Fatal(err)
		}
		if p.Kind == "credential" {
			pull := decodeHTTPContract[conn.CredentialPrompt](t, ev.data)
			if kind != "password" || len(pull.Need) != 1 || pull.Need[0] != "password" || len(pull.RequestIDs) != 1 {
				t.Fatalf("unexpected OpenSSH credential prompt %+v", pull)
			}
			r := requestHTTP(t, s, http.MethodPost, "prompts/"+pull.PromptID, marshalHTTPFixture(t, conn.PromptRespondRequest{Result: sshcore.CredentialMissing}))
			if r.Code != http.StatusNoContent {
				t.Fatalf("answer credential: HTTP %d %s", r.Code, r.Body.String())
			}
			continue
		}
		if p.SessionID != id || p.Kind != kind {
			t.Fatalf("OpenSSH prompt = %+v, want %s for %s", p, kind, id)
		}
		req := conn.PromptAnswer{Accepted: true, Secret: value}
		r := requestHTTP(t, s, http.MethodPost, "prompts/"+p.PromptID, marshalHTTPFixture(t, req))
		if r.Code != http.StatusNoContent {
			t.Fatalf("answer prompt: HTTP %d %s", r.Code, r.Body.String())
		}
		return
	}
}

func waitForOpenSSHState(t *testing.T, events *eventTestStream, id string, want conn.SessionState) conn.StateEvent {
	t.Helper()
	for {
		event := events.next(t)
		if event.kind == conn.SSEEventPrompt {
			p := decodeHTTPContract[conn.Prompt](t, event.data)
			t.Fatalf("unexpected prompt: %+v", p)
		}
		if event.kind == conn.SSEEventState {
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.SessionID == id && state.State == want {
				return state
			}
		}
	}
}

func checkMasterReusedAndEvicted(t *testing.T, s *Service, target conn.ConnectionTarget, socket string) {
	t.Helper()
	if !fixtureSocketPresent(socket) {
		t.Fatal("PTY close exited the shared ControlMaster")
	}
	interactive := false
	execTicket := issueStreamTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindExec, Target: target, Interactive: &interactive,
		Exec: &conn.ExecTicketOptions{Command: "fixture"},
	})
	wire := openTestStream(t, s, conn.StreamKindExec, execTicket.Ticket)
	readSuccessfulOpenSSHExec(t, wire)
	res := requestHTTP(t, s, http.MethodPost, "servers/"+target.ServerID+"/evict", nil)
	evict := decodeHTTPContract[conn.EvictResponse](t, res.Body.Bytes())
	if res.Code != http.StatusOK || evict.Evicted != 1 {
		t.Fatalf("evict master: HTTP %d %+v", res.Code, evict)
	}
	if fixtureSocketPresent(socket) {
		t.Fatal("mux socket remains after eviction")
	}
}

func readSuccessfulOpenSSHExec(t *testing.T, wire io.Reader) {
	t.Helper()
	raw := readExecPreamble(t, wire)
	assertOpenSSHStreamRoute(t, decodeHTTPContract[conn.RouteInfo](t, raw))
	for {
		kind, data, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		if kind == conn.ExecFrameExit {
			if got := decodeHTTPContract[conn.ExecExitPayload](t, data); got.ExitCode == nil || *got.ExitCode != 0 || got.Error != nil {
				t.Fatalf("noninteractive reuse: %+v", got)
			}
			return
		}
	}
}

func TestConcurrentOpenSSHStartupUsesOneTransport(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	var dials atomic.Int32
	waiting, dialNow := make(chan struct{}), make(chan struct{})
	hooks := Hooks{DialTCP: func(ctx context.Context, network, address string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		if dials.Add(1) == 1 {
			close(waiting)
		}
		select {
		case <-ctx.Done():
			return nil, bypass.Bound{}, ctx.Err()
		case <-dialNow:
		}
		var dialer net.Dialer
		wire, err := dialer.DialContext(ctx, network, address)
		return wire, bypass.Bound{}, err
	}}
	s, _ := newOpenSSHIntegration(t, f.addr, hooks)
	target := sshFixtureTarget(f.addr)
	seedSSHFixtureTrust(t, s, target, f.key)
	identityDir := t.TempDir()
	target.IdentityFiles = []string{filepath.Join(identityDir, "identity-a")}
	open := func(target conn.ConnectionTarget) net.Conn {
		issued := issueStreamTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "fixture"},
		})
		return openTestStream(t, s, conn.StreamKindExec, issued.Ticket)
	}
	first := open(target)
	select {
	case <-waiting:
	case <-time.After(5 * time.Second):
		t.Fatal("initial OpenSSH process did not request a transport")
	}
	second := open(target)
	close(dialNow)
	readSuccessfulOpenSSHExec(t, first)
	readSuccessfulOpenSSHExec(t, second)
	if count := dials.Load(); count != 1 {
		t.Fatalf("concurrent children opened %d transports for one master", count)
	}
	other := target
	other.IdentityFiles = []string{filepath.Join(identityDir, "identity-b")}
	readSuccessfulOpenSSHExec(t, open(other))
	readSuccessfulOpenSSHExec(t, open(target))
	if count := dials.Load(); count != 2 {
		t.Fatalf("changing only the identity file resulted in %d transports, want 2", count)
	}
}

func TestOpenSSHNonInteractiveReportsFailureAndExit(t *testing.T) {
	f := newPTYSSHFixture(t, "a-password", nil)
	s, _ := newOpenSSHIntegration(t, f.addr, Hooks{})
	events := subscribeStreamEvents(t, s)
	target := sshFixtureTarget(f.addr)
	interactive := false

	check := func(want conn.ErrorCode) {
		t.Helper()
		issued := issueStreamTicket(t, s, conn.TicketRequest{
			Kind: conn.StreamKindExec, Target: target, Interactive: &interactive,
			Exec: &conn.ExecTicketOptions{Command: "fixture"},
		})
		wire := openTestStream(t, s, conn.StreamKindExec, issued.Ticket)
		readExecPreamble(t, wire)
		for {
			kind, data, err := frame.Read(wire)
			if err != nil {
				t.Fatal(err)
			}
			if kind == conn.ExecFrameExit {
				exit := decodeHTTPContract[conn.ExecExitPayload](t, data)
				if exit.ExitCode != nil || exit.Error == nil || exit.Error.Code != want {
					t.Fatalf("SSH exit = %+v", exit)
				}
				break
			}
		}
		failed := waitForOpenSSHState(t, events, issued.SessionID, conn.SessionStateFailed)
		if failed.Error == nil || failed.Error.Code != want {
			t.Fatalf("failed event = %+v, want %s", failed.Error, want)
		}
		closed := waitForOpenSSHState(t, events, issued.SessionID, conn.SessionStateClosed)
		if closed.ExitCode == nil || *closed.ExitCode != 255 {
			t.Fatalf("closed event missing OpenSSH exit status: %+v", closed)
		}
	}
	check(conn.ErrCodeHostKeyUnknown)
	seedSSHFixtureTrust(t, s, target, f.key)
	check(conn.ErrCodeAuthRequired)
}

func TestHostedOpenSSHPTYNonInteractiveAuthFailureOnStream(t *testing.T) {
	f := newPTYSSHFixture(t, "a-password", nil)
	s, _ := newOpenSSHIntegration(t, f.addr, Hooks{})
	target := sshFixtureTarget(f.addr)
	seedSSHFixtureTrust(t, s, target, f.key)
	interactive := false
	issued := issueStreamTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: target, Interactive: &interactive,
	})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	readOpenSSHPTYStart(t, wire, false)
	readPTYError(t, wire, conn.ErrCodeAuthRequired)
	assertHostedEOF(t, wire)
}

type observedTransport struct {
	net.Conn
	closed *atomic.Bool
}

func (c observedTransport) Close() error {
	err := c.Conn.Close()
	c.closed.Store(true)
	return err
}

func TestOpenSSHServiceCloseReapsDetachedPTY(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	var transportClosed atomic.Bool
	hooks := Hooks{DialTCP: func(ctx context.Context, network, address string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		var dialer net.Dialer
		wire, err := dialer.DialContext(ctx, network, address)
		if err != nil {
			return nil, bypass.Bound{}, err
		}
		return observedTransport{wire, &transportClosed}, bypass.Bound{}, nil
	}}
	s, _ := newOpenSSHIntegration(t, f.addr, hooks)
	target := sshFixtureTarget(f.addr)
	seedSSHFixtureTrust(t, s, target, f.key)
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	start := readOpenSSHPTYStartSession(t, wire, false)
	id := start.PTYSessionID
	physical := s.hooks.PTYHost.Lookup(id)
	if physical == nil {
		t.Fatal("missing hosted OpenSSH PTY")
	}
	readPTYFixtureText(t, wire, ptyGreeting)
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	s.Close()
	select {
	case <-physical.Done():
	default:
		t.Fatal("Service.Close returned before the detached shell was reaped")
	}
	s.mu.Lock()
	active := len(s.helpers)
	s.mu.Unlock()
	if !transportClosed.Load() || active != 0 || s.hooks.PTYHost.Lookup(id) != nil {
		t.Fatalf("Service.Close: transport closed = %v, helper grants = %d, PTY still present = %v",
			transportClosed.Load(), active, s.hooks.PTYHost.Lookup(id) != nil)
	}
}
