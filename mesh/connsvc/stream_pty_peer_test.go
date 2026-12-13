package connsvc

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestPeerPTYResumesOnSameStream(t *testing.T) {
	for _, migration := range []string{"interrupted transport", "relay upgrade"} {
		t.Run(migration, func(t *testing.T) {
			testPeerPTYResume(t, migration == "relay upgrade")
		})
	}
}

func testPeerPTYResume(t *testing.T, hotMigration bool) {
	first, firstPeer := peerPTYPipe(t)
	second, secondPeer := peerPTYPipe(t)
	upgrades := make(chan struct{})
	opens := make(chan proto.StreamOpenRequest, 4)
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			opens <- req
			if req.AttachMode == proto.PTYAttachCreate {
				return first, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay}, nil
			}
			return second, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Resumed: true, CurrentOffset: req.ResumeOffset}, nil
		},
		WatchPeerStreamUpgrade: func(_ string, peer io.ReadWriteCloser) (<-chan struct{}, func()) {
			if peer == first {
				return upgrades, nil
			}
			return nil, nil
		},
	})

	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if start.Type != conn.PTYControlTypeSession || start.PTYSessionID != ticket.SessionID || start.Resumed {
		t.Fatalf("initial PTY control %+v", start)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
	expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnected)
	initial := nextPeerOpen(t, opens)
	if initial.Kind != proto.StreamPeerPTY || initial.AttachMode != proto.PTYAttachCreate || initial.SessionID != ticket.SessionID || initial.ClientInstanceID == "" || initial.Env["COLORTERM"] != "truecolor" {
		t.Fatalf("initial PEER_PTY request %+v", initial)
	}

	assertPTYPeerData(t, firstPeer, wire, "before")
	if err := frame.NewWriter(wire).WriteResize(93, 31); err != nil {
		t.Fatal(err)
	}
	kind, _, err := frame.Read(firstPeer)
	if err != nil || kind != proto.PTYFrameResize {
		t.Fatalf("peer input: kind %d, error %v", kind, err)
	}
	assertPeerPTYCloseDenied(t, wire, firstPeer)
	if hotMigration {
		close(upgrades)
	} else {
		_ = firstPeer.Close()
	}

	resume := nextPeerOpen(t, opens)
	if resume.AttachMode != proto.PTYAttachAttach || resume.SessionID != initial.SessionID || resume.ClientInstanceID != initial.ClientInstanceID ||
		resume.ResumeOffset != uint64(len("before")) || resume.Cols != 93 || resume.Rows != 31 {
		t.Fatalf("PEER_PTY resume request %+v", resume)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	ev := events.next(t)
	if ev.kind != conn.SSEEventRoute {
		t.Fatalf("expected route event on peer resume, got %s", ev.kind)
	}
	route := decodeHTTPContract[conn.RouteEvent](t, ev.data)
	if route.SessionID != ticket.SessionID || route.Route.Kind != proto.RouteMeshDirect {
		t.Fatalf("wrong resumed route event: %+v", route)
	}
	assertPTYPeerData(t, secondPeer, wire, "after")
	if err := frame.NewWriter(secondPeer).WriteExit(0); err != nil {
		t.Fatal(err)
	}
	kind, _, err = frame.Read(wire)
	if err != nil || kind != proto.PTYFrameExit {
		t.Fatalf("PTY exit: kind %d, error %v", kind, err)
	}
	closed := expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateClosed)
	if closed.ExitCode == nil || *closed.ExitCode != 0 {
		t.Fatalf("closed state %+v", closed)
	}
	assertHostedEOF(t, wire)
}

