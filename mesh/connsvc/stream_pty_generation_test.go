package connsvc

import (
	"bytes"
	"context"
	"io"
	"slices"
	"sync"
	"sync/atomic"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

// Hold the second SSH dial open so the old attachment can send input before
// learning about the outage. No timer determines when the new shell starts.
func TestSSHCoreInputDroppedAndDetachedShellGeneration(t *testing.T) {
	fixture := newPTYSSHFixture(t, "", nil)
	var reconnect atomic.Bool
	ready := make(chan struct{})
	release := sync.OnceFunc(func() { close(ready) })
	s, target := newPTYStreamService(t, func() *ptySSHFixture {
		if reconnect.Load() {
			<-ready
		}
		return fixture
	})
	defer release()
	trustPTYFixture(t, s, target, fixture)
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	first := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if first.ShellGeneration != 1 || first.Resumed || first.PTYSessionID == "" || first.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("first attachment: %+v", first)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatal(got)
	}
	states, cancel := s.ptyLifecycle.States(issued.SessionID)
	defer cancel()
	expect := func(want conn.SessionState) {
		t.Helper()
		if state := receivePTY(t, states); state.State != want {
			t.Fatalf("state = %+v, want %s", state, want)
		}
	}
	expect(conn.SessionStateConnected)
	reconnect.Store(true)
	breakPTYSSHTransport(t, s, issued)
	expect(conn.SessionStateReconnecting)
	fw := frame.NewWriter(wire)
	const old = "old-keys"
	if err := fw.WriteData([]byte(old)); err != nil {
		t.Fatal(err)
	}
	drop := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if drop.Type != conn.PTYControlTypeInputDropped || drop.Bytes != len(old) {
		t.Fatalf("failed write: %+v", drop)
	}
	if err := fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	release()
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	expect(conn.SessionStateConnecting)
	expect(conn.SessionStateConnected)
	list := s.sshHost.HandleCtrlRequest(ptyhost.Caller{Local: true}, proto.PTYCtrlRequest{Action: proto.PTYCtrlListInfo})
	if !list.OK || len(list.Infos) != 1 || list.Infos[0].ShellGeneration != 2 || len(list.Infos[0].Attachments) != 0 {
		t.Fatalf("detached shell: %+v", list)
	}
	resume := conn.PTYResumeOptions{
		PTYSessionID: first.PTYSessionID,
		ResumeOffset: uint64(len(ptyGreeting)),
		AttachIntent: conn.PTYAttachIntentAuto,
		ControlLease: first.Control.ControlLease,
	}
	next := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, PTY: &conn.PTYTicketOptions{Resume: &resume}})
	wire = openTestStream(t, s, conn.StreamKindPTY, next.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if !start.Resumed || start.PTYSessionID != first.PTYSessionID || start.ShellGeneration != 2 ||
		start.ReplayFrom != uint64(len(ptyGreeting)) || start.ReplayUntil < start.ReplayFrom {
		t.Fatalf("reattached: %+v", start)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("new shell: %q", got)
	}
	fw = frame.NewWriter(wire)
	if err := fw.WriteData([]byte("fresh")); err != nil {
		t.Fatal(err)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "fresh" {
		t.Fatalf("unexpected input echoed by replacement: %q", got)
	}
	if err := fw.WriteCloseRequest("req-gen-1"); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeInternal)
	assertHostedEOF(t, wire)
}

func TestSSHCoreAckShellGenerationBlocksStaleInputUntilAck(t *testing.T) {
	fixture := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return fixture })
	trustPTYFixture(t, s, target, fixture)

	events := subscribeStreamEvents(t, s)
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	readSSHPTYStart(t, wire)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateConnected)

	breakPTYSSHTransport(t, s, issued)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateReconnecting)
	s.NotifyEnvironment(conn.EnvNetworkChanged)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateConnecting)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateConnected)

	replaced := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if replaced.Type != conn.PTYControlTypeShellReplaced || replaced.ShellGeneration != 2 {
		t.Fatalf("replaced = %+v", replaced)
	}
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 2, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatalf("greeting 2 = %q", got)
	}

	fw := frame.NewWriter(wire)
	// Input sent before ackShellGeneration(2) MUST be discarded and emit inputDropped.
	if err := fw.WriteData([]byte("stale-cmd")); err != nil {
		t.Fatal(err)
	}
	drop := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if drop.Type != conn.PTYControlTypeInputDropped || drop.Bytes != len("stale-cmd") {
		t.Fatalf("stale input drop = %+v", drop)
	}
	// After ackShellGeneration(2), input succeeds and echoes cleanly from shell 2.
	if err := fw.WriteControlJSON(conn.PTYAckShellGenerationControlMessage{
		Type: conn.PTYControlTypeAckShellGeneration, ShellGeneration: 2,
	}); err != nil {
		t.Fatal(err)
	}
	if err := fw.WriteData([]byte("acked-cmd")); err != nil {
		t.Fatal(err)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "acked-cmd" {
		t.Fatalf("acked echo = %q", got)
	}
	if err := fw.WriteCloseRequest("req-gen-ack"); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeInternal)
	assertHostedEOF(t, wire)
}

