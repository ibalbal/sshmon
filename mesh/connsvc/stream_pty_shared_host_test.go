package connsvc

import (
	"bufio"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func newSharedHostTestService(t *testing.T, ownerCaller ptyhost.Caller) (*Service, *ptyhost.Host, *testkit.FakePTYHandle) {
	t.Helper()
	process := testkit.NewFakePTYHandle()
	host := ptyhost.NewHost(ptyhost.WithStarter(func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return process, nil
	}))
	t.Cleanup(host.CloseAll)
	s := newHTTPContractService(t, Hooks{
		PTYHost: host,
		LocalPTYCaller: func() (ptyhost.Caller, error) {
			return ownerCaller, nil
		},
	})
	return s, host, process
}

func attachGuestToSharedSession(
	t *testing.T,
	sess *ptyhost.Session,
	guest ptyhost.Caller,
) (io.ReadWriteCloser, *bufio.Reader, proto.StreamOpenResponse, <-chan struct{}) {
	t.Helper()
	cli, srv := peerPTYPipe(t)
	done := make(chan struct{})
	go func() {
		defer close(done)
		sess.AttachWithCaller(t.Context(), srv, guest, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			SessionID:        sess.ID(),
			Cols:             120,
			Rows:             40,
			ClientInstanceID: "guest-inst-1",
			DeviceName:       guest.DeviceName,
		}, proto.RouteMeshDirect, false)
	}()
	t.Cleanup(func() {
		_ = cli.Close()
		_ = srv.Close()
		waitPeerMigrationSignal(t, done, "guest shared attach cleanup")
	})
	br := bufio.NewReader(cli)
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &resp); err != nil || !resp.OK {
		t.Fatalf("guest attach openResp = %+v err=%v", resp, err)
	}
	return cli, br, resp, done
}

func readStreamControlMatching(t *testing.T, r io.Reader, pred func(proto.PTYControlPayload) bool) proto.PTYControlPayload {
	t.Helper()
	for {
		kind, payload, err := frame.Read(r)
		if err != nil {
			t.Fatalf("readStreamControlMatching: %v", err)
		}
		if kind != proto.PTYFrameControl {
			continue
		}
		var ctrl proto.PTYControlPayload
		if json.Unmarshal(payload, &ctrl) == nil && pred(ctrl) {
			return ctrl
		}
	}
}

