package connsvc

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func TestHostedPTYAttachResizeDetachResumeAndClose(t *testing.T) {
	s, host, process := newHostedTestService(t)
	first := requestHostedTicket(t, s, nil)
	stream := openTestStream(t, s, conn.StreamKindPTY, first.Ticket)
	start := checkHostedPTYStartSession(t, stream, false)
	id := start.PTYSessionID

	const initial = "initial output"
	feedHostedOutput(t, process, initial)
	checkPTYOutputGen(t, stream, 1, 0)
	if data := readHostedFrame(t, stream, proto.PTYFrameData); string(data) != initial {
		t.Fatalf("initial output = %q", data)
	}
	writer := frame.NewWriter(stream)
	if err := writer.WriteResize(140, 47); err != nil {
		t.Fatal(err)
	}
	if err := writer.WriteData([]byte("input")); err != nil {
		t.Fatal(err)
	}
	if err := writer.WritePing(); err != nil {
		t.Fatal(err)
	}
	sawSize, sawPong := false, false
	for !sawSize || !sawPong {
		kind, payload, err := frame.Read(stream)
		if err != nil {
			t.Fatal(err)
		}
		switch kind {
		case proto.PTYFrameControl:
			size := decodeHTTPContract[conn.PTYOutputSizeControlMessage](t, payload)
			if size.Type != conn.PTYControlTypeOutputSize || size.Cols != 140 || size.Rows != 47 || size.AtOffset != uint64(len(initial)) {
				t.Fatalf("outputSize = %+v", size)
			}
			sawSize = true
		case proto.PTYFramePong:
			sawPong = true
		default:
			t.Fatalf("frame = %d %q", kind, payload)
		}
	}
	assertHostedInput(t, process)
	if err := writer.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, stream, conn.ErrCodeCancelled)
	assertHostedEOF(t, stream)
	if host.Lookup(id) == nil {
		t.Fatal("detach terminated the shell")
	}

	const replay = "detached output"
	feedHostedOutput(t, process, replay)
	resume := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: id,
		ResumeOffset: uint64(len(initial)),
		AttachIntent: conn.PTYAttachIntentAuto,
		ControlLease: start.Control.ControlLease,
	})
	reattached := openTestStream(t, s, conn.StreamKindPTY, resume.Ticket)
	resumedStart := checkHostedPTYStartSession(t, reattached, true)
	if resumedStart.PTYSessionID != id || resumedStart.Control.Role != proto.PTYRoleController {
		t.Fatalf("resumed PTY start = %+v, want controller for %q", resumedStart, id)
	}
	checkPTYOutputGen(t, reattached, 1, uint64(len(initial)))
	if data := readHostedFrame(t, reattached, proto.PTYFrameData); string(data) != replay {
		t.Fatalf("resumed output = %q, want %q", data, replay)
	}
	if err := frame.NewWriter(reattached).WriteCloseRequest("req-hosted-1"); err != nil {
		t.Fatal(err)
	}
	readHostedFrame(t, reattached, proto.PTYFrameExit)
	assertHostedEOF(t, reattached)
	assertHostedTerminated(t, host, process, id)
}

func TestHostedPTYSessionAPIClose(t *testing.T) {
	s, host, process := newHostedTestService(t)
	issued := requestHostedTicket(t, s, nil)
	stream := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	id := checkHostedPTYStart(t, stream, false)

	res := requestHTTP(t, s, http.MethodPost, "sessions/"+issued.SessionID+"/close", nil)
	closed := assertHTTPGolden[conn.SessionCloseResponse](t, res, http.StatusOK, "sessions.close")
	if !closed.Closed {
		t.Fatal("active stream did not close")
	}
	readPTYError(t, stream, conn.ErrCodeCancelled)
	assertHostedEOF(t, stream)
	assertHostedTerminated(t, host, process, id)
}

