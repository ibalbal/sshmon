package ptyhost

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func waitForPong(t *testing.T, cli *ptyTestClient) {
	t.Helper()
	deadline := time.Now().Add(defaultTestTimeout)
	for time.Now().Before(deadline) {
		ft, _ := cli.readFrameBounded(t, time.Until(deadline))
		if ft == proto.PTYFramePong {
			return
		}
	}
	t.Fatal("timed out waiting for pong")
}

func TestSharedSessionHostOwnerWatchTakeoverDetachTerminate(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	t.Cleanup(mgr.CloseAll)

	expiry := time.Now().Add(time.Hour).UTC()
	guest := Caller{
		Pub:              testkit.MustGenTestPubKey(t),
		IsGuest:          true,
		OwnerUserID:      "user-owner",
		UserID:           "user-guest",
		NodeID:           "node-guest",
		GrantID:          "grant-1",
		ShareID:          "share-1",
		ShareExpiresAt:   &expiry,
		ClientInstanceID: "inst-guest",
		DeviceName:       "Guest iPad",
	}
	localOwner := Caller{
		Local:            true,
		Pub:              testkit.MustGenTestPubKey(t),
		UserID:           "user-owner",
		NodeID:           "node-mac",
		ClientInstanceID: "inst-host-local",
		DeviceName:       "Host Mac",
	}
	remoteOwner := Caller{
		Pub:              testkit.MustGenTestPubKey(t),
		UserID:           "user-owner",
		NodeID:           "node-iphone",
		ClientInstanceID: "inst-owner-ios",
		DeviceName:       "Owner iPhone",
	}

	sess := createSession(t, mgr, guest, "shared-watch", CreateOptions{Cols: 120, Rows: 40})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)

	guestCli := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "shared-watch",
		Cols:             120,
		Rows:             40,
		ClientInstanceID: "inst-guest",
		DeviceName:       "Guest iPad",
	}, false)
	if guestCli.resp.Role != proto.PTYRoleController ||
		guestCli.resp.AccessScope != proto.PTYAccessScopeGuest ||
		guestCli.resp.ControlLease == "" {
		t.Fatalf("guest openResp = %+v, want guest controller with lease", guestCli.resp)
	}

	// Guest cannot switch a guest-shared session to shared writeMode.
	if err := guestCli.fw.WriteControlJSON(proto.PTYControlPayload{
		Type:      proto.PTYControlSetWriteMode,
		WriteMode: proto.PTYWriteModeShared,
	}); err != nil {
		t.Fatal(err)
	}
	sharedModeDenied := guestCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlDenied
	})
	if sharedModeDenied.WriteMode != proto.PTYWriteModeExclusive {
		t.Fatalf("expected exclusive writeMode after denied set_write_mode, got %+v", sharedModeDenied)
	}

	// Both local host owner and remote same-account owner are authorized to attach.
	for _, owner := range []Caller{localOwner, remoteOwner} {
		if err := sess.AuthorizeCaller(owner); err != nil {
			t.Fatalf("expected owner %+v authorized, got %v", owner, err)
		}
	}

	// 1. Local host attaches via observe -> observer role, owner scope, never steals control or resizes PTY.
	localWatch := attachTestClient(t, ctx, sess, localOwner, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "shared-watch",
		Cols:             100,
		Rows:             30,
		AttachMode:       proto.PTYAttachObserve,
		ClientInstanceID: "inst-host-local",
		DeviceName:       "Host Mac",
	}, true)
	if localWatch.resp.Role != proto.PTYRoleObserver ||
		localWatch.resp.WriteMode != proto.PTYWriteModeExclusive ||
		localWatch.resp.AccessScope != proto.PTYAccessScopeOwner ||
		localWatch.resp.ControllerDeviceName != "Guest iPad" ||
		localWatch.resp.ControlLease != "" {
		t.Fatalf("local watch openResp = %+v, want owner observer in exclusive mode", localWatch.resp)
	}

	// 2. Remote same-account owner attaches via auto (even passing guest's lease!) -> still observer.
	remoteWatch := attachTestClient(t, ctx, sess, remoteOwner, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "shared-watch",
		Cols:             80,
		Rows:             24,
		AttachMode:       proto.PTYAttachAttach,
		ControlLease:     guestCli.resp.ControlLease,
		ClientInstanceID: "inst-owner-ios",
		DeviceName:       "Owner iPhone",
	}, true)
	if remoteWatch.resp.Role != proto.PTYRoleObserver ||
		remoteWatch.resp.WriteMode != proto.PTYWriteModeExclusive ||
		remoteWatch.resp.AccessScope != proto.PTYAccessScopeOwner ||
		remoteWatch.resp.ControllerDeviceName != "Guest iPad" ||
		remoteWatch.resp.ControlLease != "" {
		t.Fatalf("remote watch openResp = %+v, want owner observer in exclusive mode", remoteWatch.resp)
	}

	// Watch attachments and observer resize frames must NOT alter the guest's 120x40 PTY size.
	if err := localWatch.fw.WriteResize(72, 20); err != nil {
		t.Fatal(err)
	}
	if err := localWatch.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	waitForPong(t, localWatch)
	fake.Mu.Lock()
	watchResizes := append([][2]uint16(nil), fake.ResizeCalls...)
	fake.Mu.Unlock()
	if len(watchResizes) != 1 || watchResizes[0] != [2]uint16{120, 40} {
		t.Fatalf("watch attach/resize altered PTY dimensions: %v, want [[120 40]]", watchResizes)
	}

	// Live fanout reaches guest, local host, and remote owner simultaneously.
	go func() { _, _ = fake.OutW.Write([]byte("SHARED_LIVE_FANOUT\r\n")) }()
	for name, cli := range map[string]*ptyTestClient{
		"guest": guestCli, "localHost": localWatch, "remoteOwner": remoteWatch,
	} {
		if got := cli.readDataContaining(t, "SHARED_LIVE_FANOUT", 2*time.Second); !strings.Contains(got, "SHARED_LIVE_FANOUT") {
			t.Fatalf("%s missed fanout: %q", name, got)
		}
	}

	// Observer write from host is denied cleanly while guest keeps full control.
	if err := localWatch.fw.WriteData([]byte("blocked-while-watching\n")); err != nil {
		t.Fatal(err)
	}
	hostDenied := localWatch.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlDenied
	})
	if hostDenied.YourRole != proto.PTYRoleObserver || hostDenied.ControllerDeviceName != "Guest iPad" {
		t.Fatalf("unexpected watch denial: %+v", hostDenied)
	}

	if err := guestCli.fw.WriteData([]byte("guest_cmd\n")); err != nil {
		t.Fatal(err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "guest write reaches PTY", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return fake.Written.String() == "guest_cmd\n"
	})

	// 3. Local host detaches its watch stream -> guest session stays alive and guest stays controller.
	detachClient(t, localWatch)
	guestPres := guestCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	if guestPres.YourRole != proto.PTYRoleController || guestPres.ControllerDeviceName != "Guest iPad" {
		t.Fatalf("guest presence after host watch detach = %+v", guestPres)
	}
	if mgr.Lookup("shared-watch") != sess || sess.isClosed() {
		t.Fatal("host watch detach closed guest session")
	}

	// 4. Remote owner directly takes over via claim_control -> demotes guest and blocks guest writes.
	if err := remoteWatch.fw.WriteControlJSON(proto.PTYControlPayload{
		Type: proto.PTYControlClaimControl,
		Cols: 90,
		Rows: 28,
	}); err != nil {
		t.Fatal(err)
	}
	ownerCtrl := remoteWatch.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})
	if ownerCtrl.ControllerDeviceName != "Owner iPhone" || ownerCtrl.ControlLease == "" ||
		ownerCtrl.Cols != 90 || ownerCtrl.Rows != 28 {
		t.Fatalf("owner takeover presence = %+v", ownerCtrl)
	}
	guestDemoted := guestCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleObserver
	})
	if guestDemoted.ControllerDeviceName != "Owner iPhone" || guestDemoted.ControlLease != "" {
		t.Fatalf("guest demotion presence = %+v", guestDemoted)
	}

	// Demoted guest writes and resizes are blocked; guest's pre-takeover lease is invalidated.
	if err := guestCli.fw.WriteData([]byte("guest_blocked\n")); err != nil {
		t.Fatal(err)
	}
	guestDenied := guestCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlDenied
	})
	if guestDenied.YourRole != proto.PTYRoleObserver || guestDenied.ControllerDeviceName != "Owner iPhone" {
		t.Fatalf("demoted guest denial = %+v", guestDenied)
	}
	if err := guestCli.fw.WriteResize(132, 44); err != nil {
		t.Fatal(err)
	}
	if err := guestCli.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	waitForPong(t, guestCli)
	fake.Mu.Lock()
	afterGuestResize := append([][2]uint16(nil), fake.ResizeCalls...)
	fake.Mu.Unlock()
	if len(afterGuestResize) == 0 || afterGuestResize[len(afterGuestResize)-1] != [2]uint16{90, 28} {
		t.Fatalf("demoted guest resized PTY: %v, want last [90 28]", afterGuestResize)
	}

	// Reattaching as the guest with its old pre-takeover ControlLease must stay observer.
	guestStaleLease := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "shared-watch",
		Cols:             120,
		Rows:             40,
		AttachMode:       proto.PTYAttachAttach,
		ControlLease:     guestCli.resp.ControlLease,
		ClientInstanceID: "inst-guest-reattach",
		DeviceName:       "Guest iPad",
	}, true)
	if guestStaleLease.resp.Role != proto.PTYRoleObserver || guestStaleLease.resp.ControlLease != "" {
		t.Fatalf("invalidated guest lease reclaimed control: %+v", guestStaleLease.resp)
	}
	detachClient(t, guestStaleLease)

	// Taking-over owner writes cleanly to the shared PTY.
	if err := remoteWatch.fw.WriteData([]byte("owner_takeover\n")); err != nil {
		t.Fatal(err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "owner takeover write reaches PTY", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return fake.Written.String() == "guest_cmd\nowner_takeover\n"
	})

	// 5. Controller owner sends explicit PTYFrameClose -> session terminates cleanly with PTYFrameExit.
	if err := remoteWatch.fw.WriteCloseRequest("req-owner-close"); err != nil {
		t.Fatal(err)
	}
	if code := readExitCodeBounded(t, remoteWatch); code != 0 {
		t.Fatalf("owner close exit code = %d, want 0", code)
	}
	if code := readExitCodeBounded(t, guestCli); code != 0 {
		t.Fatalf("guest exit code on owner close = %d, want 0", code)
	}
	waitSignal(t, remoteWatch.done, "remote owner done after close")
	waitSignal(t, guestCli.done, "guest done after close")
	if mgr.ActiveCount() != 0 || mgr.Lookup("shared-watch") != nil {
		t.Fatalf("shared session still registered after owner close: active=%d", mgr.ActiveCount())
	}
}

