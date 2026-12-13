package connsvc

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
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
				return first, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-peer-1",
				}, nil
			}
			role := proto.PTYRoleController
			if req.AttachMode == proto.PTYAttachObserve {
				role = proto.PTYRoleObserver
			}
			return second, proto.StreamOpenResponse{
				OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Resumed: true, CurrentOffset: req.ResumeOffset,
				Role: role, WriteMode: proto.PTYWriteModeExclusive,
			}, nil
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
	if start.Type != conn.PTYControlTypeSession || start.PTYSessionID != ticket.SessionID || start.Resumed ||
		start.ReplayFrom != 0 || start.ReplayUntil != 0 || !start.Control.Valid() {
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
	// assertPeerPTYCloseDenied delivered YourRole=observer, so reattach MUST preserve observer intent.
	if resume.AttachMode != proto.PTYAttachObserve || resume.AckedShellGeneration != 1 ||
		resume.SessionID != initial.SessionID || resume.ClientInstanceID != initial.ClientInstanceID ||
		resume.ResumeOffset != uint64(len("before")) || resume.Cols != 93 || resume.Rows != 31 {
		t.Fatalf("PEER_PTY resume request %+v", resume)
	}
	boundary := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if boundary.CurrentOffset != uint64(len("before")) || boundary.ShellGeneration != 1 ||
		boundary.Control != (proto.PTYControlState{Role: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeExclusive}) {
		t.Fatalf("peer resume replayBoundary = %+v", boundary)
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
	if err := frame.NewWriter(wire).WriteCloseRequest("req-peer-obs-close"); err != nil {
		t.Fatal(err)
	}
	rawClose := readStreamFrame(t, peer, proto.PTYFrameClose)
	closeReq := decodeHTTPContract[proto.PTYCloseRequestPayload](t, rawClose)
	if closeReq.RequestID != "req-peer-obs-close" {
		t.Fatalf("peer close payload = %+v, want req-peer-obs-close", closeReq)
	}
	demote := proto.PTYControlPayload{
		Type: proto.PTYControlPresenceUpdate, ControllerID: 7, ControllerDeviceName: "Other Mac",
		YourRole: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeExclusive,
	}
	if err := frame.NewWriter(peer).WriteControlJSON(demote); err != nil {
		t.Fatal(err)
	}
	denial := proto.PTYCloseDeniedPayload{
		Type:      proto.PTYControlCloseDenied,
		RequestID: "req-peer-obs-close",
		Reason:    "attachment is in observer mode",
	}
	if err := frame.NewWriter(peer).WriteControlJSON(denial); err != nil {
		t.Fatal(err)
	}
	pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if pres.Type != proto.PTYControlPresenceUpdate || pres.YourRole != proto.PTYRoleObserver {
		t.Fatalf("demote presence = %+v", pres)
	}
	got := nextPeerPTYControl[proto.PTYCloseDeniedPayload](t, wire)
	if got != denial {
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
				return first, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-peer-1",
				}, nil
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
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
		t.Fatal("runPeerPTY goroutine did not exit")
	}
}

func TestPeerPTYAdministrativeCloseReachesPeer(t *testing.T) {
	peer, remote := peerPTYPipe(t)
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return peer, proto.StreamOpenResponse{
				OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect,
				Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive,
			}, nil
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
	if err != nil || kind != proto.PTYFrameClose {
		t.Fatalf("expected peer close frame, got %d %q %v", kind, payload, err)
	}
	closeReq := decodeHTTPContract[proto.PTYCloseRequestPayload](t, payload)
	if !proto.ValidPTYCloseRequestID(closeReq.RequestID) {
		t.Fatalf("invalid admin close payload: %+v", closeReq)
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
