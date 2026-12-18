package connsvc

import (
	"context"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// The peer aligns its replay cursor to BaseOffset after an overflow and then
// sends synthetic recovery bytes; resuming must ask for the absolute offset.
func TestPeerPTYResumeOffsetAfterOverflowReset(t *testing.T) {
	first, firstPeer := peerPTYPipe(t)
	opens := make(chan proto.StreamOpenRequest, 2)
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			opens <- req
			if req.ResumeOffset == 500 {
				return first, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshRelay, Resumed: true, BaseOffset: 500, CurrentOffset: 510,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-reg",
				}, nil
			}
			return nil, proto.StreamOpenResponse{}, sessionNotFound()
		},
	})
	ticket := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind:   conn.StreamKindPTY,
		Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
		PTY: &conn.PTYTicketOptions{Resume: &conn.PTYResumeOptions{
			PTYSessionID: "retained-pty", ResumeOffset: 500, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: "lease-reg",
		}},
	})
	client := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, client)
	if !start.Resumed || start.PTYSessionID != "retained-pty" {
		t.Fatalf("resumed session control = %+v", start)
	}
	checkPeerPTYRoute(t, client, proto.RouteMeshRelay)
	_ = nextPeerOpen(t, opens)

	type overflow struct {
		control proto.PTYControlPayload
		data    []string
	}
	resets := []overflow{
		{proto.PTYControlPayload{Type: proto.PTYControlOverflowReset, BaseOffset: 2048, CurrentOffset: 2053, RecoveryBytes: 5}, []string{"RESET", "hello"}},
		{proto.PTYControlPayload{Type: proto.PTYControlOverflowReset, BaseOffset: 4096, CurrentOffset: 4102, RecoveryBytes: 5}, []string{"RES", "ETworld!"}},
	}
	go func() {
		fw := frame.NewWriter(firstPeer)
		_ = fw.WriteData([]byte("0123456789"))
		for _, reset := range resets {
			_ = fw.WriteControlJSON(reset.control)
			for _, data := range reset.data {
				_ = fw.WriteData([]byte(data))
			}
		}
		_ = firstPeer.Close()
	}()
	if got := readStreamFrame(t, client, proto.PTYFrameData); string(got) != "0123456789" {
		t.Fatalf("initial replay = %q", got)
	}
	for _, reset := range resets {
		got := nextPeerPTYControl[proto.PTYControlPayload](t, client)
		if got.Type != reset.control.Type || got.BaseOffset != reset.control.BaseOffset ||
			got.CurrentOffset != reset.control.CurrentOffset || got.RecoveryBytes != reset.control.RecoveryBytes {
			t.Fatalf("overflow control = %+v, want %+v", got, reset.control)
		}
		for _, data := range reset.data {
			if got := readStreamFrame(t, client, proto.PTYFrameData); string(got) != data {
				t.Fatalf("replay payload = %q, want %q", got, data)
			}
		}
	}
	if got := nextPeerOpen(t, opens).ResumeOffset; got != 4102 {
		t.Fatalf("resume offset = %d, want 4102", got)
	}
}

// A client that stops reading must not keep a timed-out command alive.
func TestExecDeadlineEndsWithStalledClient(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	ticket := issueStreamTicket(t, s, conn.TicketRequest{
		Target: target, Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: "review test"},
	})
	entry, err := s.consume(ticket.Ticket, conn.StreamKindExec)
	if err != nil {
		t.Fatal(err)
	}
	local, client := net.Pipe() // never read from client
	defer local.Close()
	defer client.Close()
	setup, cancelSetup := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancelSetup()
	st := &activeStream{service: s, ticket: entry, wire: local, ctx: setup}
	pc, _, err := st.acquireSSH(setup)
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	script, err := openSSHCoreProcess(setup, pc, false)
	if err != nil {
		t.Fatal(err)
	}
	defer script.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	pumping := make(chan struct{}, 1)
	result := make(chan error, 1)
	go func() {
		_, err := runRemoteExec(ctx, script, "review test", frame.NewWriter(local), func() {
			select {
			case pumping <- struct{}{}:
			default:
			}
		}, func() { _ = local.SetWriteDeadline(time.Now().Add(execExitWriteBudget)) }, nil)
		result <- err
	}()
	select {
	case <-pumping:
	case <-ctx.Done():
		t.Fatal("did not reach output pump before deadline")
	}
	<-ctx.Done()
	select {
	case err := <-result:
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("exec error = %v, want deadline exceeded", err)
		}
		if api := conn.ToAPIError(err, ""); api.Code != conn.ErrCodeTimedOut {
			t.Fatalf("API error code = %q, want %q", api.Code, conn.ErrCodeTimedOut)
		}
	case <-time.After(execExitWriteBudget + time.Second):
		t.Fatal("exec still blocked writing to the local stream after its deadline")
	}
}