func TestPTYHostRestartClearsSessionsAndResetsGeneration(t *testing.T) {
	s1, _, process1 := newHostedTestService(t)
	t1 := requestHostedTicket(t, s1, nil)
	w1 := openTestStream(t, s1, conn.StreamKindPTY, t1.Ticket)
	id1 := checkHostedPTYStart(t, w1, false)
	feedHostedOutput(t, process1, "before-restart")
	checkPTYOutputGen(t, w1, 1, 0)
	if got := string(readHostedFrame(t, w1, proto.PTYFrameData)); got != "before-restart" {
		t.Fatalf("before restart = %q", got)
	}
	if err := frame.NewWriter(w1).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, w1, conn.ErrCodeCancelled)
	assertHostedEOF(t, w1)
	s1.Close()

	// Simulated ptyhost restart: fresh Service + empty ptyhost.Host.
	s2, _, process2 := newHostedTestService(t)
	resume := requestHostedTicket(t, s2, &conn.PTYResumeOptions{
		PTYSessionID: id1, ResumeOffset: uint64(len("before-restart")), AttachIntent: conn.PTYAttachIntentObserve,
	})
	wResume := openTestStream(t, s2, conn.StreamKindPTY, resume.Ticket)
	readPTYError(t, wResume, conn.ErrCodeSessionNotFound)
	assertHostedEOF(t, wResume)

	// New session after restart begins cleanly at generation 1, offset 0.
	t2 := requestHostedTicket(t, s2, nil)
	w2 := openTestStream(t, s2, conn.StreamKindPTY, t2.Ticket)
	sess2 := decodeHTTPContract[conn.PTYSessionControlMessage](t, readHostedFrame(t, w2, proto.PTYFrameControl))
	if sess2.Resumed || sess2.ReplayFrom != 0 || sess2.ReplayUntil != 0 || sess2.ShellGeneration != 1 || sess2.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("post-restart session = %+v", sess2)
	}
	readHostedFrame(t, w2, proto.PTYFrameControl) // route
	feedHostedOutput(t, process2, "after-restart")
	checkPTYOutputGen(t, w2, 1, 0)
	if got := string(readHostedFrame(t, w2, proto.PTYFrameData)); got != "after-restart" {
		t.Fatalf("after restart = %q", got)
	}
}