func assertPeerPTYCloseDenied(t *testing.T, wire, peer net.Conn) {
	t.Helper()
	if err := frame.NewWriter(wire).WriteClose(); err != nil {
		t.Fatal(err)
	}
	_ = readStreamFrame(t, peer, proto.PTYFrameClose)
	denial := proto.PTYControlPayload{
		Type: proto.PTYControlDenied, ControllerID: 7, ControllerDeviceName: "Other Mac",
		Reason: "attachment is in observer mode", YourRole: proto.PTYRoleObserver,
	}
	if err := frame.NewWriter(peer).WriteControlJSON(denial); err != nil {
		t.Fatal(err)
	}
	got := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if got.Type != denial.Type || got.ControllerID != denial.ControllerID ||
		got.ControllerDeviceName != denial.ControllerDeviceName || got.Reason != denial.Reason || got.YourRole != denial.YourRole {
		t.Fatalf("denied close control = %+v, want %+v", got, denial)
	}
}

func TestPeerPTYRecoveryWindowPublishesFailed(t *testing.T) {
	local, client := peerPTYPipe(t)
	first, firstPeer := peerPTYPipe(t)
	initial := true
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			if initial {
				initial = false
				return first, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay}, nil
			}
			<-ctx.Done()
			return nil, proto.StreamOpenResponse{}, ctx.Err()
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	entry, err := s.consume(ticket.Ticket, conn.StreamKindPTY)
	if err != nil {
		t.Fatal(err)
	}
	_, events := s.events.subscribe(eventCursor{})
	defer s.events.disconnect(events)
	st := &activeStream{service: s, ticket: entry, wire: local, ctx: context.Background()}
	st.preparePTYWire()
	ctx, cancel := context.WithCancelCause(st.ctx)
	defer cancel(nil)
	bridge := &peerPTYBridge{
		ctx: ctx, cancel: cancel, st: st, writer: frame.NewWriter(st.wire), peerID: "peer",
		req:     proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: ticket.SessionID, ClientInstanceID: ticket.SessionID},
		changed: make(chan struct{}, 1),
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer local.Close()
		exit, err := s.runPeerPTY(bridge, false, 20*time.Millisecond)
		st.finish(exit, err)
		st.writePTYEnd(exit, err)
	}()
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, client)
	checkPeerPTYRoute(t, client, proto.RouteMeshRelay)
	_ = firstPeer.Close()

	for _, state := range []conn.SessionState{conn.SessionStateConnected, conn.SessionStateFailed, conn.SessionStateClosed} {
		for {
			select {
			case event := <-events.queue:
				if event.kind != conn.SSEEventState {
					continue
				}
				got := decodeHTTPContract[conn.StateEvent](t, event.data)
				if got.SessionID != ticket.SessionID || got.State != state {
					t.Fatalf("state %+v, want %s", got, state)
				}
				if state == conn.SessionStateFailed && (got.Error == nil || got.Error.Code != conn.ErrCodeTimedOut) {
					t.Fatalf("unexpected failure %+v", got)
				}
			case <-time.After(5 * time.Second):
				t.Fatalf("no %s event received", state)
			}
			break
		}
	}
	readPTYError(t, client, conn.ErrCodeTimedOut)
	assertHostedEOF(t, client)
	<-done
}

