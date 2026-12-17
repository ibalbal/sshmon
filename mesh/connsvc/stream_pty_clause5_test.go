package connsvc

import (
	"bufio"
	"context"
	"io"
	"net/http"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func TestClause5ResumeTicketValidationBeforeSideEffects(t *testing.T) {
	s, host, _ := newHostedTestService(t)
	cases := []struct {
		name string
		body string
	}{
		{"missingAttachIntent", `{"target":{"local":true},"kind":"pty","pty":{"cols":80,"rows":24,"term":"xterm","resume":{"ptySessionId":"s1","resumeOffset":0}}}`},
		{"invalidAttachIntent", `{"target":{"local":true},"kind":"pty","pty":{"cols":80,"rows":24,"term":"xterm","resume":{"ptySessionId":"s1","resumeOffset":0,"attachIntent":"takeover"}}}`},
		{"observeWithControlLease", `{"target":{"local":true},"kind":"pty","pty":{"cols":80,"rows":24,"term":"xterm","resume":{"ptySessionId":"s1","resumeOffset":0,"attachIntent":"observe","controlLease":"lease-1"}}}`},
		{"emptyControlLease", `{"target":{"local":true},"kind":"pty","pty":{"cols":80,"rows":24,"term":"xterm","resume":{"ptySessionId":"s1","resumeOffset":0,"attachIntent":"auto","controlLease":""}}}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			res := requestHTTP(t, s, http.MethodPost, "ticket", []byte(tc.body))
			assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeInvalidRequest)
		})
	}
	if host.ActiveCount() != 0 {
		t.Fatalf("invalid resume tickets created side effects: active=%d", host.ActiveCount())
	}
}

func TestClause5LocalHostedResumeRoleAndUndeliveredDemotion(t *testing.T) {
	s, host, _ := newHostedTestService(t)
	firstTicket := requestHostedTicket(t, s, nil)
	w1 := openTestStream(t, s, conn.StreamKindPTY, firstTicket.Ticket)
	_ = w1.SetDeadline(time.Now().Add(10 * time.Second))
	start1 := checkHostedPTYStartSession(t, w1, false)
	lease1 := start1.Control.ControlLease
	if start1.Control.Role != proto.PTYRoleController || lease1 == "" {
		t.Fatalf("initial local hosted start = %+v", start1)
	}
	sess := host.Lookup(start1.PTYSessionID)
	if sess == nil {
		t.Fatal("missing hosted session")
	}

	// Explicit observe resume always attaches as observer with empty lease.
	obsTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentObserve,
	})
	wObs := openTestStream(t, s, conn.StreamKindPTY, obsTicket.Ticket)
	_ = wObs.SetDeadline(time.Now().Add(10 * time.Second))
	obsStart := checkHostedPTYStartSession(t, wObs, true)
	if obsStart.Control.Role != proto.PTYRoleObserver || obsStart.Control.ControlLease != "" {
		t.Fatalf("observe resume = %+v, want observer without lease", obsStart)
	}

	// Another controller takes over on host, invalidating lease1, then detaches so controller slot is vacant.
	// Note: w1 NEVER reads the demotion presence_update before disconnecting.
	takeoverCli, takeoverSrv := peerPTYPipe(t)
	takeoverDone := make(chan struct{})
	go func() {
		defer close(takeoverDone)
		sess.AttachWithCaller(t.Context(), takeoverSrv, ptyhost.Caller{Local: true, DeviceName: "Local2"}, proto.StreamOpenRequest{
			ClientInstanceID: "takeover-local", AttachMode: proto.PTYAttachTakeover,
		}, proto.RouteLocal, true)
	}()
	t.Cleanup(func() {
		_ = takeoverCli.Close()
		_ = takeoverSrv.Close()
		waitPeerMigrationSignal(t, takeoverDone, "takeover cleanup")
	})
	var tkResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(takeoverCli), frame.MaxHeaderLine, &tkResp); err != nil || !tkResp.OK || tkResp.Role != proto.PTYRoleController {
		t.Fatalf("takeover resp = %+v err=%v", tkResp, err)
	}

	// Disconnect w1 (undelivered demotion!) AND detach takeover controller + observer so controllerID == 0.
	_ = w1.Close()
	_ = wObs.Close()
	if err := frame.NewWriter(takeoverCli).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, takeoverDone, "takeover detach")

	// Resume with invalidated lease1 while controller slot is vacant -> MUST stay observer.
	staleTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: lease1,
	})
	wStale := openTestStream(t, s, conn.StreamKindPTY, staleTicket.Ticket)
	_ = wStale.SetDeadline(time.Now().Add(10 * time.Second))
	staleStart := checkHostedPTYStartSession(t, wStale, true)
	if staleStart.Control.Role != proto.PTYRoleObserver || staleStart.Control.ControlLease != "" {
		t.Fatalf("stale-lease local resume auto-promoted: %+v", staleStart)
	}
	_ = wStale.Close()

	// Resume with auto + empty lease while slot vacant -> MUST also stay observer.
	emptyLeaseTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentAuto,
	})
	wEmpty := openTestStream(t, s, conn.StreamKindPTY, emptyLeaseTicket.Ticket)
	_ = wEmpty.SetDeadline(time.Now().Add(10 * time.Second))
	emptyStart := checkHostedPTYStartSession(t, wEmpty, true)
	if emptyStart.Control.Role != proto.PTYRoleObserver || emptyStart.Control.ControlLease != "" {
		t.Fatalf("empty-lease local resume auto-promoted: %+v", emptyStart)
	}
	_ = wEmpty.Close()

	// Resume with valid tkResp.ControlLease -> restores controller.
	validTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: tkResp.ControlLease,
	})
	wValid := openTestStream(t, s, conn.StreamKindPTY, validTicket.Ticket)
	_ = wValid.SetDeadline(time.Now().Add(10 * time.Second))
	validStart := checkHostedPTYStartSession(t, wValid, true)
	if validStart.Control.Role != proto.PTYRoleController || validStart.Control.ControlLease == "" || validStart.Control.ControlLease == tkResp.ControlLease {
		t.Fatalf("valid-lease local resume = %+v, want controller", validStart)
	}
	_ = wValid.Close()
}

func TestClause5PeerNewBridgeResumeAndUndeliveredDemotion(t *testing.T) {
	handle := newPeerTestGenHandle()
	host := ptyhost.NewHost(ptyhost.WithRingCapacity(4096), ptyhost.WithStarter(func(uint16, uint16, ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return handle, nil
	}))
	t.Cleanup(func() {
		handle.Terminate()
		host.CloseAll()
	})

	peerCallerA := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-nb", NodeID: "iphone-a", DeviceName: "iPhone A"}
	peerCallerB := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-nb", NodeID: "mac-b", DeviceName: "Mac B"}
	var mu sync.Mutex
	var sess *ptyhost.Session

	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			mu.Lock()
			cur := sess
			mu.Unlock()
			resumed := req.AttachMode != proto.PTYAttachCreate
			if !resumed {
				created, _, err := host.GetOrCreate(req.SessionID, peerCallerA, ptyhost.CreateOptions{Cols: 80, Rows: 24})
				if err != nil {
					return nil, proto.StreamOpenResponse{}, err
				}
				mu.Lock()
				sess = created
				cur = created
				mu.Unlock()
			}
			connStream, resp, _, _, err := attachRealHostPeerLeg(t, cur, peerCallerA, req, resumed, proto.RouteMeshDirect)
			return connStream, resp, err
		},
	})

	// Bridge #1 creates session and obtains lease1.
	t1 := issuePeerPTYTicket(t, s)
	w1 := openTestStream(t, s, conn.StreamKindPTY, t1.Ticket)
	_ = w1.SetDeadline(time.Now().Add(10 * time.Second))
	start1 := nextPeerPTYControl[conn.PTYSessionControlMessage](t, w1)
	checkPeerPTYRoute(t, w1, proto.RouteMeshDirect)
	lease1 := start1.Control.ControlLease
	if start1.Control.Role != proto.PTYRoleController || lease1 == "" {
		t.Fatalf("bridge 1 start = %+v", start1)
	}

	// Bridge #2 (new bridge!) resumes with auto + valid lease1 -> restores controller.
	t2 := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
		PTY: &conn.PTYTicketOptions{Resume: &conn.PTYResumeOptions{
			PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: lease1,
		}},
	})
	w2 := openTestStream(t, s, conn.StreamKindPTY, t2.Ticket)
	_ = w2.SetDeadline(time.Now().Add(10 * time.Second))
	start2 := nextPeerPTYControl[conn.PTYSessionControlMessage](t, w2)
	checkPeerPTYRoute(t, w2, proto.RouteMeshDirect)
	if start2.Control.Role != proto.PTYRoleController || start2.Control.ControlLease == "" || start2.Control.ControlLease == lease1 {
		t.Fatalf("bridge 2 valid resume = %+v, want controller", start2)
	}
	_ = w1.Close()

	lease1 = start2.Control.ControlLease
	// Peer B takes over control on host (invalidating the renewed lease) and then detaches so controller slot is vacant,
	// while w2 NEVER reads its demotion notice before closing.
	bConn, bResp, _, bDone, err := attachRealHostPeerLeg(t, sess, peerCallerB, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: start1.PTYSessionID, ClientInstanceID: "mac-b-1", AttachMode: proto.PTYAttachTakeover,
	}, true, proto.RouteLocal)
	if err != nil || bResp.Role != proto.PTYRoleController {
		t.Fatalf("peer B takeover = %+v err=%v", bResp, err)
	}
	_ = w2.Close()
	if err := frame.NewWriter(bConn).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, bDone, "peer B detach")

	// Bridge #3 (new bridge!) resumes with invalidated lease1 while controller slot is vacant -> MUST stay observer.
	t3 := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
		PTY: &conn.PTYTicketOptions{Resume: &conn.PTYResumeOptions{
			PTYSessionID: start1.PTYSessionID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentAuto, ControlLease: lease1,
		}},
	})
	w3 := openTestStream(t, s, conn.StreamKindPTY, t3.Ticket)
	_ = w3.SetDeadline(time.Now().Add(10 * time.Second))
	start3 := nextPeerPTYControl[conn.PTYSessionControlMessage](t, w3)
	checkPeerPTYRoute(t, w3, proto.RouteMeshDirect)
	if start3.Control.Role != proto.PTYRoleObserver || start3.Control.ControlLease != "" {
		t.Fatalf("bridge 3 stale-lease resume auto-promoted: %+v", start3)
	}
	_ = w3.Close()
}
