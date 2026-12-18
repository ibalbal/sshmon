//go:build darwin && !ios

package mobile

import (
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestRuntimeConnectDarwinSocketNoSigpipe(t *testing.T) {
	rt := newTestRuntime(t)
	fd, err := rt.Connect()
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	enabled, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NOSIGPIPE)
	if err != nil || enabled != 1 {
		t.Fatalf("Swift socket SO_NOSIGPIPE = %d, %v", enabled, err)
	}
}

func TestRuntimeConnectMASPTYDetachAndResume(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SHELL", "/bin/sh")
	rt := newTestRuntime(t)
	client := runtimeHTTPClient(t, rt)
	initial := openRuntimeLocalPTY(t, client, nil)
	start := runtimePTYPreamble(t, initial, false)
	id := start.PTYSessionID
	writer := frame.NewWriter(initial)
	if err := writer.WriteData([]byte("value=mobile; printf '<%s>%s\\n' \"$value\" 'started'\n")); err != nil {
		t.Fatal(err)
	}
	offset := readRuntimePTYThrough(t, initial, "<mobile>started")
	if err := writer.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	offset += drainRuntimePTY(t, initial)

	resumed := openRuntimeLocalPTY(t, client, &conn.PTYResumeOptions{
		PTYSessionID: id, ResumeOffset: offset,
		AttachIntent: conn.PTYAttachIntentAuto, ControlLease: start.Control.ControlLease,
	})
	if resumedStart := runtimePTYPreamble(t, resumed, true); resumedStart.PTYSessionID != id || resumedStart.Control.Role != proto.PTYRoleController {
		t.Fatalf("resumed PTY session = %+v, want controller for %q", resumedStart, id)
	}
	writer = frame.NewWriter(resumed)
	if err := writer.WriteData([]byte("printf '<%s>%s\\n' \"$value\" 'resumed'\n")); err != nil {
		t.Fatal(err)
	}
	readRuntimePTYThrough(t, resumed, "<mobile>resumed")
	if err := writer.WriteCloseRequest("req-mobile-close"); err != nil {
		t.Fatal(err)
	}
	drainRuntimePTY(t, resumed)
}

func openRuntimeLocalPTY(t *testing.T, client *http.Client, resume *conn.PTYResumeOptions) io.ReadWriteCloser {
	t.Helper()
	var ticket conn.TicketResponse
	runtimeJSON(t, client, http.MethodPost, "ticket", conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: conn.ConnectionTarget{Local: true},
		PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm", Resume: resume},
	}, http.StatusOK, &ticket)
	return openRuntimeStream(t, client, conn.StreamKindPTY, ticket.Ticket)
}

func runtimePTYPreamble(t *testing.T, wire io.Reader, resumed bool) conn.PTYSessionControlMessage {
	t.Helper()
	kind, payload, err := frame.Read(wire)
	if err != nil || kind != proto.PTYFrameControl {
		t.Fatalf("PTY session frame = %d %q %v", kind, payload, err)
	}
	session := decodeRuntimeFrame[conn.PTYSessionControlMessage](t, payload)
	if session.Type != conn.PTYControlTypeSession || session.PTYSessionID == "" || session.Resumed != resumed {
		t.Fatalf("PTY session preamble = %+v, want resumed=%v", session, resumed)
	}
	kind, payload, err = frame.Read(wire)
	if err != nil || kind != proto.PTYFrameControl {
		t.Fatalf("PTY route frame = %d %q %v", kind, payload, err)
	}
	route := decodeRuntimeFrame[conn.PTYRouteControlMessage](t, payload)
	if route.Type != conn.PTYControlTypeRoute || route.Route.Kind != proto.RouteLocal {
		t.Fatalf("PTY route preamble = %+v", route)
	}
	return session
}

func readRuntimePTYThrough(t *testing.T, wire io.Reader, marker string) uint64 {
	t.Helper()
	var output strings.Builder
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			t.Fatalf("waiting for PTY output %q, got %q: %v", marker, output.String(), err)
		}
		if kind == proto.PTYFrameData {
			output.Write(payload)
			if strings.Contains(output.String(), marker) {
				return uint64(output.Len())
			}
		}
	}
}

func drainRuntimePTY(t *testing.T, wire io.Reader) uint64 {
	t.Helper()
	var offset uint64
	for {
		kind, payload, err := frame.Read(wire)
		if errors.Is(err, io.EOF) {
			return offset
		}
		if err != nil {
			t.Fatalf("waiting for PTY stream close: %v", err)
		}
		if kind == proto.PTYFrameData {
			offset += uint64(len(payload))
		}
	}
}
