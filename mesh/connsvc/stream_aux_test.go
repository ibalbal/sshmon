package connsvc

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestSSHExecStream(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "test exec"},
	})
	wire := openTestStream(t, s, conn.StreamKindExec, issued.Ticket)
	raw := readExecPreamble(t, wire)
	route := decodeHTTPContract[conn.RouteInfo](t, raw)
	assertAuxiliaryRoute(t, "stream.exec.route", route, raw)

	var stdout, stderr strings.Builder
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		switch kind {
		case conn.ExecFrameStdout:
			stdout.Write(payload)
		case conn.ExecFrameStderr:
			stderr.Write(payload)
		case conn.ExecFrameExit:
			exit := decodeHTTPContract[conn.ExecExitPayload](t, payload)
			if exit.ExitCode == nil || *exit.ExitCode != 0 || exit.Error != nil || stdout.String() != "test exec\n" || stderr.String() != "test stderr\n" {
				t.Fatalf("exec exit = %+v, stdout = %q, stderr = %q", exit, stdout.String(), stderr.String())
			}
			assertHostedEOF(t, wire)
			return
		default:
			t.Fatalf("unexpected exec frame type %d", kind)
		}
	}
}

func TestSSHMonitorStream(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic", SlowScript: "monitor detail"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	lines := bufio.NewReader(wire)
	raw := readMonitorPreamble(t, lines)
	route := decodeHTTPContract[conn.MonitorRouteMessage](t, raw)
	if route.Kind != conn.MonitorKindRoute {
		t.Fatalf("first message = %+v, want route", route)
	}
	assertAuxiliaryRoute(t, "stream.monitor.route", route.Route, raw)
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"basic"}` {
		t.Fatalf("basic collector line = %s", got)
	}
	if _, err := io.WriteString(wire, "DeTaIl\n"); err != nil {
		t.Fatal(err)
	}
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"detail"}` {
		t.Fatalf("detail collector line = %s", got)
	}
	res := requestHTTP(t, s, http.MethodPost, "sessions/"+issued.SessionID+"/close", nil)
	if closed := assertHTTPGolden[conn.SessionCloseResponse](t, res, http.StatusOK, "sessions.close"); !closed.Closed {
		t.Fatal("close did not close monitor stream")
	}
	assertHostedEOF(t, wire)
}

func TestSSHMonitorReconnectsOnSameStream(t *testing.T) {
	s, target, accepted := newAuxiliarySSHService(t)
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	lines := bufio.NewReader(wire)
	firstRaw := readMonitorPreamble(t, lines)
	first := decodeHTTPContract[conn.MonitorRouteMessage](t, firstRaw)
	readMonitorTestLine(t, lines)
	select {
	case raw := <-accepted:
		_ = raw.Close()
	case <-time.After(5 * time.Second):
		t.Fatal("missing accepted SSH connection")
	}
	second := decodeHTTPContract[conn.MonitorRouteMessage](t, readMonitorTestLine(t, lines))
	if second.Kind != conn.MonitorKindRoute || !second.Route.ObservedAt.After(first.Route.ObservedAt) {
		t.Fatalf("route after reconnect = %+v, starting route = %+v", second, first)
	}
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"basic"}` {
		t.Fatalf("collector did not restart after reconnect: %s", got)
	}
	var attempted bool
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventState {
			continue
		}
		state := decodeHTTPContract[conn.StateEvent](t, event.data)
		if state.SessionID != issued.SessionID {
			continue
		}
		if state.State == conn.SessionStateReconnecting {
			attempted = true
		}
		if attempted && state.State == conn.SessionStateConnected {
			return
		}
		if state.State == conn.SessionStateFailed || state.State == conn.SessionStateClosed {
			t.Fatalf("monitor failed to reconnect: %+v", state)
		}
	}
}

func TestPeerMonitorOffloadAndHotMigration(t *testing.T) {
	const peerID = "metrics-fixture"
	upgrade := make(chan struct{})
	var leg atomic.Int32
	peers := make(chan net.Conn, 2)
	s := newHTTPContractService(t, Hooks{
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Online: true, Direct: leg.Load() > 1, SupportsPeerMetrics: true}, id == peerID
		},
		OpenPeerStream: func(_ context.Context, id string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			if id != peerID || req.Kind != proto.StreamPeerMetrics {
				return nil, proto.StreamOpenResponse{}, errors.New("expected metrics peer stream")
			}
			client, server := net.Pipe()
			_ = server.SetDeadline(time.Now().Add(5 * time.Second))
			link := proto.RouteMeshRelay
			if leg.Add(1) > 1 {
				link = proto.RouteMeshDirect
			}
			peers <- server
			return client, proto.StreamOpenResponse{OK: true, RouteKind: link}, nil
		},
		WatchPeerStreamUpgrade: func(string, io.ReadWriteCloser) (<-chan struct{}, func()) {
			if leg.Load() == 1 {
				return upgrade, func() {}
			}
			return nil, func() {}
		},
	})
	prompts, stop := subscribeTestPrompts(t, s)
	defer stop()
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: conn.ConnectionTarget{PeerService: proto.PeerServiceHostSSH, PeerNodeID: peerID, Username: "fixture"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	lines := bufio.NewReader(wire)
	for _, kind := range []proto.RouteKind{proto.RouteMeshRelay, proto.RouteMeshDirect} {
		msg := decodeHTTPContract[conn.MonitorRouteMessage](t, readMonitorTestLine(t, lines))
		if msg.Route.Engine != proto.EngineNetd || msg.Route.Kind != kind || msg.Route.PeerService != proto.PeerServicePeer {
			t.Fatalf("peer route = %+v, want netd %s", msg, kind)
		}
		remote := <-peers
		t.Cleanup(func() { _ = remote.Close() })
		if _, err := io.WriteString(remote, "SM2\t{\"kind\":\"peer\"}\n"); err != nil {
			t.Fatal(err)
		}
		if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"peer"}` {
			t.Fatalf("peer sample = %s", got)
		}
		if kind == proto.RouteMeshRelay {
			close(upgrade)
		}
	}
	if err := wire.Close(); err != nil {
		t.Fatal(err)
	}
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventState {
			continue
		}
		state := decodeHTTPContract[conn.StateEvent](t, event.data)
		if state.State == conn.SessionStateReconnecting || state.State == conn.SessionStateFailed {
			t.Fatalf("peer monitor emitted unexpected state: %+v", state)
		}
		if state.State == conn.SessionStateClosed {
			if len(prompts) != 0 {
				t.Fatal("netd offload requested local credentials")
			}
			return
		}
	}
}