func TestHostedPTYRejectsUnavailableReplayOffsetOnStream(t *testing.T) {
	s, _, _ := newHostedTestService(t)
	issued := requestHostedTicket(t, s, nil)
	stream := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	id := checkHostedPTYStart(t, stream, false)

	resumed := requestHostedTicket(t, s, &conn.PTYResumeOptions{PTYSessionID: id, ResumeOffset: 1, AttachIntent: conn.PTYAttachIntentObserve})
	badStream := openTestStream(t, s, conn.StreamKindPTY, resumed.Ticket)
	readPTYError(t, badStream, conn.ErrCodeInvalidRequest)
	assertHostedEOF(t, badStream)
}

func TestHostedPTYCanReattachAfterAppWriteFails(t *testing.T) {
	s, host, process := newHostedTestService(t)
	issued := requestHostedTicket(t, s, nil)
	local, client := peerPTYPipe(t)
	r := httptest.NewRequest(http.MethodGet, "/v1/conn/stream/pty?ticket="+issued.Ticket, nil)
	r.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	r.Header.Set("Connection", "Upgrade")
	r.Header.Set("Upgrade", "sshmon-bridge")
	go s.Handler().ServeHTTP(pipeStreamRecorder{httptest.NewRecorder(), failingHostedPTYOutput{local}}, r)
	reader := bufio.NewReader(client)
	response, err := http.ReadResponse(reader, r)
	if err != nil || response.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("HTTP upgrade = %v, %v", response, err)
	}
	id := checkHostedPTYStart(t, reader, false)
	feedHostedOutput(t, process, "retained output")
	checkPTYOutputGen(t, reader, 1, 0)
	assertHostedEOF(t, reader)
	if host.Lookup(id) == nil {
		t.Fatal("failed App write terminated the hosted PTY")
	}
	resumed := requestHostedTicket(t, s, &conn.PTYResumeOptions{PTYSessionID: id, AttachIntent: conn.PTYAttachIntentObserve})
	stream := openTestStream(t, s, conn.StreamKindPTY, resumed.Ticket)
	if got := checkHostedPTYStart(t, stream, true); got != id {
		t.Fatalf("resumed %s, want %s", got, id)
	}
	checkPTYOutputGen(t, stream, 1, 0)
	if got := readHostedFrame(t, stream, proto.PTYFrameData); string(got) != "retained output" {
		t.Fatalf("resumed output = %q", got)
	}
}

type failingHostedPTYOutput struct{ net.Conn }

func (w failingHostedPTYOutput) Write(p []byte) (int, error) {
	if len(p) > 0 && p[0] == proto.PTYFrameData {
		return 0, io.ErrClosedPipe
	}
	return w.Conn.Write(p)
}

func TestHostedPTYProcessExitPublishesExitCode(t *testing.T) {
	s, _, process := newHostedTestService(t)
	server := httptest.NewServer(s.Handler())
	t.Cleanup(server.Close)
	events := openEventTestStream(t, server)
	issued := requestHostedTicket(t, s, nil)
	stream := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	checkHostedPTYStart(t, stream, false)

	process.Finish(7)
	exit := decodeHTTPContract[frame.ExitPayload](t, readHostedFrame(t, stream, proto.PTYFrameExit))
	if exit.ExitCode != 7 {
		t.Fatalf("PTY exit frame = %+v", exit)
	}
	for {
		event := events.next(t)
		if event.kind != conn.SSEEventState {
			continue
		}
		state := decodeHTTPContract[conn.StateEvent](t, event.data)
		if state.SessionID == issued.SessionID && state.State == conn.SessionStateClosed {
			if state.ExitCode == nil || *state.ExitCode != exit.ExitCode {
				t.Fatalf("closed event did not carry the process exit code: %+v", state)
			}
			break
		}
	}
	assertHostedEOF(t, stream)
}

func newHostedTestService(t *testing.T) (*Service, *ptyhost.Host, *testkit.FakePTYHandle) {
	t.Helper()
	process := testkit.NewFakePTYHandle()
	host := ptyhost.NewHost(ptyhost.WithStarter(func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return process, nil
	}))
	t.Cleanup(host.CloseAll)
	return newHTTPContractService(t, Hooks{PTYHost: host}), host, process
}

