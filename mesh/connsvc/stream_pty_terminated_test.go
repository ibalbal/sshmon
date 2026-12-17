package connsvc

import (
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func TestHostedPTYTerminationSurvivesDetachUntilRestart(t *testing.T) {
	s, host, process := newHostedTestService(t)
	issued := requestHostedTicket(t, s, nil)
	wire := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	id := checkHostedPTYStart(t, wire, false)
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, wire, conn.ErrCodeCancelled)
	assertHostedEOF(t, wire)

	plan := conn.RoutePlan{Candidates: []conn.RouteStep{{Kind: proto.RouteDirect}}}
	st := activeStream{service: s, ticket: &ticket{session: &session{plan: plan}}}
	_, err := st.resumeHostedPTY(host, ptyhost.Caller{Local: true}, &conn.PTYResumeOptions{PTYSessionID: id}, &proto.StreamOpenRequest{})
	if api, ok := err.(conn.APIError); !ok || api.Code != conn.ErrCodeInvalidRequest {
		t.Fatalf("target mismatch returned %v", err)
	}

	host.TerminateSession(id)
	assertHostedTerminated(t, host, process, id)
	resume := func(service *Service, want conn.ErrorCode) {
		t.Helper()
		req := requestHostedTicket(t, service, &conn.PTYResumeOptions{
			PTYSessionID: id, AttachIntent: conn.PTYAttachIntentObserve,
		})
		stream := openTestStream(t, service, conn.StreamKindPTY, req.Ticket)
		if got := readPTYError(t, stream, want); got.Retryable {
			t.Fatalf("unexpected retryable error: %+v", got)
		}
		assertHostedEOF(t, stream)
	}
	resume(s, conn.ErrCodeSessionTerminated)
	s.Close()
	next, _, _ := newHostedTestService(t)
	resume(next, conn.ErrCodeSessionNotFound)
}
