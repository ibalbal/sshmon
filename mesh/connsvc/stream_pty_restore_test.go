package connsvc

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

func receivePTY[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case result, ok := <-ch:
		if !ok {
			t.Fatal("unexpected end of PTY events")
		}
		return result
	case <-time.After(6 * time.Second):
		t.Fatal("no PTY event")
	}
	panic("unreachable")
}

type ptyProviderPrompt struct {
	PromptID, Kind, SessionID string
	RequestIDs, Need          []string
}

func watchPTYProvider(t *testing.T, s *Service) <-chan ptyProviderPrompt {
	t.Helper()
	prompts := make(chan ptyProviderPrompt, 16)
	stop, err := s.prompts.RegisterProvider(testProviderKey(t, s), func(kind conn.SSEEventType, data []byte) bool {
		if kind == conn.SSEEventPrompt {
			var p ptyProviderPrompt
			if json.Unmarshal(data, &p) != nil || p.PromptID == "" || len(p.RequestIDs) != 1 {
				t.Error("invalid PTY provider event")
				return false
			}
			prompts <- p
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stop)
	return prompts
}

func answerPTYPrompt(t *testing.T, s *Service, p ptyProviderPrompt, r conn.PromptRespondRequest) {
	t.Helper()
	res := requestHTTP(t, s, http.MethodPost, "prompts/"+p.PromptID, marshalHTTPFixture(t, r))
	if res.Code != http.StatusNoContent {
		t.Fatalf("prompt HTTP %d %s", res.Code, res.Body)
	}
}

func detachSSHFixture(t *testing.T, s *Service, target conn.ConnectionTarget) (string, conn.TicketResponse, *sshcore.PooledClient, string) {
	t.Helper()
	return detachSSHFixtureWith(t, s, target, nil)
}

func detachSSHFixtureWith(t *testing.T, s *Service, target conn.ConnectionTarget, prompts <-chan ptyProviderPrompt) (string, conn.TicketResponse, *sshcore.PooledClient, string) {
	t.Helper()
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, RequestID: "initial"})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	if prompts != nil {
		p := receivePTY(t, prompts)
		if p.Kind != "credential" || len(p.Need) != 1 || p.Need[0] != "password" || p.RequestIDs[0] != "initial" {
			t.Fatalf("unexpected first prompt %+v", p)
		}
		answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: "test-secret"})
	}
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkSSHPTYRoute(t, wire)
	checkPTYOutputGen(t, wire, 1, 0)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
		t.Fatal(got)
	}
	_, pc := s.sessionSSH(issued.SessionID)
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	if pc == nil || s.sshHost.Lookup(start.PTYSessionID) == nil {
		t.Fatal("missing SSH shell after detach")
	}
	return start.PTYSessionID, issued, pc, start.Control.ControlLease
}

func resumeSSHFixture(t *testing.T, s *Service, target conn.ConnectionTarget, id, lease string) (net.Conn, string, string) {
	t.Helper()
	offset := uint64(len(ptyGreeting))
	intent := conn.PTYAttachIntentObserve
	if lease != "" {
		intent = conn.PTYAttachIntentAuto
	}
	issued := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: target, RequestID: "resume",
		PTY: &conn.PTYTicketOptions{Cols: 100, Rows: 32, Resume: &conn.PTYResumeOptions{
			PTYSessionID: id, ResumeOffset: offset, AttachIntent: intent, ControlLease: lease,
		}}})
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if !start.Resumed || start.PTYSessionID != id || start.ReplayFrom != offset || start.ReplayUntil < offset ||
		!start.Control.Valid() || start.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("session = %+v", start)
	}
	checkSSHPTYRoute(t, wire)
	return wire, issued.SessionID, start.Control.ControlLease
}