func TestPeerPTYAccessScopeAndInStreamReattachOrder(t *testing.T) {
	// 1. Verify owner, guest, and omitted/unknown accessScope are forwarded verbatim without inference.
	for _, tc := range []struct {
		name  string
		scope proto.PTYAccessScope
	}{
		{"owner", proto.PTYAccessScopeOwner},
		{"guest", proto.PTYAccessScopeGuest},
		{"unknown", ""},
	} {
		t.Run("accessScope_"+tc.name, func(t *testing.T) {
			peer, remote := peerPTYPipe(t)
			s := newPeerPTYService(t, Hooks{
				OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
					return peer, proto.StreamOpenResponse{
						OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect,
						Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive,
						ControllerDeviceName: "Host Mac", AccessScope: tc.scope,
					}, nil
				},
			})
			ticket := issuePeerPTYTicket(t, s)
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			raw := readStreamFrame(t, wire, proto.PTYFrameControl)
			if tc.scope == "" && bytes.Contains(raw, []byte("accessScope")) {
				t.Fatalf("unknown accessScope must be omitted, got %s", raw)
			}
			start := decodeHTTPContract[conn.PTYSessionControlMessage](t, raw)
			if start.AccessScope != tc.scope || start.Control.ControllerDeviceName != "Host Mac" {
				t.Fatalf("session = %+v, want scope=%q", start, tc.scope)
			}
			checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
			_ = frame.NewWriter(remote).WriteExit(0)
			readStreamFrame(t, wire, proto.PTYFrameExit)
			assertHostedEOF(t, wire)
		})
	}

	// 2. Verify in-stream reattach clears unfinished synthetic skip (no gap) AND preserves
	//    overflow_reset -> replayBoundary -> route -> outputGeneration -> data order (with gap).
	leg1, peer1 := peerPTYPipe(t)
	leg2, peer2 := peerPTYPipe(t)
	leg3, peer3 := peerPTYPipe(t)
	opens := make(chan proto.StreamOpenRequest, 4)
	var attempt atomic.Int32
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			opens <- req
			switch attempt.Add(1) {
			case 1:
				return leg1, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, AccessScope: proto.PTYAccessScopeOwner,
				}, nil
			case 2:
				// Gapless reattach right after partial synthetic recovery on leg 1.
				return leg2, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Resumed: true,
					BaseOffset: 100, CurrentOffset: 105,
					Role: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeShared, ControllerDeviceName: "Mac",
				}, nil
			default:
				// Reattach WITH offline overflow gap: baseOffset > cursor.Offset().
				return leg3, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 2, RouteKind: proto.RouteLAN, Resumed: true,
					BaseOffset: 300, CurrentOffset: 304,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControllerDeviceName: "iPhone",
				}, nil
			}
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
	_ = nextPeerOpen(t, opens)

	// Leg 1 sends overflow_reset with 5 synthetic recovery bytes, delivers only 2 ("RS"), then drops.
	go func() {
		fw := frame.NewWriter(peer1)
		_ = fw.WriteControlJSON(proto.PTYControlPayload{
			Type: proto.PTYControlOverflowReset, BaseOffset: 100, CurrentOffset: 105, RecoveryBytes: 5,
		})
		_ = fw.WriteData([]byte("RS"))
		_ = peer1.Close()
	}()
	if ov := nextPeerPTYControl[proto.PTYControlPayload](t, wire); ov.Type != proto.PTYControlOverflowReset || ov.BaseOffset != 100 {
		t.Fatalf("leg 1 overflow = %+v", ov)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "RS" {
		t.Fatalf("leg 1 partial recovery = %q", got)
	}

	// Leg 2 reattaches at 100 (no gap). Remaining skip=3 from leg 1 MUST be cleared before leg 2 data!
	req2 := nextPeerOpen(t, opens)
	if req2.ResumeOffset != 100 {
		t.Fatalf("leg 2 resumeOffset = %d, want 100", req2.ResumeOffset)
	}
	b2 := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if b2.CurrentOffset != 105 || b2.ShellGeneration != 1 ||
		b2.Control != (proto.PTYControlState{Role: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeShared, ControllerDeviceName: "Mac"}) {
		t.Fatalf("leg 2 replayBoundary = %+v", b2)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)

	go func() {
		fw := frame.NewWriter(peer2)
		_ = fw.WriteControlJSON(proto.PTYOutputGenerationPayload{
			Type: proto.PTYControlOutputGeneration, ShellGeneration: 1, AtOffset: 100,
		})
		_ = fw.WriteData([]byte("hello")) // 5 real bytes -> cursor must advance to 105 (NOT 102)!
		_ = peer2.Close()
	}()
	checkPTYOutputGen(t, wire, 1, 100)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "hello" {
		t.Fatalf("leg 2 data = %q", got)
	}

	// Leg 3 request proves leg 2's 5 bytes were ALL counted (skip was cleared -> ResumeOffset == 105!).
	req3 := nextPeerOpen(t, opens)
	if req3.ResumeOffset != 105 {
		t.Fatalf("leg 3 resumeOffset = %d, want 105 (old-link skip leaked!)", req3.ResumeOffset)
	}
	// Leg 3 has gap (BaseOffset=300 > 105): order MUST be overflow_reset -> replayBoundary -> route -> outputGeneration -> data.
	ov3 := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
	if ov3.Type != proto.PTYControlOverflowReset || ov3.BaseOffset != 300 || ov3.CurrentOffset != 304 || ov3.RecoveryBytes != 0 {
		t.Fatalf("leg 3 overflow_reset = %+v", ov3)
	}
	b3 := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if b3.CurrentOffset != 304 || b3.ShellGeneration != 2 ||
		b3.Control != (proto.PTYControlState{Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControllerDeviceName: "iPhone"}) {
		t.Fatalf("leg 3 replayBoundary = %+v", b3)
	}
	checkPeerPTYRoute(t, wire, proto.RouteLAN)
	go func() {
		fw := frame.NewWriter(peer3)
		_ = fw.WriteControlJSON(proto.PTYOutputGenerationPayload{
			Type: proto.PTYControlOutputGeneration, ShellGeneration: 2, AtOffset: 300,
		})
		_ = fw.WriteData([]byte("tail"))
		_ = fw.WriteExit(0)
	}()
	checkPTYOutputGen(t, wire, 2, 300)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "tail" {
		t.Fatalf("leg 3 data = %q", got)
	}
	readStreamFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
}

func TestPeerControlBlocksMissingReplayUntilAndOutputGeneration(t *testing.T) {
	for _, omit := range []string{"pty.replayUntil", "pty.outputGeneration", "pty.resumeIntent", "pty.closeRequest"} {
		t.Run("missing_"+omit, func(t *testing.T) {
			caps := slices.DeleteFunc(proto.ControlCapabilities(), func(c string) bool { return c == omit })
			s := newPeerPTYService(t, Hooks{BindPeerControl: func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error) {
				return PeerControlLink{Lifetime: t.Context(), Release: func() {}, Open: func(_ context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
					if r.Kind == proto.StreamPeerHello {
						return testHelloLine("peer-old", caps...)
					}
					t.Errorf("unexpected business open %s without %s", r.Kind, omit)
					return nil, proto.StreamOpenResponse{}, io.EOF
				}}, nil
			}})
			_, _, err := s.openPTYPeer(t.Context(), "peer", proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, AttachMode: proto.PTYAttachCreate})
			api := conn.ToAPIError(err, "")
			assertUpgradePeer(t, api)
			if !slices.Equal(api.Upgrade.MissingCapabilities, []string{omit}) {
				t.Fatalf("missing = %v, want [%s]", api.Upgrade.MissingCapabilities, omit)
			}
		})
	}
}
