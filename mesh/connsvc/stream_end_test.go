package connsvc

import (
	"bufio"
	"context"
	"io"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func TestExecCommandInterruptionsCarryExitCodeAndError(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	for _, tc := range []struct {
		command string
		timeout int
		exit    int
		code    conn.ErrorCode
	}{
		{"exec output limit", 30, 1, conn.ErrCodeOutputLimitExceeded},
		{"exec command timeout", 1, 124, conn.ErrCodeTimedOut},
	} {
		t.Run(tc.command, func(t *testing.T) {
			issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
				Kind: conn.StreamKindExec, Target: target,
				Exec: &conn.ExecTicketOptions{Command: tc.command, TimeoutSeconds: tc.timeout},
			})
			wire := openTestStream(t, s, conn.StreamKindExec, issued.Ticket)
			readHostedFrame(t, wire, conn.ExecFrameRoute)
			exit := readExecTermination(t, wire)
			if exit.ExitCode == nil || *exit.ExitCode != tc.exit ||
				exit.Error == nil || exit.Error.Code != tc.code || exit.Error.Message == "" {
				t.Fatalf("exec termination = %+v, want status %d and %s", exit, tc.exit, tc.code)
			}
			assertHostedEOF(t, wire)
		})
	}
}

func readExecTermination(t *testing.T, wire io.Reader) conn.ExecExitPayload {
	t.Helper()
	for {
		kind, data, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		switch kind {
		case conn.ExecFrameExit:
			return decodeHTTPContract[conn.ExecExitPayload](t, data)
		case conn.ExecFrameStdout, conn.ExecFrameStderr:
		default:
			t.Fatalf("unexpected exec frame type %d", kind)
		}
	}
}

func TestMonitorCollectorExitEndsWithError(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor detail"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	lines := bufio.NewReader(wire)
	route := decodeHTTPContract[conn.MonitorRouteMessage](t, readMonitorTestLine(t, lines))
	if route.Kind != conn.MonitorKindRoute {
		t.Fatalf("first line = %+v, want route", route)
	}
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"detail"}` {
		t.Fatalf("collector line = %s", got)
	}
	assertMonitorFailureAndEOF(t, lines, conn.ErrCodeUnreachable, "")
}

func TestPeerMonitorOpenDenialIsTerminal(t *testing.T) {
	const peerID = "metrics-peer"
	s := newHTTPContractService(t, Hooks{
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Online: true, Direct: true, SupportsPeerMetrics: true}, id == peerID
		},
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return nil, proto.StreamOpenResponse{}, conn.APIError{
				Code: conn.ErrCodePolicyDenied, Message: "peer stream denied: expired",
				Stage: conn.StageRoute, Reason: proto.DenyExpired,
			}
		},
	})
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: conn.Target{PeerNodeID: peerID, PeerService: proto.PeerServicePeer},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	assertMonitorFailureAndEOF(t, bufio.NewReader(wire), conn.ErrCodePolicyDenied, proto.DenyExpired)
}

func TestMonitorCollectorCannotEmitTerminalError(t *testing.T) {
	s, target, _ := newAuxiliarySSHService(t)
	issued := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor reserved error"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, issued.Ticket)
	lines := bufio.NewReader(wire)
	_ = decodeHTTPContract[conn.MonitorRouteMessage](t, readMonitorTestLine(t, lines))
	assertMonitorFailureAndEOF(t, lines, conn.ErrCodeInternal, "")
}

func assertMonitorFailureAndEOF(t *testing.T, lines *bufio.Reader, code conn.ErrorCode, reason proto.DenyReason) {
	t.Helper()
	msg := decodeHTTPContract[conn.MonitorErrorMessage](t, readMonitorTestLine(t, lines))
	if msg.Kind != conn.MonitorKindError || msg.Error.Code != code ||
		msg.Error.Reason != reason || msg.Error.Message == "" {
		t.Fatalf("terminal monitor line = %+v, want %s (%s)", msg, code, reason)
	}
	if b, err := lines.ReadByte(); err != io.EOF {
		t.Fatalf("after terminal monitor line: byte %d, error %v, want EOF", b, err)
	}
}