func TestSSHSFTPStream(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: target})
	wire := openTestStream(t, s, conn.StreamKindSFTP, issued.Ticket)
	client, err := sftp.NewClientPipe(wire, wire)
	if err != nil {
		t.Fatal(err) // A framed rather than raw byte stream fails SFTP initialization.
	}
	defer client.Close()

	const payload = "round trip through the SSH subsystem"
	remote, err := client.Create("fixture.txt")
	if err != nil {
		t.Fatal(err)
	}
	_, writeErr := io.WriteString(remote, payload)
	if err := errors.Join(writeErr, remote.Close()); err != nil {
		t.Fatal(err)
	}
	remote, err = client.Open("fixture.txt")
	if err != nil {
		t.Fatal(err)
	}
	got, readErr := io.ReadAll(remote)
	if err := errors.Join(readErr, remote.Close()); err != nil || string(got) != payload {
		t.Fatalf("SFTP read %q: %v", got, err)
	}
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventRoute {
			continue
		}
		update := decodeHTTPContract[conn.RouteEvent](t, event.data)
		if update.SessionID == issued.SessionID {
			if err := update.Route.Validate(); err != nil || update.Route.Engine != proto.EngineSSHCore {
				t.Fatalf("SFTP route event = %+v: %v", update, err)
			}
			break
		}
	}
}

func requestAuxiliaryTicket(t *testing.T, s *Service, req conn.TicketRequest) conn.TicketResponse {
	t.Helper()
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req))
	if res.Code != http.StatusOK {
		t.Fatalf("ticket status = %d: %s", res.Code, res.Body)
	}
	return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
}

func assertAuxiliaryRoute(t *testing.T, golden string, route conn.RouteInfo, raw []byte) {
	t.Helper()
	if !matchesHTTPShape(decodeHTTPContract[any](t, raw), httpGolden[any](t, golden)) {
		t.Fatalf("%s route payload does not match golden shape: %s", golden, raw)
	}
	if err := route.Validate(); err != nil {
		t.Fatal(err)
	}
	if route.Kind != proto.RouteDirect || route.Engine != proto.EngineSSHCore || route.RTTms < 0 ||
		!route.BypassTUN || route.Interface != "en0" || route.ObservedAt.IsZero() {
		t.Fatalf("unexpected route: %+v", route)
	}
}

func readMonitorTestLine(t *testing.T, lines *bufio.Reader) []byte {
	t.Helper()
	line, err := lines.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	value, ok := strings.CutPrefix(line, "SM2\t")
	if !ok {
		t.Fatalf("monitor line missing SM2 prefix: %q", line)
	}
	return []byte(strings.TrimSuffix(value, "\n"))
}

func newAuxiliarySSHService(t *testing.T) (*Service, conn.ConnectionTarget, <-chan net.Conn) {
	t.Helper()
	addr, key, accepted := startAuxiliarySSHServer(t)
	target := conn.ConnectionTarget{Host: "fixture.example", Port: 22, Username: "fixture", BypassOverride: proto.BypassOn}
	s := newHTTPContractService(t, Hooks{
		Caps: conn.PlatformCaps{BypassTUN: true},
		DialTCP: func(ctx context.Context, network, _ string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			if !opts.SSHTransport || !opts.Bypass {
				t.Errorf("SSH transport dial options = %+v", opts)
			}
			var dialer net.Dialer
			c, err := dialer.DialContext(ctx, network, addr)
			return c, bypass.Bound{Index: 1, Name: "en0"}, err
		},
	})
	if err := s.trust.Accept(target.Host, target.Port, key, false); err != nil {
		t.Fatal(err)
	}
	return s, target, accepted
}

