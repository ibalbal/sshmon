package connsvc

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type bufferedTestStream struct {
	net.Conn
	reader *bufio.Reader
}

func (s *bufferedTestStream) Read(p []byte) (int, error) {
	return s.reader.Read(p)
}

// openTestStream upgrades a real HTTP socket and retains any stream bytes
// buffered alongside the response headers.
func openTestStream(t *testing.T, s *Service, kind conn.StreamKind, ticket string) net.Conn {
	t.Helper()
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	addr := server.Listener.Addr().String()
	wire, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = wire.Close() })
	if err := wire.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}

	if _, err := fmt.Fprintf(wire, "GET /v1/conn/stream/%s?ticket=%s HTTP/1.1\r\nHost: %s\r\nAirTTY-Protocol: %s\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\n\r\n", kind, url.QueryEscape(ticket), addr, proto.ControlProtocolVersion); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(wire)
	response, err := http.ReadResponse(reader, &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusSwitchingProtocols {
		raw, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		_ = response.Body.Close()
		t.Fatalf("stream upgrade returned %s: %s", response.Status, raw)
	}
	if response.Header.Get("AirTTY-Instance") != s.events.epoch || response.Header.Get("Upgrade") != "sshmon-bridge" || response.Header.Get("Connection") != "Upgrade" {
		t.Fatalf("unexpected stream upgrade headers: %v", response.Header)
	}
	return &bufferedTestStream{Conn: wire, reader: reader}
}

func TestHTTPStreamTickets(t *testing.T) {
	f := newPTYSSHFixture(t, "", new(uint32))
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	now := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)
	var elapsed atomic.Int64
	s.now = func() time.Time { return now.Add(time.Duration(elapsed.Load())) }
	issue := func() conn.TicketResponse {
		return issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	}
	invalid := func(kind conn.StreamKind, ticket string, upgrade bool) {
		t.Helper()
		path := fmt.Sprintf("/v1/conn/stream/%s?ticket=%s", kind, url.QueryEscape(ticket))
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
		if upgrade {
			req.Header.Set("Connection", "Upgrade")
			req.Header.Set("Upgrade", "sshmon-bridge")
		}
		res := httptest.NewRecorder()
		s.Handler().ServeHTTP(res, req)
		assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeInvalidRequest)
	}

	golden := httpGolden[conn.StreamParameters](t, "stream.request")
	invalid(golden.Kind, golden.Ticket, true)
	invalid(golden.Kind, "", true)
	issued := issue()
	invalid(conn.StreamKindExec, issued.Ticket, true)
	invalid(golden.Kind, issued.Ticket, false)
	wire := openTestStream(t, s, golden.Kind, issued.Ticket)
	readSSHPTYStart(t, wire)
	_ = wire.Close()
	invalid(golden.Kind, issued.Ticket, true)

	issued = issue()
	elapsed.Store(int64(ticketTTL))
	invalid(golden.Kind, issued.Ticket, true)
}

type streamOpenSSHResolver struct{}

func (streamOpenSSHResolver) Resolve(context.Context, string, string) (conn.SSHConfigResult, error) {
	return conn.SSHConfigResult{GSSAPIAuthentication: true}, nil
}

func TestHTTPStreamTicketRequiresOpenSSH(t *testing.T) {
	s := newHTTPContractService(t, Hooks{
		Caps:      conn.PlatformCaps{OpenSSH: true},
		SSHConfig: streamOpenSSHResolver{},
	})
	for _, kind := range []conn.StreamKind{conn.StreamKindPTY, conn.StreamKindExec, conn.StreamKindMonitor, conn.StreamKindSFTP} {
		req := conn.TicketRequest{
			Target: conn.ConnectionTarget{Host: "192.0.2.1", Username: "test", SSHConfigAlias: "test"},
			Kind:   kind,
		}
		if kind == conn.StreamKindExec {
			req.Exec = &conn.ExecTicketOptions{Command: "printf test"}
		}
		res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req))
		assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeOpenSSHRequired)
	}
}

func TestHTTPStreamTicketsShareSSHConnection(t *testing.T) {
	t.Run("trusted host", func(t *testing.T) { testHTTPStreamTicketsShareSSHConnection(t, true) })
	t.Run("unknown host", func(t *testing.T) { testHTTPStreamTicketsShareSSHConnection(t, false) })
}