func TestSSHCoreHostedReplayRefreshAndClose(t *testing.T) {
	fixture := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return fixture })
	trustPTYFixture(t, s, target, fixture)
	id, _, _, lease := detachSSHFixture(t, s, target)
	shell := receivePTY(t, fixture.shells)
	if _, err := io.WriteString(shell, "detached\n"); err != nil {
		t.Fatal(err)
	}
	wire, _, lease := resumeSSHFixture(t, s, target, id, lease)
	checkPTYOutputGen(t, wire, 1, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "detached\n" {
		t.Fatalf("replay = %q", got)
	}
	if got := receivePTY(t, fixture.resizes); got != [2]uint32{100, 32} {
		t.Fatalf("refresh: %v", got)
	}
	checkPTYOutputSize(t, wire, 100, 32, uint64(len(ptyGreeting)+len("detached\n")))
	fw := frame.NewWriter(wire)
	if err := fw.WriteData([]byte("live")); err != nil {
		t.Fatal(err)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "live" {
		t.Fatalf("next data = %q", got)
	}
	// The second resume has the same window dimensions and a known backlog.
	// Even without a size change this must issue one more window-change.
	if err := fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	wire, _, _ = resumeSSHFixture(t, s, target, id, lease)
	checkPTYOutputGen(t, wire, 1, uint64(len(ptyGreeting)))
	// The first resume committed 100x32 at the end of "detached\n", so the
	// replay splits there: old bytes, the size that applies after them, then "live".
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "detached\n" {
		t.Fatalf("second replay head = %q", got)
	}
	checkPTYOutputSize(t, wire, 100, 32, uint64(len(ptyGreeting)+len("detached\n")))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "live" {
		t.Fatalf("second replay tail = %q", got)
	}
	if got := receivePTY(t, fixture.resizes); got != [2]uint32{100, 32} {
		t.Fatalf("unchanged-size refresh: %v", got)
	}
	if err := frame.NewWriter(wire).WriteCloseRequest("req-ssh-restore"); err != nil {
		t.Fatal(err)
	}
	if got := readPTYError(t, wire, conn.ErrCodeInternal); got.Message != (&ssh.ExitMissingError{}).Error() {
		t.Fatalf("missing exit-status: %+v", got)
	}
	assertHostedEOF(t, wire)
	receivePTY(t, fixture.closed)
	assertHosted := s.sshHost.Lookup(id)
	if assertHosted != nil || len(fixture.resizes) != 0 || len(fixture.shells) != 0 {
		t.Fatal("extra shell, extra refresh, or failed close")
	}
}

func TestSSHCoreExitWhileDetachedReplaysFinalBytesAndStatus(t *testing.T) {
	f := newPTYSSHFixture(t, "", nil)
	s, target := newPTYStreamService(t, func() *ptySSHFixture { return f })
	trustPTYFixture(t, s, target, f)
	id, _, _, lease := detachSSHFixture(t, s, target)
	hosted := s.sshHost.Lookup(id)
	shell := receivePTY(t, f.shells)
	const tail = "final output\n"
	if _, err := io.WriteString(shell, tail); err != nil {
		t.Fatal(err)
	}
	const code = 23
	if _, err := shell.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{code})); err != nil {
		t.Fatal(err)
	}
	if err := shell.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-hosted.Done():
	case <-time.After(6 * time.Second):
		t.Fatal("remote exit while detached did not end the hosted shell")
	}
	info, ok := hosted.SnapshotInfo()
	if !ok || !info.Exited || info.ExitCode != code || info.CurrentOffset != uint64(len(ptyGreeting)+len(tail)) {
		t.Fatalf("exit history = %+v", info)
	}
	wire, _, _ := resumeSSHFixture(t, s, target, id, lease)
	checkPTYOutputGen(t, wire, 1, uint64(len(ptyGreeting)))
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != tail {
		t.Fatalf("last bytes = %q", got)
	}
	exit := decodeHTTPContract[frame.ExitPayload](t, readStreamFrame(t, wire, proto.PTYFrameExit))
	if exit.ExitCode != code || len(f.shells) != 0 || len(f.resizes) != 0 {
		t.Fatalf("exit = %+v, extra shells = %d, refreshes = %d", exit, len(f.shells), len(f.resizes))
	}
	assertHostedEOF(t, wire)
}