func TestHostedSharedGuestPTYLocalOwnerWatchTakeoverDetachAndDelete(t *testing.T) {
	ownerCaller := ptyhost.Caller{
		Local:          true,
		Pub:            testkit.MustGenTestPubKey(t),
		UserID:         "user-owner",
		NodeID:         "node-host-mac",
		DeviceName:     "Host Mac",
		HostDeviceName: "Host Mac",
	}
	s, host, process := newSharedHostTestService(t, ownerCaller)

	expiry := time.Now().Add(time.Hour).UTC()
	guestCaller := ptyhost.Caller{
		Pub:            testkit.MustGenTestPubKey(t),
		IsGuest:        true,
		OwnerUserID:    "user-owner",
		UserID:         "user-guest",
		NodeID:         "node-guest-ipad",
		GrantID:        "grant-1",
		ShareID:        "share-1",
		ShareLabel:     "Pair Debug",
		ShareExpiresAt: &expiry,
		DeviceName:     "Guest iPad",
	}
	guestSess, _, err := host.GetOrCreate("guest-shared-1", guestCaller, ptyhost.CreateOptions{
		Cols:       120,
		Rows:       40,
		AttachMode: proto.PTYAttachCreate,
	})
	if err != nil {
		t.Fatalf("create guest shared session: %v", err)
	}
	guestConn, guestBR, guestResp, guestDone := attachGuestToSharedSession(t, guestSess, guestCaller)
	if guestResp.Role != proto.PTYRoleController || guestResp.AccessScope != proto.PTYAccessScopeGuest {
		t.Fatalf("guest openResp = %+v", guestResp)
	}
	feedHostedOutput(t, process, "guest-initial\r\n")

	// Local owner sees the shared session in GET /v1/conn/pty-sessions.
	listRes := requestHTTP(t, s, http.MethodGet, "pty-sessions", nil)
	list := decodeHTTPContract[conn.PTYSessionList](t, listRes.Body.Bytes())
	if listRes.Code != http.StatusOK || len(list.Sessions) != 1 ||
		list.Sessions[0].PTYSessionID != "guest-shared-1" || list.Sessions[0].Opener.Kind != "share" {
		t.Fatalf("unexpected local pty-sessions list: %d %+v", listRes.Code, list)
	}

	// 1. Local owner opens ticket with target=local + attachIntent=observe and watches live fanout.
	watchTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: "guest-shared-1",
		ResumeOffset: 0,
		AttachIntent: conn.PTYAttachIntentObserve,
	})
	watchStream := openTestStream(t, s, conn.StreamKindPTY, watchTicket.Ticket)
	_ = watchStream.SetDeadline(time.Now().Add(10 * time.Second))
	watchStart := checkHostedPTYStartSession(t, watchStream, true)
	if watchStart.PTYSessionID != "guest-shared-1" ||
		watchStart.AccessScope != proto.PTYAccessScopeOwner ||
		watchStart.Control.Role != proto.PTYRoleObserver ||
		watchStart.Control.ControllerDeviceName != "Guest iPad" ||
		watchStart.Control.ControlLease != "" {
		t.Fatalf("watch start = %+v, want owner observer watching Guest iPad", watchStart)
	}

	// Verify initial replay + live output reaches the watching host stream.
	feedHostedOutput(t, process, "guest-live\r\n")
	var seen strings.Builder
	for !strings.Contains(seen.String(), "guest-live") {
		kind, payload, err := frame.Read(watchStream)
		if err != nil {
			t.Fatalf("read watch stream: %v", err)
		}
		if kind == proto.PTYFrameData {
			seen.Write(payload)
		}
	}
	if !strings.Contains(seen.String(), "guest-initial") {
		t.Fatalf("watch stream missed initial replay: %q", seen.String())
	}

	// Watch attach and observer resize must leave the guest's 120x40 PTY dimensions untouched.
	if err := frame.NewWriter(watchStream).WriteResize(64, 20); err != nil {
		t.Fatal(err)
	}
	if err := frame.NewWriter(watchStream).WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		kind, _, err := frame.Read(watchStream)
		if err != nil {
			t.Fatalf("waiting for watch pong: %v", err)
		}
		if kind == proto.PTYFramePong {
			break
		}
	}
	process.Mu.Lock()
	watchResizes := append([][2]uint16(nil), process.ResizeCalls...)
	process.Mu.Unlock()
	if len(watchResizes) != 1 || watchResizes[0] != [2]uint16{120, 40} {
		t.Fatalf("host watch altered PTY size: %v, want [[120 40]]", watchResizes)
	}

	// 2. Local owner resuming with attachIntent=auto (even carrying guest's lease) MUST NOT steal control.
	autoTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: "guest-shared-1",
		ResumeOffset: 0,
		AttachIntent: conn.PTYAttachIntentAuto,
		ControlLease: guestResp.ControlLease,
	})
	autoStream := openTestStream(t, s, conn.StreamKindPTY, autoTicket.Ticket)
	_ = autoStream.SetDeadline(time.Now().Add(10 * time.Second))
	autoStart := checkHostedPTYStartSession(t, autoStream, true)
	if autoStart.Control.Role != proto.PTYRoleObserver || autoStart.Control.ControlLease != "" {
		t.Fatalf("auto resume with guest lease stole control: %+v", autoStart)
	}
	_ = autoStream.Close()

	// 3. Closing watch stream via POST /v1/conn/sessions/{id}/close (observer admin close) keeps guest alive!
	closeWatchRes := requestHTTP(t, s, http.MethodPost, "sessions/"+watchTicket.SessionID+"/close", nil)
	if closeWatchRes.Code != http.StatusOK {
		t.Fatalf("close watch session: %d %s", closeWatchRes.Code, closeWatchRes.Body)
	}
	_ = watchStream.Close()
	if host.Lookup("guest-shared-1") == nil || guestSess.IsClosing() {
		t.Fatal("closing host watch stream terminated guest shared session")
	}

	// 4. Local owner re-attaches to watch, then sends claim_control -> takes control and demotes guest.
	takeoverTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: "guest-shared-1",
		ResumeOffset: 0,
		AttachIntent: conn.PTYAttachIntentObserve,
	})
	hostStream := openTestStream(t, s, conn.StreamKindPTY, takeoverTicket.Ticket)
	_ = hostStream.SetDeadline(time.Now().Add(10 * time.Second))
	_ = checkHostedPTYStartSession(t, hostStream, true)
	if err := frame.NewWriter(hostStream).WriteControlJSON(proto.PTYControlPayload{
		Type: proto.PTYControlClaimControl,
		Cols: 100,
		Rows: 32,
	}); err != nil {
		t.Fatal(err)
	}
	hostPres := readStreamControlMatching(t, hostStream, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})
	if hostPres.ControllerDeviceName != "Host Mac" || hostPres.ControlLease == "" {
		t.Fatalf("host takeover presence = %+v", hostPres)
	}
	guestDemoted := readStreamControlMatching(t, guestBR, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleObserver
	})
	if guestDemoted.ControllerDeviceName != "Host Mac" {
		t.Fatalf("guest demotion presence = %+v", guestDemoted)
	}

	// Guest writes are now denied; host writes reach the PTY.
	if err := frame.NewWriter(guestConn).WriteData([]byte("guest-denied")); err != nil {
		t.Fatal(err)
	}
	guestDenied := readStreamControlMatching(t, guestBR, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlDenied
	})
	if guestDenied.ControllerDeviceName != "Host Mac" || guestDenied.YourRole != proto.PTYRoleObserver {
		t.Fatalf("guest write denial = %+v", guestDenied)
	}
	if err := frame.NewWriter(hostStream).WriteData([]byte("host-cmd")); err != nil {
		t.Fatal(err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "host takeover write reaches PTY", func() bool {
		process.Mu.Lock()
		defer process.Mu.Unlock()
		return process.Written.String() == "host-cmd"
	})

	// Guest's pre-takeover lease is invalidated: reattaching with it must stay observer.
	guestStaleCli, guestStaleSrv := peerPTYPipe(t)
	guestStaleDone := make(chan struct{})
	go func() {
		defer close(guestStaleDone)
		guestSess.AttachWithCaller(t.Context(), guestStaleSrv, guestCaller, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			SessionID:        guestSess.ID(),
			Cols:             120,
			Rows:             40,
			AttachMode:       proto.PTYAttachAttach,
			ControlLease:     guestResp.ControlLease,
			ClientInstanceID: "guest-inst-stale-lease",
			DeviceName:       guestCaller.DeviceName,
		}, proto.RouteMeshDirect, true)
	}()
	var staleResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(guestStaleCli), frame.MaxHeaderLine, &staleResp); err != nil || !staleResp.OK {
		t.Fatalf("guest stale-lease attach = %+v err=%v", staleResp, err)
	}
	if staleResp.Role != proto.PTYRoleObserver || staleResp.ControlLease != "" {
		t.Fatalf("guest stale lease reclaimed control after host takeover: %+v", staleResp)
	}
	_ = guestStaleCli.Close()
	_ = guestStaleSrv.Close()
	waitPeerMigrationSignal(t, guestStaleDone, "guest stale lease cleanup")

	// 5. Explicit DELETE /v1/conn/pty-sessions/{id} terminates cleanly and disconnects guest.
	delRes := requestHTTP(t, s, http.MethodDelete, "pty-sessions/guest-shared-1", nil)
	if delRes.Code != http.StatusNoContent {
		t.Fatalf("DELETE shared session: %d %s", delRes.Code, delRes.Body)
	}
	waitPeerMigrationSignal(t, guestDone, "guest disconnected by DELETE")
	assertHostedTerminated(t, host, process, "guest-shared-1")
	_ = hostStream.Close()
}