func testHTTPStreamTicketsShareSSHConnection(t *testing.T, trusted bool) {
	t.Helper()
	const password = "shared-connection-password"
	var dials, authentications atomic.Int32
	addr, key, _ := startAuxiliarySSHServerWithConfig(t, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, supplied []byte) (*ssh.Permissions, error) {
			authentications.Add(1)
			if string(supplied) != password {
				return nil, errors.New("fixture password rejected")
			}
			return nil, nil
		},
	}, serveAuxiliarySSHChannel)
	s := newHTTPContractService(t, Hooks{
		Caps: conn.PlatformCaps{BypassTUN: true},
		DialTCP: func(ctx context.Context, network, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			dials.Add(1)
			var dialer net.Dialer
			wire, err := dialer.DialContext(ctx, network, addr)
			return wire, bypass.Bound{Index: 1, Name: "en0"}, err
		},
	})
	target := conn.ConnectionTarget{
		Host: "fixture.example", Port: 22, Username: "fixture", AuthMethod: "password", BypassOverride: proto.BypassOn,
	}
	target.ServerID = "shared"
	if trusted {
		if err := s.trust.Accept(target.Host, target.Port, key, false); err != nil {
			t.Fatal(err)
		}
	}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{Password: password}}, func(p conn.Prompt) conn.PromptRespondRequest {
		if p.Kind != sshcore.PromptHostKeyUnknown || p.Fingerprint != ssh.FingerprintSHA256(key) {
			t.Errorf("unexpected prompt: %s", p.Kind)
		}
		return conn.PromptRespondRequest{Accepted: true}
	})
	events := subscribeStreamEvents(t, s)
	requests := []conn.TicketRequest{
		{Kind: conn.StreamKindPTY, Target: target},
		{Kind: conn.StreamKindSFTP, Target: target},
		{Kind: conn.StreamKindMonitor, Target: target, Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"}},
		{Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "exec held open"}},
	}
	streams := make(map[conn.StreamKind]net.Conn, len(requests))
	sessions := make(map[string]conn.StreamKind, len(requests))
	first := issuePullTicket(t, s, requests[0])
	sessions[first.SessionID] = requests[0].Kind
	streams[requests[0].Kind] = openTestStream(t, s, requests[0].Kind, first.Ticket)
	awaitSharedSSHStreams(t, s, events, map[string]conn.StreamKind{first.SessionID: requests[0].Kind})
	borrowed := make(map[string]conn.StreamKind, len(requests)-1)
	for _, req := range requests[1:] {
		ticket := issuePullTicket(t, s, req)
		sessions[ticket.SessionID] = req.Kind
		borrowed[ticket.SessionID] = req.Kind
		streams[req.Kind] = openTestStream(t, s, req.Kind, ticket.Ticket)
	}
	awaitSharedSSHStreams(t, s, events, borrowed)

	var shared <-chan struct{}
	for id, kind := range sessions {
		_, pc := s.sessionSSH(id)
		if pc == nil || pc.Client() == nil || shared != nil && shared != pc.Done() {
			t.Fatalf("stream %s did not use the shared SSH client", kind)
		}
		shared = pc.Done()
	}
	if count := s.pool.ActiveCount(); count != 1 || dials.Load() != 1 || authentications.Load() != 1 {
		t.Fatalf("pool entries=%d, dials=%d, authentications=%d, want one each", count, dials.Load(), authentications.Load())
	}

	readSSHPTYStart(t, streams[conn.StreamKindPTY])
	fileWire := streams[conn.StreamKindSFTP]
	client, err := sftp.NewClientPipe(fileWire, fileWire)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	monitor := bufio.NewReader(streams[conn.StreamKindMonitor])
	readMonitorTestLine(t, monitor) // Initial route.
	if got := string(readMonitorTestLine(t, monitor)); got != `{"kind":"basic"}` {
		t.Fatalf("monitor sample = %s", got)
	}
	exec := streams[conn.StreamKindExec]
	readStreamFrame(t, exec, conn.ExecFrameRoute)
	if got := string(readStreamFrame(t, exec, conn.ExecFrameStdout)); got != "exec held open\n" {
		t.Fatalf("exec output = %q", got)
	}
	t.Logf("PTY, SFTP, monitor and exec shared one pooled SSH client (dials=%d, authentications=%d)", dials.Load(), authentications.Load())
}

func awaitSharedSSHStreams(t *testing.T, s *Service, events *eventTestStream, sessions map[string]conn.StreamKind) {
	t.Helper()
	connected := make(map[string]bool, len(sessions))

	for len(connected) < len(sessions) {
		event := events.next(t)
		switch event.kind {
		case conn.SSEEventPrompt, conn.SSEEventPromptClosed:
			t.Fatal("private prompt in public stream")
		case conn.SSEEventState:
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.State == conn.SessionStateFailed || state.State == conn.SessionStateClosed {
				t.Fatalf("stream %s finished during shared open: %+v", sessions[state.SessionID], state)
			}
			if state.State == conn.SessionStateConnected && sessions[state.SessionID] != "" {
				connected[state.SessionID] = true
			}
		}
	}
}