func TestSSHCoreReconnectWhileDetached(t *testing.T) {
	for _, name := range []string{"automatic", "await password", "cancel password"} {
		t.Run(name, func(t *testing.T) {
			interactive := name != "automatic"
			// B.13: recovery reproduces the original identity. The interactive
			// variants authenticate with a password, so a detached background
			// reconnect has no material and waits (authRequired); the attached
			// owner is then prompted for the SAME password (checked against the
			// identity's password tag), never for a different identity.
			password := ""
			var prompts <-chan ptyProviderPrompt
			if interactive {
				password = "test-secret"
			}
			fixture := newPTYSSHFixture(t, password, nil)
			var next atomic.Pointer[ptySSHFixture]
			next.Store(fixture)
			s, target := newPTYStreamService(t, next.Load)
			if interactive {
				target.AuthMethod = "password"
				prompts = watchPTYProvider(t, s)
			}
			trustPTYFixture(t, s, target, fixture)
			id, first, pc, lease := detachSSHFixtureWith(t, s, target, prompts)
			if interactive {
				replacement := newPTYSSHFixtureLike(t, fixture, password, nil)
				trustPTYFixture(t, s, target, replacement)
				next.Store(replacement)
			}
			states, cancel := s.ptyLifecycle.States(first.SessionID)
			defer cancel()
			check := func(want conn.SessionState) conn.StateEvent {
				t.Helper()
				got := receivePTY(t, states)
				if got.State != want {
					t.Fatalf("state = %+v, want %v", got, want)
				}
				return got
			}
			check(conn.SessionStateConnected)
			events := subscribeStreamEvents(t, s)
			pc.Invalidate()
			check(conn.SessionStateReconnecting)
			s.NotifyEnvironment(conn.EnvNetworkChanged)
			check(conn.SessionStateConnecting)
			if interactive {
				waiting := check(conn.SessionStateReconnecting)
				if waiting.Error == nil || waiting.Error.Code != conn.ErrCodeAuthRequired || waiting.RetryInSeconds != 0 {
					t.Fatalf("waiting = %+v", waiting)
				}
			} else {
				check(conn.SessionStateConnected)
			}
			wire, sid, _ := resumeSSHFixture(t, s, target, id, lease)
			waitStreamState(t, events, sid, conn.SessionStateConnecting)
			if interactive {
				state := waitStreamState(t, events, sid, conn.SessionStateReconnecting)
				if state.Error == nil || state.Error.Code != conn.ErrCodeAuthRequired {
					t.Fatalf("waiting replay = %+v", state)
				}
				waitStreamState(t, events, sid, conn.SessionStateConnecting)
				p := receivePTY(t, prompts)
				if p.Kind != "credential" || len(p.Need) != 1 || p.Need[0] != "password" || p.RequestIDs[0] != "resume" {
					t.Fatalf("unexpected recovery prompt %+v", p)
				}
				if name == "cancel password" {
					answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialCancelled})
					readPTYError(t, wire, conn.ErrCodeCancelled)
					assertHostedEOF(t, wire)
					if len(next.Load().shells) != 0 {
						t.Fatal("started another shell after user cancellation")
					}
					return
				}
				answerPTYPrompt(t, s, p, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: password})
				control := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
				if control.Type != conn.PTYControlTypeShellReplaced {
					t.Fatalf("control = %+v", control)
				}
				checkSSHPTYRoute(t, wire)
			}
			waitStreamState(t, events, sid, conn.SessionStateConnected)
			checkPTYOutputGen(t, wire, 2, uint64(len(ptyGreeting)))
			if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != ptyGreeting {
				t.Fatalf("replacement data = %q", got)
			}
			info, ok := s.sshHost.Lookup(id).SnapshotInfo()
			if !ok || info.CurrentOffset != uint64(2*len(ptyGreeting)) {
				t.Fatalf("non-contiguous output %+v", info)
			}
			if err := frame.NewWriter(wire).WriteCloseRequest("req-reconnect-close"); err != nil {
				t.Fatal(err)
			}
			readPTYError(t, wire, conn.ErrCodeInternal)
			assertHostedEOF(t, wire)
		})
	}
}

func TestPTYTicketLabelLimits(t *testing.T) {
	labels := map[string]string{strings.Repeat("x", 65): "a"}
	for _, invalid := range []map[string]string{labels, {"key": strings.Repeat("中", 86)}} {
		opts := conn.PTYTicketOptions{Labels: invalid}
		req := conn.TicketRequest{Kind: conn.StreamKindPTY, PTY: &opts}
		if err := normalizeTicket(&req); err == nil || conn.ToAPIError(err, "").Code != conn.ErrCodeInvalidRequest {
			t.Fatalf("label error = %v", err)
		}
		opts.Resume = &conn.PTYResumeOptions{PTYSessionID: "existing", AttachIntent: conn.PTYAttachIntentObserve}
		if err := normalizeTicket(&req); err != nil {
			t.Fatalf("labels on resume: %v", err)
		}
	}
}

func TestPeerPTYClampsReplayFrom(t *testing.T) {
	peer, server := peerPTYPipe(t)
	s := newPeerPTYService(t, Hooks{OpenPeerStream: func(_ context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
		if req.ResumeOffset != 2 || req.Name != "" || req.Labels != nil {
			return nil, proto.StreamOpenResponse{}, invalidRequest("unexpected resume options")
		}
		return peer, proto.StreamOpenResponse{
			OK: true, ShellGeneration: 1, Resumed: true, BaseOffset: 11, CurrentOffset: 15,
			RouteKind: proto.RouteMeshDirect, Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive,
			AccessScope: proto.PTYAccessScopeOwner,
		}, nil
	}})
	ticket := issueStreamTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindPTY, Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
		PTY: &conn.PTYTicketOptions{Name: "ignored", Labels: map[string]string{"a": "b"}, Resume: &conn.PTYResumeOptions{
			PTYSessionID: "test", ResumeOffset: 2, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: "lease-clamp",
		}}})
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	if start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire); start.ReplayFrom != 11 || start.ReplayUntil != 15 || start.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatal(start)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	if err := frame.NewWriter(server).WriteData([]byte("rest")); err != nil {
		t.Fatal(err)
	}
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "rest" {
		t.Fatal(got)
	}
	if err := frame.NewWriter(server).WriteExit(0); err != nil {
		t.Fatal(err)
	}
	readStreamFrame(t, wire, proto.PTYFrameExit)
}