func TestPeerPTYAdministrativeCloseReachesPeer(t *testing.T) {
	peer, remote := peerPTYPipe(t)
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return peer, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Role: proto.PTYRoleController}, nil
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	closed := requestHTTP(t, s, http.MethodPost, "sessions/"+ticket.SessionID+"/close", nil)
	if closed.Code != http.StatusOK {
		t.Fatalf("session close = %d, body %q", closed.Code, closed.Body.String())
	}
	kind, payload, err := frame.Read(remote)
	if err != nil || kind != proto.PTYFrameClose || len(payload) != 0 {
		t.Fatalf("expected peer close frame, got %d %q %v", kind, payload, err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	if _, _, err := frame.Read(wire); !errors.Is(err, io.EOF) {
		t.Fatalf("expected closed client stream, got %v", err)
	}
}

func TestPeerPTYClientDisconnectCancelsOpeningPeer(t *testing.T) {
	opening, cancelled := make(chan struct{}), make(chan struct{})
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			close(opening)
			<-ctx.Done()
			close(cancelled)
			return nil, proto.StreamOpenResponse{}, ctx.Err()
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	select {
	case <-opening:
	case <-time.After(time.Second):
		t.Fatal("peer open did not begin")
	}
	_ = wire.Close()
	select {
	case <-cancelled:
	case <-time.After(time.Second):
		t.Fatal("peer open was not cancelled after client EOF")
	}
}

func TestPeerPTYTransportDenialDoesNotResume(t *testing.T) {
	for _, operation := range []string{"read during migration", "write", "close write", "input stopped before denial"} {
		t.Run(operation, func(t *testing.T) {
			peer, remote := peerPTYPipe(t)
			revoked := time.Date(2026, 12, 9, 14, 30, 0, 0, time.UTC)
			denial := conn.APIError{
				Code: conn.ErrCodePolicyDenied, Stage: conn.StageRoute, Message: "peer access revoked",
				Reason: proto.DenyRevoked, Detail: &proto.DenyDetail{RevokedAt: &revoked},
			}
			stream := &deniedPeerPTYStream{Conn: peer, operation: operation, denial: denial, inputStopped: make(chan struct{})}
			upgrade := make(chan struct{})
			var opens atomic.Int32
			s := newPeerPTYService(t, Hooks{
				OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
					if opens.Add(1) != 1 {
						return nil, proto.StreamOpenResponse{}, denial
					}
					return stream, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay}, nil
				},
				WatchPeerStreamUpgrade: func(string, io.ReadWriteCloser) (<-chan struct{}, func()) {
					return upgrade, nil
				},
			})
			server := httptest.NewServer(s.Handler())
			t.Cleanup(server.Close)
			events := openEventTestStream(t, server)
			ticket := issuePeerPTYTicket(t, s)
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
			checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
			expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnecting)
			expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnected)

			if err := wire.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
				t.Fatal(err)
			}
			switch operation {
			case "read during migration":
				close(upgrade)
			case "write":
				if err := frame.NewWriter(wire).WriteData([]byte("stdin")); err != nil {
					t.Fatal(err)
				}
			case "close write":
				if err := frame.NewWriter(wire).WriteDetach(); err != nil {
					t.Fatal(err)
				}
			case "input stopped before denial":
				checkPeerPTYOutputAfterInputStopped(t, wire, remote, stream.inputStopped)
			}
			if got := readPTYError(t, wire, conn.ErrCodePolicyDenied); !reflect.DeepEqual(got, denial) {
				t.Fatalf("PTY error = %+v, want %+v", got, denial)
			}
			if _, _, err := frame.Read(wire); !errors.Is(err, io.EOF) {
				t.Fatalf("expected HTTP stream EOF after denial, got %v", err)
			}
			failed := expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateFailed)
			if failed.Error == nil || !reflect.DeepEqual(*failed.Error, denial) {
				t.Fatalf("unexpected failure %+v, want %+v", failed.Error, denial)
			}
			expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateClosed)
			if got := opens.Load(); got != 1 {
				t.Fatalf("opened %d peer streams, want 1", got)
			}
		})
	}
}

func checkPeerPTYOutputAfterInputStopped(t *testing.T, wire, remote net.Conn, stopped <-chan struct{}) {
	t.Helper()
	if err := frame.NewWriter(wire).WriteData([]byte("stdin")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("peer did not stop input")
	}
	assertPTYPeerData(t, remote, wire, "output before denial")
	_ = remote.Close()
}

func TestPeerPTYDetachWhenPeerStopsReading(t *testing.T) {
	peer, remote := peerPTYPipe(t)
	stream := &deniedPeerPTYStream{Conn: peer, operation: "stop on close write", inputStopped: make(chan struct{})}
	var opens atomic.Int32
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			if opens.Add(1) != 1 {
				return nil, proto.StreamOpenResponse{}, errors.New("detached PTY reopened")
			}
			return stream, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect}, nil
		},
	})
	events := subscribeStreamEvents(t, s)
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnecting)
	expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateConnected)

	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-stream.inputStopped:
	case <-time.After(time.Second):
		t.Fatal("peer did not stop input")
	}
	_ = remote.Close()
	expectPeerPTYState(t, events, ticket.SessionID, conn.SessionStateClosed)
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	if got := opens.Load(); got != 1 {
		t.Fatalf("opened %d peer streams, want 1", got)
	}
}