func TestHostedSharedGuestPTYHostCloseAfterTakeoverDeliversExit(t *testing.T) {
	ownerCaller := ptyhost.Caller{
		Local:          true,
		Pub:            testkit.MustGenTestPubKey(t),
		UserID:         "user-owner",
		NodeID:         "node-host-mac",
		DeviceName:     "Host Mac",
		HostDeviceName: "Host Mac",
	}
	s, host, process := newSharedHostTestService(t, ownerCaller)

	expiry := time.Now().Add(time.Hour).UTC()
	guestCaller := ptyhost.Caller{
		Pub:            testkit.MustGenTestPubKey(t),
		IsGuest:        true,
		OwnerUserID:    "user-owner",
		UserID:         "user-guest",
		GrantID:        "grant-2",
		ShareID:        "share-2",
		ShareExpiresAt: &expiry,
		DeviceName:     "Guest iPad",
	}
	guestSess, _, err := host.GetOrCreate("guest-shared-close", guestCaller, ptyhost.CreateOptions{
		Cols:       80,
		Rows:       24,
		AttachMode: proto.PTYAttachCreate,
	})
	if err != nil {
		t.Fatalf("create guest shared session: %v", err)
	}
	_, guestBR, _, guestDone := attachGuestToSharedSession(t, guestSess, guestCaller)

	watchTicket := requestHostedTicket(t, s, &conn.PTYResumeOptions{
		PTYSessionID: "guest-shared-close",
		ResumeOffset: 0,
		AttachIntent: conn.PTYAttachIntentObserve,
	})
	hostStream := openTestStream(t, s, conn.StreamKindPTY, watchTicket.Ticket)
	_ = hostStream.SetDeadline(time.Now().Add(10 * time.Second))
	_ = checkHostedPTYStartSession(t, hostStream, true)

	// Host takes over and sends PTYFrameClose.
	hw := frame.NewWriter(hostStream)
	if err := hw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
		t.Fatal(err)
	}
	_ = readStreamControlMatching(t, hostStream, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})
	if err := hw.WriteCloseRequest("req-host-terminate"); err != nil {
		t.Fatal(err)
	}
	readHostedFrame(t, hostStream, proto.PTYFrameExit)
	assertHostedEOF(t, hostStream)
	for {
		kind, _, err := frame.Read(guestBR)
		if err != nil {
			t.Fatalf("waiting for guest PTYFrameExit: %v", err)
		}
		if kind == proto.PTYFrameExit {
			break
		}
	}
	waitPeerMigrationSignal(t, guestDone, "guest exit after controller close")
	assertHostedTerminated(t, host, process, "guest-shared-close")
}
