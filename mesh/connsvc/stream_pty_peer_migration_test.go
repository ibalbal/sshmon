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
				return second, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect, Resumed: true}, nil
			default:
				return relay, proto.StreamOpenResponse{OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay}, nil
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
	close(upgrade)
	waitPeerMigrationSignal(t, relay.draining, "relay drain")
	if got := readStreamFrame(t, firstPeer, proto.PTYFrameData); string(got) != "in flight" {
		t.Fatalf("relay input = %q", got)
	}
	if _, _, err := frame.Read(firstPeer); !errors.Is(err, io.EOF) {
		t.Fatalf("expected relay EOF after one input frame, got %v", err)
	}

	resume := nextPeerOpen(t, opens)
	if resume.ResumeOffset != 0 || resume.SessionID != initial.SessionID ||
		resume.ClientInstanceID == "" || resume.ClientInstanceID != initial.ClientInstanceID {
		t.Fatalf("early resume request %+v, initial %+v", resume, initial)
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
	select {
	case <-signal:
	case <-time.After(5 * time.Second):
		t.Fatalf("did not observe %s", event)
	}
}