func TestPeerPTYSendsTerminalErrorWhenOpenFails(t *testing.T) {
	for _, denial := range []conn.APIError{
		{Code: conn.ErrCodePolicyDenied, Reason: proto.DenyNotPermitted, Stage: conn.StageRoute, Message: "peer access denied"},
		{Code: conn.ErrCodeInternal, Stage: conn.StageChannel, Message: "invalid response", Retryable: true},
	} {
		t.Run(string(denial.Code), func(t *testing.T) {
			s := newPeerPTYService(t, Hooks{
				OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
					return nil, proto.StreamOpenResponse{}, denial
				},
			})
			ticket := issuePeerPTYTicket(t, s)
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			if got := readPTYError(t, wire, denial.Code); got != denial {
				t.Fatalf("PTY error = %+v, want %+v", got, denial)
			}
			assertHostedEOF(t, wire)
		})
	}
}

func TestPeerPTYConvertsInternalDenialControl(t *testing.T) {
	peer, remote := peerPTYPipe(t)
	var opens atomic.Int32
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			opens.Add(1)
			return peer, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect}, nil
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	expiresAt := time.Date(2026, 12, 9, 14, 30, 0, 0, time.UTC)
	denial := proto.PTYDenialControl{
		Type:       proto.PTYControlTypeDenied,
		PeerDenial: proto.PeerDenial{DenyReason: proto.DenyExpired, DenyDetail: proto.DenyDetail{ExpiresAt: &expiresAt}},
	}
	if err := frame.NewWriter(remote).WriteControlJSON(denial); err != nil {
		t.Fatal(err)
	}
	got := readPTYError(t, wire, conn.ErrCodePolicyDenied)
	if got.Reason != proto.DenyExpired || got.Detail == nil || !reflect.DeepEqual(*got.Detail, denial.DenyDetail) || got.Retryable {
		t.Fatalf("PTY error = %+v (%+v), want %s at %s", got, got.Detail, denial.DenyReason, expiresAt)
	}
	assertHostedEOF(t, wire)
	if opens.Load() != 1 {
		t.Fatalf("opened %d peer streams, want 1", opens.Load())
	}
}

func TestPeerPTYSendsTerminalErrorOnServiceClose(t *testing.T) {
	opening := make(chan struct{})
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			close(opening)
			<-ctx.Done()
			return nil, proto.StreamOpenResponse{}, ctx.Err()
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	select {
	case <-opening:
	case <-time.After(time.Second):
		t.Fatal("peer open did not begin")
	}
	s.Close()
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
}

func TestPTYTerminalWriteDoesNotBlockWhenAppStopsReading(t *testing.T) {
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return nil, proto.StreamOpenResponse{}, conn.ErrRouteUnavailable
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	local, client := peerPTYPipe(t)
	r := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/pty?ticket="+ticket.Ticket, nil)
	r.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	r.Header.Set("Connection", "Upgrade")
	r.Header.Set("Upgrade", "sshmon-bridge")
	done := make(chan struct{})
	go func() {
		defer close(done)
		s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), local}, r)
	}()
	response, err := http.ReadResponse(bufio.NewReader(client), r)
	if err != nil || response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("HTTP upgrade = %v, %v", response, err)
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("PTY stream remained open with a stalled App reader")
	}
}

type deniedPeerPTYStream struct {
	net.Conn
	operation    string
	denial       conn.APIError
	inputStopped chan struct{}
}

func (s *deniedPeerPTYStream) Read(p []byte) (int, error) {
	n, err := s.Conn.Read(p)
	if err != nil && (s.operation == "read during migration" || s.operation == "input stopped before denial") {
		return n, s.denial
	}
	return n, err
}