func TestSharedSessionHostTerminateWhileObservingAndIsolation(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(mgr.CloseAll)
	clock := useManualClock(mgr)

	expiry := mgr.now().Add(time.Hour)
	guest := Caller{
		Pub:            testkit.MustGenTestPubKey(t),
		IsGuest:        true,
		OwnerUserID:    "user-owner",
		UserID:         "user-guest",
		GrantID:        "grant-1",
		ShareID:        "share-1",
		ShareExpiresAt: &expiry,
		DeviceName:     "Guest iPad",
	}
	localOwner := Caller{Local: true, UserID: "user-owner", DeviceName: "Host Mac"}
	remoteOwner := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-owner", NodeID: "owner-ios", DeviceName: "Owner iPhone"}

	sess := createSession(t, mgr, guest, "shared-iso", CreateOptions{Cols: 80, Rows: 24})
	ownerPrivate := createSession(t, mgr, localOwner, "owner-private", CreateOptions{Cols: 80, Rows: 24})

	// Guest cannot create a guest-shared session with shared writeMode.
	if r := mgr.HandleCtrlRequest(guest, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "guest-shared-write",
		WriteMode: proto.PTYWriteModeShared,
	}); r.OK || r.DenyReason != proto.DenyNotPermitted {
		t.Fatalf("guest create with shared writeMode = %+v, want DenyNotPermitted", r)
	}

	// Strict isolation matrix: every unauthorized guest / account / expired / malformed identity stays denied.
	expiredTicket := guest
	expiredTicket.GrantExpiresAt = mgr.now().Add(-time.Second).Unix()
	expiredDir := guest
	past := mgr.now().Add(-time.Second)
	expiredDir.ShareExpiresAt = &past
	wrongGrant := guest
	wrongGrant.GrantID = "grant-other"
	wrongShare := guest
	wrongShare.ShareID = "share-other"
	wrongGrantee := guest
	wrongGrantee.UserID = "user-other-guest"
	wrongAccount := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "user-stranger", NodeID: "stranger-mac"}
	contradictoryLocalGuest := guest
	contradictoryLocalGuest.Local = true

	for name, bad := range map[string]Caller{
		"wrongGrant":              wrongGrant,
		"wrongShare":              wrongShare,
		"wrongGrantee":            wrongGrantee,
		"expiredTicket":           expiredTicket,
		"expiredShare":            expiredDir,
		"wrongAccount":            wrongAccount,
		"contradictoryLocalGuest": contradictoryLocalGuest,
	} {
		if err := sess.AuthorizeCaller(bad); !errors.Is(err, ErrCallerDenied) {
			t.Errorf("%s: AuthorizeCaller err = %v, want ErrCallerDenied", name, err)
		}
		if r := mgr.HandleCtrlRequest(bad, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: sess.ID()}); r.OK {
			t.Errorf("%s: unexpectedly terminated shared session: %+v", name, r)
		}
	}

	// Opening guest remains strictly denied from owner's private session.
	if err := ownerPrivate.AuthorizeCaller(guest); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("guest authorized for owner private session: %v", err)
	}

	// Unattributed shared session (empty OwnerUserID) fails closed for remote callers while allowing Local host.
	unattributedGuest := guest
	unattributedGuest.OwnerUserID = ""
	unattributed := createSession(t, mgr, unattributedGuest, "shared-unattributed", CreateOptions{})
	if err := unattributed.AuthorizeCaller(remoteOwner); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("remote caller authorized for unattributed shared session: %v", err)
	}
	if err := unattributed.AuthorizeCaller(wrongAccount); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("stranger authorized for unattributed shared session: %v", err)
	}
	if err := unattributed.AuthorizeCaller(localOwner); err != nil {
		t.Fatalf("local host denied on unattributed shared session: %v", err)
	}
	if scope := unattributed.callerAccessScopeLocked(remoteOwner); scope != "" {
		t.Fatalf("unattributed remote scope = %q, want empty", scope)
	}
	mgr.TerminateSession(unattributed.ID())

	// Host owner watching as observer can terminate via management control (DELETE /v1/conn/pty-sessions/{id}).
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	t.Cleanup(cancel)
	guestCli := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{ClientInstanceID: "g1", DeviceName: "Guest iPad"}, false)
	hostWatch := attachTestClient(t, ctx, sess, localOwner, proto.StreamOpenRequest{
		ClientInstanceID: "h1", DeviceName: "Host Mac", AttachMode: proto.PTYAttachObserve,
	}, true)
	if hostWatch.resp.Role != proto.PTYRoleObserver || hostWatch.resp.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("host watch openResp = %+v", hostWatch.resp)
	}

	termResp := mgr.HandleCtrlRequest(localOwner, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlTerminateSession,
		SessionID: sess.ID(),
	})
	if !termResp.OK {
		t.Fatalf("host terminate failed: %+v", termResp)
	}
	waitSignal(t, guestCli.done, "guest disconnected on host terminate")
	waitSignal(t, hostWatch.done, "host watcher disconnected on terminate")
	if mgr.Lookup(sess.ID()) != nil || !sess.isClosed() {
		t.Fatal("shared session survived host terminate")
	}

	// Verify expired grant on advancing clock denies re-attach cleanly.
	recheck := createSession(t, mgr, guest, "shared-exp", CreateOptions{})
	clock.advance(time.Hour)
	if err := recheck.AuthorizeCaller(guest); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("expired guest still authorized: %v", err)
	}
}
