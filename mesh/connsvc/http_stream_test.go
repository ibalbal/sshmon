package connsvc

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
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

	if _, err := fmt.Fprintf(wire, "GET /v1/conn/stream/%s?ticket=%s HTTP/1.1\r\nHost: %s\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\n\r\n", kind, url.QueryEscape(ticket), addr); err != nil {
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
	if response.Header.Get("Upgrade") != "sshmon-bridge" || response.Header.Get("Connection") != "Upgrade" {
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
			Target: conn.Target{Host: "192.0.2.1", Username: "test", SSHConfigAlias: "test"},
			Kind:   kind,
		}
		if kind == conn.StreamKindExec {
			req.Exec = &conn.ExecTicketOptions{Command: "printf test"}
		}
		res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req))
		assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeOpenSSHRequired)
	}
}

func TestHTTPStreamTicketsSelectPoolLanes(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	target := conn.Target{Host: "192.0.2.1", Username: "lanes"}
	for _, test := range []struct {
		kind conn.StreamKind
		lane conn.Lane
	}{
		{conn.StreamKindPTY, conn.LaneInteractive},
		{conn.StreamKindExec, conn.LaneBulk},
		{conn.StreamKindMonitor, conn.LaneBulk},
		{conn.StreamKindSFTP, conn.LaneBulk},
	} {
		t.Run(string(test.kind), func(t *testing.T) {
			req := conn.TicketRequest{Kind: test.kind, Target: target}
			if test.kind == conn.StreamKindExec {
				req.Exec = &conn.ExecTicketOptions{Command: "true"}
			}
			ticket := issueStreamTicket(t, s, req)
			issued, err := s.consume(ticket.Ticket, test.kind)
			if err != nil {
				t.Fatal(err)
			}
			if issued.lane != test.lane {
				t.Fatalf("ticket lane = %q, want %q", issued.lane, test.lane)
			}
		})
	}
}
