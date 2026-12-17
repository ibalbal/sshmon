package connsvc

import (
	"context"
	"io"
	"net/http/httptest"
	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sync/atomic"
	"testing"
)

func TestPullPeerZeroMaterial(t *testing.T) {
	f := newCP3HostFixture(t)
	f.online.Store(true)
	var opened atomic.Int32
	f.s.hooks.OpenPeerStream = func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
		opened.Add(1)
		local, peer := newP209MemConnPair("local", "peer")
		go func() { <-ctx.Done(); _ = peer.Close() }()
		return local, proto.StreamOpenResponse{OK: true, RouteKind: proto.RouteMeshDirect}, nil
	}
	server := httptest.NewServer(f.s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	req := conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: f.target}

	prompts, stop := subscribeTestPrompts(t, f.s)
	defer stop()
	issued := issuePullTicket(t, f.s, req)
	waitStreamState(t, events, issued.SessionID, conn.SessionStateConnecting)
	cursor := events.cursor
	wire := openP209Stream(t, f.s, req.Kind, issued.Ticket)
	defer wire.Close()
	for _, stream := range []*eventTestStream{events, openEventStreamWithCursor(t, server, cursor), openEventStreamWithCursor(t, server, eventCursor{})} {
		waitStreamState(t, stream, issued.SessionID, conn.SessionStateConnected)
	}
	f.s.closeSession(issued.SessionID)
	if len(prompts) != 0 || opened.Load() != 1 || f.srv.dials.Load() != 0 {
		t.Fatal("peer request prompted or dialed locally")
	}
}
