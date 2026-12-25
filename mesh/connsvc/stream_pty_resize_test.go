package connsvc

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

type pipeStreamRecorder struct {
	*httptest.ResponseRecorder
	wire net.Conn
}

func (w pipeStreamRecorder) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	return w.wire, nil, nil
}

func TestSSHPTYUsesResizeReceivedDuringHandshake(t *testing.T) {
	fixture := newPTYSSHFixture(t, "", nil)
	dialStarted, releaseDial := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(releaseDial) })
	defer release()
	s := newHTTPContractService(t, Hooks{DialTCP: func(ctx context.Context, _, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		close(dialStarted)
		select {
		case <-releaseDial:
		case <-ctx.Done():
			return nil, bypass.Bound{}, ctx.Err()
		}
		var dialer net.Dialer
		wire, err := dialer.DialContext(ctx, "tcp", fixture.addr)
		return wire, bypass.Bound{}, err
	}})
	target := conn.ConnectionTarget{Host: "192.0.2.1", Port: 22, Username: "pty"}
	trustPTYFixture(t, s, target, fixture)
	ticket := issueStreamTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: target, PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24},
	})

	server, client := net.Pipe()
	defer server.Close()
	defer client.Close()
	if err := client.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/pty?ticket="+ticket.Ticket, nil)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	go s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), server}, req)

	reader := bufio.NewReader(client)
	response, err := http.ReadResponse(reader, req)
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("stream upgrade: %s", response.Status)
	}
	select {
	case <-dialStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("SSH handshake did not begin")
	}

	writer := frame.NewWriter(client)
	if err := writer.WriteResize(140, 40); err != nil {
		t.Fatal(err)
	}
	// The pipe write of the next frame waits for the input loop to process
	// the previous one, so the resize is recorded before dialing resumes.
	if err := writer.WritePing(); err != nil {
		t.Fatal(err)
	}
	release()
	readStreamFrame(t, reader, proto.PTYFrameControl) // session
	readStreamFrame(t, reader, proto.PTYFrameControl) // route
	checkPTYOutputSize(t, reader, 140, 40, 0)
	checkPTYOutputGenExact(t, reader, 1, 0)
	if greeting := readStreamFrame(t, reader, proto.PTYFrameData); string(greeting) != ptyGreeting {
		t.Fatalf("PTY greeting = %q, want %q", greeting, ptyGreeting)
	}

	select {
	case initialSize := <-fixture.starts:
		if initialSize != [2]uint32{140, 40} {
			t.Fatalf("PTY request size = %v, want [140 40]", initialSize)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("SSH server received no PTY request")
	}
}

func TestSSHPTYNormalizesOneColTicketAndIgnoresOneColHandshakeResize(t *testing.T) {
	fixture := newPTYSSHFixture(t, "", nil)
	dialStarted, releaseDial := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(releaseDial) })
	defer release()
	s := newHTTPContractService(t, Hooks{DialTCP: func(ctx context.Context, _, _ string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
		close(dialStarted)
		select {
		case <-releaseDial:
		case <-ctx.Done():
			return nil, bypass.Bound{}, ctx.Err()
		}
		var dialer net.Dialer
		wire, err := dialer.DialContext(ctx, "tcp", fixture.addr)
		return wire, bypass.Bound{}, err
	}})
	target := conn.ConnectionTarget{Host: "192.0.2.1", Port: 22, Username: "pty"}
	trustPTYFixture(t, s, target, fixture)
	// Ticket requests 1 col (below the >=2 minimum): must normalize to 80x24.
	ticket := issueStreamTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: target, PTY: &conn.PTYTicketOptions{Cols: 1, Rows: 24},
	})

	server, client := net.Pipe()
	defer server.Close()
	defer client.Close()
	if err := client.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/pty?ticket="+ticket.Ticket, nil)
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	go s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), server}, req)

	reader := bufio.NewReader(client)
	response, err := http.ReadResponse(reader, req)
	if err != nil || response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("stream upgrade: %v %v", response, err)
	}
	select {
	case <-dialStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("SSH handshake did not begin")
	}

	writer := frame.NewWriter(client)
	if err := writer.WriteResize(1, 24); err != nil {
		t.Fatal(err)
	}
	if err := writer.WritePing(); err != nil {
		t.Fatal(err)
	}
	release()
	readStreamFrame(t, reader, proto.PTYFrameControl) // session
	readStreamFrame(t, reader, proto.PTYFrameControl) // route
	checkPTYOutputSize(t, reader, 80, 24, 0)
	checkPTYOutputGenExact(t, reader, 1, 0)
	if greeting := readStreamFrame(t, reader, proto.PTYFrameData); string(greeting) != ptyGreeting {
		t.Fatalf("PTY greeting = %q, want %q", greeting, ptyGreeting)
	}
	select {
	case initialSize := <-fixture.starts:
		if initialSize != [2]uint32{80, 24} {
			t.Fatalf("PTY request size = %v, want [80 24]", initialSize)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("SSH server received no PTY request")
	}
}