func TestHostedPTYAdvertisesActualReplayAfterGap(t *testing.T) {
	process := testkit.NewFakePTYHandle()
	host := ptyhost.NewHost(ptyhost.WithRingCapacity(10), ptyhost.WithStarter(
		func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) { return process, nil },
	))
	t.Cleanup(host.CloseAll)
	s := newHTTPContractService(t, Hooks{PTYHost: host})
	wire := openTestStream(t, s, conn.StreamKindPTY, requestHostedTicket(t, s, nil).Ticket)
	id := checkHostedPTYStart(t, wire, false)
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	const output = "discarded line\nkept\n"
	feedHostedOutput(t, process, output)
	process.Finish(7)
	if code := host.Lookup(id).WaitExit(); code != 7 {
		t.Fatalf("exit = %d", code)
	}
	ticket := requestHostedTicket(t, s, &conn.PTYResumeOptions{PTYSessionID: id, ResumeOffset: 1, AttachIntent: conn.PTYAttachIntentObserve})
	wire = openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	first := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if !first.Resumed || first.ReplayFrom != uint64(len("discarded line\n")) || first.ReplayUntil != uint64(len(output)) {
		t.Fatalf("aligned start = %+v", first)
	}
	readHostedFrame(t, wire, proto.PTYFrameControl)
	checkPTYOutputGen(t, wire, 1, first.ReplayFrom)
	if replay := string(readHostedFrame(t, wire, proto.PTYFrameData)); replay != output[first.ReplayFrom:] {
		t.Fatalf("replay = %q", replay)
	}
	readHostedFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
}

func TestPTYSessionChangesReplayAndSnapshot(t *testing.T) {
	s, _, process := newHostedTestService(t)
	issued := requestHostedTicket(t, s, nil)
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	id := checkHostedPTYStart(t, wire, false)
	route := "pty-sessions/" + id
	if res := requestHTTP(t, s, http.MethodPatch, route, []byte(`{"name":"Build"}`)); res.Code != http.StatusOK {
		t.Fatal(res.Body)
	}
	process.Finish(17)
	readHostedFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
	snap, sub := s.events.subscribe(eventCursor{})
	defer s.events.disconnect(sub)
	if len(snap) != 3 || snap[1].kind != conn.SSEEventPTYSession {
		t.Fatalf("snapshot entries = %v", snap)
	}
	last := decodeHTTPContract[conn.PTYSessionInfo](t, snap[1].data)
	if last.PTYSessionID != id || !last.Exited || *last.ExitCode != 17 || len(last.Attachments) != 0 {
		t.Fatalf("snapshot = %+v", last)
	}
	if res := requestHTTP(t, s, http.MethodDelete, route, nil); res.Code != http.StatusNoContent {
		t.Fatal(res.Body)
	}
	replay, sub2 := s.events.subscribe(eventCursor{epoch: s.events.epoch, seq: 1})
	defer s.events.disconnect(sub2)
	var got []conn.PTYSessionInfo
	removed := 0
	for _, e := range replay {
		switch e.kind {
		case conn.SSEEventPTYSession:
			got = append(got, decodeHTTPContract[conn.PTYSessionInfo](t, e.data))
		case conn.SSEEventPTYSessionRemoved:
			if decodeHTTPContract[conn.PTYSessionRemoved](t, e.data).PTYSessionID != id {
				t.Fatal("wrong removed id")
			}
			removed++
		}
	}
	if len(got) != 5 || len(got[0].Attachments) != 0 || len(got[1].Attachments) != 1 || got[2].Name != "Build" || !got[3].Exited || len(got[4].Attachments) != 0 || removed != 1 {
		t.Fatalf("changes=%+v removals=%d", got, removed)
	}
	empty, sub3 := s.events.subscribe(eventCursor{})
	defer s.events.disconnect(sub3)
	if len(empty) != 2 {
		t.Fatal("removed session in snapshot")
	}
}