func (s *deniedPeerPTYStream) Write(p []byte) (int, error) {
	if s.operation == "close write" || s.operation == "stop on close write" {
		return len(p), nil
	}
	if s.operation == "input stopped before denial" {
		close(s.inputStopped)
		return 0, ErrPeerPTYInputStopped
	}
	return 0, s.denial
}

func (s *deniedPeerPTYStream) CloseWrite() error {
	if s.operation == "stop on close write" {
		close(s.inputStopped)
		return ErrPeerPTYInputStopped
	}
	return s.denial
}

func newPeerPTYService(t *testing.T, hooks Hooks) *Service {
	t.Helper()
	hooks.PeerLookup = func(id string) (conn.PeerRouteState, bool) {
		return conn.PeerRouteState{Online: true, Direct: true, Relay: true, RelayVia: "region", SupportsPeerPTY: true}, id == "peer"
	}
	if hooks.BindPeerControl == nil {
		hooks.BindPeerControl = scriptedPeerControl(t, hooks.OpenPeerStream)
	}
	return newHTTPContractService(t, hooks)
}

func issuePeerPTYTicket(t *testing.T, s *Service) conn.TicketResponse {
	t.Helper()
	req := conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: conn.Target{ServerID: "peer", PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
	}
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, req))
	if res.Code != http.StatusOK {
		t.Fatalf("ticket = %d, body %q", res.Code, res.Body.String())
	}
	return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
}

func nextPeerPTYControl[T any](t *testing.T, wire io.Reader) T {
	t.Helper()
	kind, payload, err := frame.Read(wire)
	if err != nil || kind != proto.PTYFrameControl {
		t.Fatalf("expected PTY control frame, got %d %q %v", kind, payload, err)
	}
	return decodeHTTPContract[T](t, payload)
}

func checkPeerPTYRoute(t *testing.T, wire io.Reader, want proto.RouteKind) {
	t.Helper()
	route := nextPeerPTYControl[conn.PTYRouteControlMessage](t, wire)
	if route.Type != conn.PTYControlTypeRoute || route.Route.Engine != proto.EngineNetd ||
		route.Route.PeerService != proto.PeerServicePeer || route.Route.Kind != want {
		t.Fatalf("PTY route %+v, want %s", route, want)
	}
}

func nextPeerOpen(t *testing.T, opens <-chan proto.StreamOpenRequest) proto.StreamOpenRequest {
	t.Helper()
	select {
	case req := <-opens:
		return req
	case <-time.After(5 * time.Second):
		t.Fatal("peer PTY stream was not opened")
		return proto.StreamOpenRequest{}
	}
}

func expectPeerPTYState(t *testing.T, stream *eventTestStream, id string, want conn.SessionState) conn.StateEvent {
	t.Helper()
	for {
		event := stream.next(t)
		if event.kind != conn.SSEEventState {
			continue
		}
		got := decodeHTTPContract[conn.StateEvent](t, event.data)
		if got.SessionID != id || got.State != want {
			t.Fatalf("state %+v, want %s for %s", got, want, id)
		}
		return got
	}
}

func assertPTYPeerData(t *testing.T, from io.Writer, to io.Reader, text string) {
	t.Helper()
	if err := frame.NewWriter(from).WriteData([]byte(text)); err != nil {
		t.Fatal(err)
	}
	kind, payload, err := frame.Read(to)
	if err != nil || kind != proto.PTYFrameData || string(payload) != text {
		t.Fatalf("PTY data: kind %d, payload %q, error %v, want %q", kind, payload, err, text)
	}
}

func peerPTYPipe(t *testing.T) (net.Conn, net.Conn) {
	t.Helper()
	a, b := net.Pipe()
	deadline := time.Now().Add(5 * time.Second)
	_ = a.SetDeadline(deadline)
	_ = b.SetDeadline(deadline)
	t.Cleanup(func() {
		_ = a.Close()
		_ = b.Close()
	})
	return a, b
}
