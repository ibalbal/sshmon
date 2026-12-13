package connsvc

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestPeerPTYDeliversBufferedInputDuringEarlyUpgrade(t *testing.T) {
	first, firstPeer := peerPTYPipe(t)
	second, secondPeer := peerPTYPipe(t)
	relay := &drainingTestPeer{Conn: first, writing: make(chan struct{}), draining: make(chan struct{})}
	upgrade := make(chan struct{})
	upgradeOnce := sync.OnceFunc(func() { close(upgrade) })
	t.Cleanup(upgradeOnce)
	opens := make(chan proto.StreamOpenRequest, 2)
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			select {
			case opens <- req:
			case <-ctx.Done():
				return nil, proto.StreamOpenResponse{}, ctx.Err()
			}
			select {
			case <-upgrade:
				return second, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Resumed: true,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-early",
				}, nil
			default:
				return relay, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-early",
				}, nil
			}
		},
		WatchPeerStreamUpgrade: func(_ string, peer io.ReadWriteCloser) (<-chan struct{}, func()) {
			if peer == relay {
				return upgrade, nil
			}
			return nil, nil
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
	initial := nextPeerOpen(t, opens)

	var input bytes.Buffer
	fw := frame.NewWriter(&input)
	for _, text := range []string{"in flight", "queued"} {
		if err := fw.WriteData([]byte(text)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := input.WriteTo(wire); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, relay.writing, "first input write")
	upgradeOnce()
	waitPeerMigrationSignal(t, relay.draining, "relay drain")
	if got := readStreamFrame(t, firstPeer, proto.PTYFrameData); string(got) != "in flight" {
		t.Fatalf("relay input = %q", got)
	}
	if _, _, err := frame.Read(firstPeer); !errors.Is(err, io.EOF) {
		t.Fatalf("expected relay EOF after one input frame, got %v", err)
	}

	resume := nextPeerOpen(t, opens)
	if resume.AttachMode != proto.PTYAttachAttach || resume.ControlLease != "lease-early" || resume.AckedShellGeneration != 1 ||
		resume.ResumeOffset != 0 || resume.SessionID != initial.SessionID ||
		resume.ClientInstanceID == "" || resume.ClientInstanceID != initial.ClientInstanceID {
		t.Fatalf("early resume request %+v, initial %+v", resume, initial)
	}
	rawBoundary := readStreamFrame(t, wire, proto.PTYFrameControl)
	if !bytes.Contains(rawBoundary, []byte(`"currentOffset":0`)) {
		t.Fatalf("zero replayBoundary omitted explicit currentOffset: %s", rawBoundary)
	}
	boundary := decodeHTTPContract[conn.PTYReplayBoundaryControlMessage](t, rawBoundary)
	if boundary.CurrentOffset != 0 || boundary.ShellGeneration != 1 ||
		boundary.Control != (proto.PTYControlState{Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-early"}) {
		t.Fatalf("replayBoundary = %+v", boundary)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	if got := readStreamFrame(t, secondPeer, proto.PTYFrameData); string(got) != "queued" {
		t.Fatalf("direct input = %q", got)
	}
	assertPTYPeerData(t, wire, secondPeer, "typed after upgrade")
}

type drainingTestPeer struct {
	net.Conn
	writing, draining    chan struct{}
	writeOnce, drainOnce sync.Once
}

func (p *drainingTestPeer) Write(data []byte) (int, error) {
	p.writeOnce.Do(func() { close(p.writing) })
	return p.Conn.Write(data)
}

func (p *drainingTestPeer) SetWriteDeadline(_ time.Time) error {
	// The underlying pipe has a test deadline. Leave time for the test to
	// release the blocked write once connsvc has removed this leg.
	p.drainOnce.Do(func() { close(p.draining) })
	return nil
}

func waitPeerMigrationSignal(t *testing.T, signal <-chan struct{}, event string) {
	t.Helper()
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	select {
	case <-signal:
	case <-timer.C:
		t.Fatalf("did not observe %s", event)
	}
}

func TestPeerPTYCrossGenerationMigrationDropsOldInputAndAttributesAckAndClose(t *testing.T) {
	first, firstPeer := peerPTYPipe(t)
	second, secondPeer := peerPTYPipe(t)
	relay := &drainingTestPeer{Conn: first, writing: make(chan struct{}), draining: make(chan struct{})}
	upgrade := make(chan struct{})
	upgradeOnce := sync.OnceFunc(func() { close(upgrade) })
	t.Cleanup(upgradeOnce)
	allowLeg2 := make(chan struct{})
	allowLeg2Once := sync.OnceFunc(func() { close(allowLeg2) })
	t.Cleanup(allowLeg2Once)
	opens := make(chan proto.StreamOpenRequest, 3)

	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			select {
			case opens <- req:
			case <-ctx.Done():
				return nil, proto.StreamOpenResponse{}, ctx.Err()
			}
			select {
			case <-upgrade:
				select {
				case <-allowLeg2:
				case <-ctx.Done():
					return nil, proto.StreamOpenResponse{}, ctx.Err()
				}
				// Remote shell was replaced while leg 1 was migrating: now on G2.
				return second, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 2, RouteKind: proto.RouteMeshDirect, Resumed: true,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-g1",
				}, nil
			default:
				return relay, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-g1",
				}, nil
			}
		},
		WatchPeerStreamUpgrade: func(_ string, peer io.ReadWriteCloser) (<-chan struct{}, func()) {
			if peer == relay {
				return upgrade, nil
			}
			return nil, nil
		},
	})
	waitingLeg := make(chan struct{})
	var waitingOnce sync.Once
	var waitAckedGen uint64
	var waitOpened bool
	s.onPeerInputWaitingLeg = func(ackedGen uint64, opened bool) {
		waitingOnce.Do(func() {
			waitAckedGen = ackedGen
			waitOpened = opened
			close(waitingLeg)
		})
	}

	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if start.ShellGeneration != 1 {
		t.Fatalf("initial shellGeneration = %d, want 1", start.ShellGeneration)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
	initial := nextPeerOpen(t, opens)

	// Send two G1 input frames: "in flight" drains on leg 1, "queued" awaits acquireLeg() across G1 -> G2.
	var input bytes.Buffer
	fw := frame.NewWriter(&input)
	for _, text := range []string{"in flight", "queued-g1"} {
		if err := fw.WriteData([]byte(text)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := input.WriteTo(wire); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, relay.writing, "first input write")
	upgradeOnce()
	waitPeerMigrationSignal(t, relay.draining, "relay drain")
	if got := readStreamFrame(t, firstPeer, proto.PTYFrameData); string(got) != "in flight" {
		t.Fatalf("relay input = %q", got)
	}
	if _, _, err := frame.Read(firstPeer); !errors.Is(err, io.EOF) {
		t.Fatalf("expected relay EOF after one input frame, got %v", err)
	}

	// Reattach carries client-confirmed AckedShellGeneration=1 + ControlLease (never defaulted to host's G2).
	resume := nextPeerOpen(t, opens)
	if resume.AttachMode != proto.PTYAttachAttach || resume.ControlLease != "lease-g1" || resume.AckedShellGeneration != 1 ||
		resume.SessionID != initial.SessionID || resume.ClientInstanceID != initial.ClientInstanceID {
		t.Fatalf("G1->G2 resume request = %+v, initial = %+v", resume, initial)
	}
	// Deterministic B1 barrier: prove sendData for "queued-g1" has ALREADY snapshotted G1
	// and blocked inside acquireLeg() before leg 2 installs G2.
	waitPeerMigrationSignal(t, waitingLeg, "bridge sendData snapshotted G1 and blocked in acquireLeg")
	if waitAckedGen != 1 || !waitOpened {
		t.Fatalf("bridge wait snapshot = (ackedGen=%d opened=%v), want (1, true)", waitAckedGen, waitOpened)
	}
	allowLeg2Once()

	// Client observes replayBoundary(G2), route, and inputDropped for "queued-g1".
	boundary := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if boundary.CurrentOffset != 0 || boundary.ShellGeneration != 2 ||
		boundary.Control != (proto.PTYControlState{Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-g1"}) {
		t.Fatalf("replayBoundary = %+v", boundary)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	if drop := nextPeerPTYControl[proto.PTYControlPayload](t, wire); drop.Type != proto.PTYControlInputDropped || drop.Bytes != len("queued-g1") {
		t.Fatalf("expected inputDropped(%d) for queued G1 input, got %+v", len("queued-g1"), drop)
	}

	// Invalid/future ACKs and stale ACK(1) must NOT unlock G2 writes.
	wireFW := frame.NewWriter(wire)
	for _, badAck := range []string{
		`{"type":"ackShellGeneration"}`,
		`{"type":"ackShellGeneration","shellGeneration":0}`,
		`{"type":"ackShellGeneration","shellGeneration":-1}`,
		`{"type":"ackShellGeneration","shellGeneration":"2"}`,
		`{"type":"ackShellGeneration","shellGeneration":2,"extra":true}`,
		`{"type":"ackShellGeneration","shellGeneration":99}`,
		`{"type":"ackShellGeneration","shellGeneration":1}`,
	} {
		if err := wireFW.WriteFrame(proto.PTYFrameControl, []byte(badAck)); err != nil {
			t.Fatal(err)
		}
	}
	if err := wireFW.WriteData([]byte("still-unacked")); err != nil {
		t.Fatal(err)
	}
	if drop := nextPeerPTYControl[proto.PTYControlPayload](t, wire); drop.Type != proto.PTYControlInputDropped || drop.Bytes != len("still-unacked") {
		t.Fatalf("expected inputDropped(%d) before valid ACK, got %+v", len("still-unacked"), drop)
	}

	// Valid ackShellGeneration(2) unlocks G2 and is forwarded to leg 2 ahead of G2 data.
	if err := wireFW.WriteControlJSON(conn.PTYAckShellGenerationControlMessage{
		Type: conn.PTYControlTypeAckShellGeneration, ShellGeneration: 2,
	}); err != nil {
		t.Fatal(err)
	}
	if err := wireFW.WriteData([]byte("fresh-g2")); err != nil {
		t.Fatal(err)
	}
	// First frame arriving on G2 peer MUST be ackShellGeneration(2), NEVER "queued-g1" or "still-unacked"!
	ack := nextPeerPTYControl[conn.PTYAckShellGenerationControlMessage](t, secondPeer)
	if ack.Type != conn.PTYControlTypeAckShellGeneration || ack.ShellGeneration != 2 {
		t.Fatalf("first frame on G2 leg = %+v, want ackShellGeneration(2)", ack)
	}
	if got := readStreamFrame(t, secondPeer, proto.PTYFrameData); string(got) != "fresh-g2" {
		t.Fatalf("G2 data = %q, want fresh-g2", got)
	}

	// Close request on G2 leg is attributed to leg 2 and ends via PTYFrameExit without a 3rd open.
	if err := wireFW.WriteCloseRequest("req-g2-close"); err != nil {
		t.Fatal(err)
	}
	closePayload := decodeHTTPContract[proto.PTYCloseRequestPayload](t, readStreamFrame(t, secondPeer, proto.PTYFrameClose))
	if closePayload.RequestID != "req-g2-close" {
		t.Fatalf("leg 2 close request = %+v, want req-g2-close", closePayload)
	}
	if err := frame.NewWriter(secondPeer).WriteExit(0); err != nil {
		t.Fatal(err)
	}
	readStreamFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
	if len(opens) != 0 {
		t.Fatalf("unexpected extra peer open after leg 2 close: %+v", <-opens)
	}
}