func requestHostedTicket(t *testing.T, s *Service, resume *conn.PTYResumeOptions) conn.TicketResponse {
	t.Helper()
	params := conn.TicketRequest{
		Target: conn.ConnectionTarget{Local: true},
		Kind:   conn.StreamKindPTY,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm-256color", Resume: resume},
	}
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, params))
	if res.Code != http.StatusOK {
		t.Fatalf("local PTY ticket returned %d: %s", res.Code, res.Body)
	}
	return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
}

func checkHostedPTYStart(t *testing.T, stream io.Reader, resumed bool) string {
	t.Helper()
	return checkHostedPTYStartSession(t, stream, resumed).PTYSessionID
}

func checkHostedPTYStartSession(t *testing.T, stream io.Reader, resumed bool) conn.PTYSessionControlMessage {
	t.Helper()
	session := decodeHTTPContract[conn.PTYSessionControlMessage](t, readHostedFrame(t, stream, proto.PTYFrameControl))
	if session.Type != conn.PTYControlTypeSession || session.PTYSessionID == "" || session.Resumed != resumed ||
		session.ReplayUntil < session.ReplayFrom || !session.Control.Valid() || session.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("PTY session preamble = %+v", session)
	}
	route := decodeHTTPContract[conn.PTYRouteControlMessage](t, readHostedFrame(t, stream, proto.PTYFrameControl))
	if err := route.Route.Validate(); err != nil {
		t.Fatal(err)
	}
	if route.Type != conn.PTYControlTypeRoute || route.Route.Kind != proto.RouteLocal ||
		route.Route.RTTms != -1 || route.Route.ObservedAt.IsZero() {
		t.Fatalf("local route preamble = %+v", route)
	}
	return session
}

func readHostedFrame(t *testing.T, stream io.Reader, want byte) []byte {
	t.Helper()
	for {
		kind, payload, err := frame.Read(stream)
		if err != nil {
			t.Fatalf("read PTY frame = %d %q %v, want %d", kind, payload, err, want)
		}
		if kind == proto.PTYFrameControl && want != proto.PTYFrameControl && controlType(payload) == proto.PTYControlOutputSize {
			continue
		}
		if kind != want {
			t.Fatalf("read PTY frame = %d %q %v, want %d", kind, payload, err, want)
		}
		return payload
	}
}

func controlType(payload []byte) string {
	var header struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(payload, &header) != nil {
		return ""
	}
	return header.Type
}

func feedHostedOutput(t *testing.T, process *testkit.FakePTYHandle, output string) {
	t.Helper()
	done := make(chan error, 1)
	go func() {
		_, err := io.WriteString(process.OutW, output)
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("host did not read PTY process output")
	}
}

func assertHostedInput(t *testing.T, process *testkit.FakePTYHandle) {
	t.Helper()
	process.Mu.Lock()
	defer process.Mu.Unlock()
	if n := len(process.ResizeCalls); n == 0 || process.ResizeCalls[n-1] != [2]uint16{140, 47} {
		t.Fatalf("resize was not delivered: %v", process.ResizeCalls)
	}
	if got := process.Written.String(); got != "input" {
		t.Fatalf("PTY stdin = %q", got)
	}
}

func assertHostedEOF(t *testing.T, stream io.Reader) {
	t.Helper()
	if _, _, err := frame.Read(stream); !errors.Is(err, io.EOF) {
		t.Fatalf("want EOF from closed attachment, got %v", err)
	}
}

func readPTYError(t *testing.T, stream io.Reader, want conn.ErrorCode) conn.APIError {
	t.Helper()
	for {
		raw := readHostedFrame(t, stream, proto.PTYFrameControl)
		if controlType(raw) == proto.PTYControlOutputSize {
			continue
		}
		message := decodeHTTPContract[conn.PTYErrorControlMessage](t, raw)
		if message.Type != conn.PTYControlTypeError || message.Error.Code != want {
			t.Fatalf("PTY error = %+v, want %s", message, want)
		}
		return message.Error
	}
}

func assertHostedTerminated(t *testing.T, host *ptyhost.Host, process *testkit.FakePTYHandle, id string) {
	t.Helper()
	select {
	case <-process.WaitDone:
	case <-time.After(5 * time.Second):
		t.Fatal("PTY process was not terminated")
	}
	if host.Lookup(id) != nil {
		t.Fatal("closed PTY remains in the host")
	}
}