func startAuxiliarySSHServer(t *testing.T) (string, ssh.PublicKey, <-chan net.Conn) {
	t.Helper()
	return startAuxiliarySSHServerWithHandler(t, serveAuxiliarySSHChannel)
}

func startAuxiliarySSHServerWithHandler(t *testing.T, handle func(ssh.Channel, <-chan *ssh.Request)) (string, ssh.PublicKey, <-chan net.Conn) {
	t.Helper()
	return startAuxiliarySSHServerWithConfig(t, &ssh.ServerConfig{NoClientAuth: true}, handle)
}

func startAuxiliarySSHServerWithConfig(t *testing.T, config *ssh.ServerConfig, handle func(ssh.Channel, <-chan *ssh.Request)) (string, ssh.PublicKey, <-chan net.Conn) {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	config.AddHostKey(signer)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var work sync.WaitGroup
	accepted := make(chan net.Conn, 8)
	work.Add(1)
	go func() {
		defer work.Done()
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			select {
			case accepted <- raw:
			default:
			}
			work.Add(1)
			go func() {
				defer work.Done()
				serveAuxiliarySSHConn(raw, config, handle)
			}()
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		work.Wait()
	})
	return listener.Addr().String(), signer.PublicKey(), accepted
}

func serveAuxiliarySSHConn(raw net.Conn, config *ssh.ServerConfig, handle func(ssh.Channel, <-chan *ssh.Request)) {
	defer raw.Close()
	client, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	defer client.Close()
	go ssh.DiscardRequests(requests)
	for ch := range channels {
		if handle == nil && ch.ChannelType() == "direct-tcpip" {
			if c, r, err := ch.Accept(); err == nil {
				go ssh.DiscardRequests(r)
				go func() { defer c.Close(); io.Copy(c, c) }()
			}
			continue
		}
		if handle == nil || ch.ChannelType() != "session" {
			_ = ch.Reject(ssh.UnknownChannelType, "expected SSH session channel")
			continue
		}
		channel, requests, err := ch.Accept()
		if err == nil {
			go handle(channel, requests)
		}
	}
}

func serveAuxiliarySSHChannel(channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	for request := range requests {
		switch request.Type {
		case "pty-req":
			_ = request.Reply(true, nil)
		case "shell":
			_ = request.Reply(true, nil)
			_, _ = io.WriteString(channel, ptyGreeting)
			ssh.DiscardRequests(requests)
			return
		case "subsystem":
			var payload struct{ Name string }
			if err := ssh.Unmarshal(request.Payload, &payload); err != nil || payload.Name != "sftp" {
				_ = request.Reply(false, nil)
				continue
			}
			_ = request.Reply(true, nil)
			host := sftp.NewRequestServer(channel, sftp.InMemHandler())
			_ = host.Serve()
			_ = host.Close()
			return
		case "exec":
			_ = request.Reply(true, nil)
			script, _ := io.ReadAll(channel)
			switch strings.TrimSpace(string(script)) {
			case "monitor basic":
				_, _ = io.WriteString(channel, "banner ignored\nSM2\t{\"kind\":\"basic\"}\n")
				ssh.DiscardRequests(requests)
			case "monitor detail":
				_, _ = io.WriteString(channel, "SM2\t{\"kind\":\"detail\"}\n")
			case "monitor reserved error":
				_, _ = io.WriteString(channel, "SM2\t"+`{"kind":"error","error":{"code":"policyDenied"},"kind":"basic"}`+"\n")
			case "exec output limit":
				_, _ = channel.Write(make([]byte, maxSSHExecOutputBytes+1))
			case "exec command timeout":
				ssh.DiscardRequests(requests)
			case "exec held open":
				_, _ = io.WriteString(channel, "exec held open\n")
				ssh.DiscardRequests(requests)
			default:
				_, _ = channel.Write(script)
				_, _ = io.WriteString(channel.Stderr(), "test stderr\n")
			}
			_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{}))
			return
		default:
			_ = request.Reply(false, nil)
		}
	}
}

func readExecPreamble(t *testing.T, wire io.Reader) []byte {
	t.Helper()
	return readStreamFrame(t, wire, conn.ExecFrameRoute)
}

func readMonitorPreamble(t *testing.T, lines *bufio.Reader) []byte {
	t.Helper()
	raw := readMonitorTestLine(t, lines)
	if route := decodeHTTPContract[conn.MonitorRouteMessage](t, raw); route.Kind != conn.MonitorKindRoute {
		t.Fatalf("monitor preamble line = %s, want the route", raw)
	}
	return raw
}