// The SSH identity changed after the last client left. No prompt may target
// that old stream, even when the first returning client leaves mid-prompt.
func TestSSHCoreHostKeyPromptMovesToNextAttachment(t *testing.T) {
	first := newPTYSSHFixture(t, "", nil)
	second := newPTYSSHFixture(t, "", nil)
	var backend atomic.Pointer[ptySSHFixture]
	backend.Store(first)
	s, target := newPTYStreamService(t, backend.Load)
	prompts := watchPTYProvider(t, s)
	trustPTYFixture(t, s, target, first)
	id, issued, pc, lease := detachSSHFixture(t, s, target)
	states, stop := s.ptyLifecycle.States(issued.SessionID)
	defer stop()
	expect := func(want conn.SessionState) conn.StateEvent {
		t.Helper()
		got := receivePTY(t, states)
		if got.State != want {
			t.Fatalf("state = %+v, want %v", got, want)
		}
		return got
	}
	expect(conn.SessionStateConnected)
	backend.Store(second)
	pc.Invalidate()
	expect(conn.SessionStateReconnecting)
	s.NotifyEnvironment(conn.EnvWake)
	expect(conn.SessionStateConnecting)
	wait := func() {
		t.Helper()
		state := expect(conn.SessionStateReconnecting)
		if state.Error == nil || state.Error.Code != conn.ErrCodeHostKeyChanged || state.RetryInSeconds != 0 {
			t.Fatalf("waiting for host key confirmation: %+v", state)
		}
	}
	wait()
	attach := func() (net.Conn, ptyProviderPrompt) {
		t.Helper()
		wire, sid, renewed := resumeSSHFixture(t, s, target, id, lease)
		lease = renewed
		expect(conn.SessionStateConnecting)
		prompt := receivePTY(t, prompts)
		if prompt.SessionID != sid || prompt.Kind != sshcore.PromptHostKeyChanged {
			t.Fatalf("prompt owner or kind: %+v", prompt)
		}
		return wire, prompt
	}
	wire, old := attach()
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)
	wait()
	wire, prompt := attach()
	if prompt.PromptID == old.PromptID {
		t.Fatal("reused cancelled prompt")
	}
	answerPTYPrompt(t, s, prompt, conn.PromptRespondRequest{Accepted: true})
	// P2-11 B.21 K5-4: confirming the replacement advances the trust revision
	// and invalidates transports verified under the old one. Recovery fixed to
	// the original identity never continues under the new key, so the hosted
	// PTY ends and a new operation is required.
	failed := expect(conn.SessionStateFailed)
	if failed.Error == nil || failed.Error.Code != conn.ErrCodePolicyDenied {
		t.Fatalf("after host key replacement: %+v", failed)
	}
	readPTYError(t, wire, conn.ErrCodePolicyDenied)
	assertHostedEOF(t, wire)
}

// Guests may observe the hosted state but must never represent local demand
// for a new SSH authentication, even with a valid local provider header.
func TestHostedPTYGuestCannotOwnRecoveryPrompt(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	key := testProviderKey(t, s)
	prompts := watchPTYProvider(t, s)
	guest := &session{id: "guest", ctx: t.Context(), interactive: true, provider: key, requestID: "guest-request"}
	owner := &session{id: "owner", ctx: t.Context(), interactive: true, provider: key, requestID: "owner-request"}
	h := &sshCorePTY{service: s, changed: make(chan struct{}), attached: make(map[*session]bool), business: &sshBusiness{provider: key, identity: sshcore.IdentityContext{ReuseDomain: "app"}}}
	s.mu.Lock()
	s.sessions[guest.id], s.sessions[owner.id] = guest, owner
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.sessions, guest.id)
		delete(s.sessions, owner.id)
		s.mu.Unlock()
	}()
	h.bindAttachment(guest, false)
	if got, _ := h.promptOwner(); got != nil {
		t.Fatal("guest became recovery participant")
	}
	detached := h.recoveryBusiness(&session{})
	if detached.provider.Instance != "" || detached.requestID != "" || len(prompts) != 0 {
		t.Fatal("guest inherited provider")
	}
	h.bindAttachment(owner, true)
	got, _ := h.promptOwner()
	if got != owner {
		t.Fatal("wrong recovery owner")
	}
	if b := h.recoveryBusiness(got); b.provider != key || b.requestID != owner.requestID {
		t.Fatal("owner did not bind its active request")
	}
	owner.provider.Generation++
	if b := h.recoveryBusiness(owner); b.provider.Instance != "" || b.requestID != "" {
		t.Fatal("stale account accepted")
	}
}
