package connsvc

import (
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
	if first.ShellGeneration != 1 || first.Resumed || first.PTYSessionID == "" {
		t.Fatalf("first attachment: %+v", first)
	}
	checkSSHPTYRoute(t, wire)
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
	resume := conn.PTYResumeOptions{PTYSessionID: first.PTYSessionID, ResumeOffset: uint64(len(ptyGreeting))}
	next := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, PTY: &conn.PTYTicketOptions{Resume: &resume}})
	wire = openTestStream(t, s, conn.StreamKindPTY, next.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if !start.Resumed || start.PTYSessionID != first.PTYSessionID || start.ShellGeneration != 2 {
		t.Fatalf("reattached: %+v", start)
	}
	checkSSHPTYRoute(t, wire)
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
	if err := fw.WriteClose(); err != nil {
		t.Fatal(err)
	}
}
