package ptyhost

import (
	"context"
	"errors"
	"sshmon/mesh/internal/testkit"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestMultiAttachSameAccountConcurrentAndLiveFanout(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	macPub := testkit.MustGenTestPubKey(t)
	iphonePub := testkit.MustGenTestPubKey(t)

	macCaller := Caller{
		Pub:              macPub,
		UserID:           "user-alice",
		NodeID:           "node-mac",
		ClientInstanceID: "inst-mac-1",
		DeviceName:       "MacBook Pro",
	}
	iphoneCaller := Caller{
		Pub:              iphonePub,
		UserID:           "user-alice",
		NodeID:           "node-iphone",
		ClientInstanceID: "inst-ios-1",
		DeviceName:       "iPhone 16",
	}

	sess, resumed, err := mgr.GetOrCreate("sess-fanout", macCaller, CreateOptions{
		Cols: 180,
		Rows: 50,
		Spec: LaunchSpec{Term: "xterm-256color"},
	})
	if err != nil || resumed {
		t.Fatalf("mac getOrCreate: err=%v resumed=%v", err, resumed)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, macCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             180,
		Rows:             50,
		ClientInstanceID: "inst-mac-1",
		DeviceName:       "MacBook Pro",
	}, false)
	defer macCli.conn.Close()

	if macCli.resp.Role != proto.PTYRoleController || macCli.resp.WriteMode != proto.PTYWriteModeExclusive || macCli.resp.ControlLease == "" {
		t.Fatalf("unexpected mac openResp: %+v", macCli.resp)
	}

	// Second device (different Ed25519 key, same user-alice) attaches concurrently as observer.
	sess2, resumed2, err := mgr.GetOrCreate("sess-fanout", iphoneCaller, CreateOptions{
		Cols:       56,
		Rows:       28,
		AttachMode: proto.PTYAttachObserve,
	})
	if err != nil || !resumed2 || sess2 != sess {
		t.Fatalf("iphone same-account attach failed: err=%v resumed=%v same=%v", err, resumed2, sess2 == sess)
	}

	iphoneCli := attachTestClient(t, ctx, sess, iphoneCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             56,
		Rows:             28,
		AttachMode:       proto.PTYAttachObserve,
		ClientInstanceID: "inst-ios-1",
		DeviceName:       "iPhone 16",
	}, true)
	defer iphoneCli.conn.Close()

	if iphoneCli.resp.Role != proto.PTYRoleObserver || iphoneCli.resp.ControllerDeviceName != "MacBook Pro" || iphoneCli.resp.ControlLease != "" {
		t.Fatalf("unexpected iphone openResp: %+v", iphoneCli.resp)
	}

	// Both devices receive presence_update showing 2 attachments.
	macPres := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	if macPres.YourRole != proto.PTYRoleController || macPres.ControllerDeviceName != "MacBook Pro" {
		t.Fatalf("unexpected mac presence: %+v", macPres)
	}
	iosPres := iphoneCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	if iosPres.YourRole != proto.PTYRoleObserver || iosPres.ControllerDeviceName != "MacBook Pro" {
		t.Fatalf("unexpected iphone presence: %+v", iosPres)
	}

	// Live fanout from PTY reaches BOTH Mac and iPhone concurrently.
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	go func() {
		_, _ = fake.OutW.Write([]byte("LIVE_FANOUT_BOTH_OK\r\n"))
	}()
	if got := macCli.readDataContaining(t, "LIVE_FANOUT_BOTH_OK", 2*time.Second); !strings.Contains(got, "LIVE_FANOUT_BOTH_OK") {
		t.Fatalf("mac missed fanout: %q", got)
	}
	if got := iphoneCli.readDataContaining(t, "LIVE_FANOUT_BOTH_OK", 2*time.Second); !strings.Contains(got, "LIVE_FANOUT_BOTH_OK") {
		t.Fatalf("iphone missed fanout: %q", got)
	}

	// Same-account controller write reaches PTY.
	if err := macCli.fw.WriteData([]byte("echo hi\n")); err != nil {
		t.Fatalf("mac WriteData: %v", err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "mac input written to PTY", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return fake.Written.String() == "echo hi\n"
	})

	// Hot-migration: matching (node-mac, inst-mac-1) + valid controlLease replaces ONLY old Mac leg, preserving controller role and iPhone.
	macCli2 := attachTestClient(t, ctx, sess, macCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             180,
		Rows:             50,
		ResumeOffset:     uint64(len("LIVE_FANOUT_BOTH_OK\r\n")),
		ClientInstanceID: "inst-mac-1",
		DeviceName:       "MacBook Pro",
		ControlLease:     macCli.resp.ControlLease,
	}, true)
	defer macCli2.conn.Close()

	if macCli2.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected hot-migrated Mac leg to inherit controller role, got %q", macCli2.resp.Role)
	}
	select {
	case <-macCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected replaced Mac leg to exit cleanly")
	}

	// A second Mac window with a distinct clientInstanceId must NOT displace macCli2.
	macWin2Caller := macCaller
	macWin2Caller.ClientInstanceID = "inst-mac-2"
	macWin2 := attachTestClient(t, ctx, sess, macWin2Caller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             140,
		Rows:             40,
		ClientInstanceID: "inst-mac-2",
		DeviceName:       "MacBook Pro Win2",
	}, true)
	defer macWin2.conn.Close()
	if macWin2.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("expected second Mac window to join as observer, got %q", macWin2.resp.Role)
	}

	info, ok := sess.SnapshotInfo()
	if !ok || info.AttachmentCount != 3 {
		t.Fatalf("expected 3 concurrent attachments (mac2, iphone, macWin2), got ok=%v count=%d", ok, info.AttachmentCount)
	}
}

func TestMultiAttachAuthorizationIsolation(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	alicePub1 := testkit.MustGenTestPubKey(t)
	alicePub2 := testkit.MustGenTestPubKey(t)
	bobPub := testkit.MustGenTestPubKey(t)
	guestPub1 := testkit.MustGenTestPubKey(t)
	guestPub2 := testkit.MustGenTestPubKey(t)

	alice1 := Caller{Pub: alicePub1, UserID: "user-alice", NodeID: "n-a1"}
	alice2 := Caller{Pub: alicePub2, UserID: "user-alice", NodeID: "n-a2"}
	bob := Caller{Pub: bobPub, UserID: "user-bob", NodeID: "n-b1"}
	guestSpoofingAlice := Caller{Pub: bobPub, UserID: "user-alice", GrantID: "grant-x", ShareID: "share-1", IsGuest: true}

	// 1. Same-account session
	if _, _, err := mgr.GetOrCreate("acct-sess", alice1, CreateOptions{}); err != nil {
		t.Fatalf("create acct-sess: %v", err)
	}
	if _, resumed, err := mgr.GetOrCreate("acct-sess", alice2, CreateOptions{}); err != nil || !resumed {
		t.Fatalf("expected same-account alice2 allowed, got resumed=%v err=%v", resumed, err)
	}
	if _, _, err := mgr.GetOrCreate("acct-sess", bob, CreateOptions{}); err == nil {
		t.Fatal("expected different account bob rejected")
	}
	if _, _, err := mgr.GetOrCreate("acct-sess", guestSpoofingAlice, CreateOptions{}); err == nil {
		t.Fatal("expected guest caller rejected from same-account session")
	}
	if _, _, err := mgr.GetOrCreate("acct-sess", alice1, CreateOptions{AttachMode: proto.PTYAttachCreate}); err == nil {
		t.Fatal("expected attachMode=create to fail for existing session")
	}
	if _, _, err := mgr.GetOrCreate("missing-sess", alice1, CreateOptions{AttachMode: proto.PTYAttachObserve}); err == nil {
		t.Fatal("expected attachMode=observe to fail for missing session")
	}
	if _, _, err := mgr.GetOrCreate("acct-sess", alice1, CreateOptions{AttachMode: "bogus"}); err == nil {
		t.Fatal("expected invalid attachMode rejected")
	}

	// A peer key without an authenticated account cannot create a session.
	if _, _, err := mgr.GetOrCreate("no-account", Caller{Pub: alicePub1}, CreateOptions{}); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("accountless peer create error = %v, want caller denied", err)
	}
	local := Caller{Local: true, Pub: alicePub1}
	session, _, err := mgr.GetOrCreate("host-local", local, CreateOptions{})
	if err != nil {
		t.Fatalf("local host create: %v", err)
	}
	if err := session.AuthorizeCaller(Caller{Pub: alicePub1}); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("matching remote key authorized for host-local session: %v", err)
	}
	if err := session.AuthorizeCaller(local); err != nil {
		t.Fatalf("authenticated local host rejected: %v", err)
	}

	// 3. Cross-account GrantTicket session
	grantA1 := Caller{Pub: guestPub1, UserID: "user-guest", GrantID: "grant-1", ShareID: "share-1", IsGuest: true}
	grantA2 := Caller{Pub: guestPub2, UserID: "user-guest", GrantID: "grant-1", ShareID: "share-1", IsGuest: true}
	wrongGrant := Caller{Pub: guestPub1, UserID: "user-guest", GrantID: "grant-2", ShareID: "share-1", IsGuest: true}
	wrongGrantee := Caller{Pub: guestPub2, UserID: "user-other-guest", GrantID: "grant-1", ShareID: "share-1", IsGuest: true}
	if _, _, err := mgr.GetOrCreate("grant-sess", grantA1, CreateOptions{}); err != nil {
		t.Fatalf("create grant-sess: %v", err)
	}
	if _, resumed, err := mgr.GetOrCreate("grant-sess", grantA2, CreateOptions{}); err != nil || !resumed {
		t.Fatalf("expected same grantID+granteeUserID allowed, got resumed=%v err=%v", resumed, err)
	}
	if _, _, err := mgr.GetOrCreate("grant-sess", wrongGrant, CreateOptions{}); err == nil {
		t.Fatal("expected wrong grantID rejected")
	}
	if _, _, err := mgr.GetOrCreate("grant-sess", wrongGrantee, CreateOptions{}); err == nil {
		t.Fatal("expected wrong granteeUserID rejected")
	}
	if _, _, err := mgr.GetOrCreate("grant-sess", alice1, CreateOptions{}); err == nil {
		t.Fatal("expected non-grant caller rejected from grant-scoped session")
	}

	// A verified grant without a grantee account cannot create a session.
	grantNoUID := Caller{Pub: guestPub1, GrantID: "grant-nouid", ShareID: "share-1", IsGuest: true}
	if _, _, err := mgr.GetOrCreate("grant-nouid-sess", grantNoUID, CreateOptions{}); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("accountless grant create error = %v, want caller denied", err)
	}

	// Revocation only kills matching grant session.
	if killed := mgr.RevokeByGrantOrShare("grant-1", ""); killed != 1 {
		t.Fatalf("expected 1 revoked grant session, got %d", killed)
	}
	if mgr.Lookup("acct-sess") == nil {
		t.Fatal("expected same-account session to remain untouched after grant revoke")
	}
}

func TestMultiAttachHotMigrationEmptyNodeID(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. GrantTicket peer absent from local directory cache (nodeID == "") with stable clientInstanceId.
	guestPub := testkit.MustGenTestPubKey(t)
	guest := Caller{Pub: guestPub, UserID: "u-guest", GrantID: "g-1", ShareID: "share-1", IsGuest: true, ClientInstanceID: "mcli-abc", DeviceName: "GuestPhone"}
	sess, _, err := mgr.GetOrCreate("grant-mig", guest, CreateOptions{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("create grant-mig: %v", err)
	}
	g1 := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "grant-mig", Cols: 80, Rows: 24, ClientInstanceID: "mcli-abc",
	}, false)
	defer g1.conn.Close()
	if g1.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected g1 controller, got %q", g1.resp.Role)
	}
	// Direct leg arrives BEFORE old Relay leg closes: must replace g1 and keep controller role with valid controlLease!
	g2 := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "grant-mig", Cols: 80, Rows: 24, ClientInstanceID: "mcli-abc", ControlLease: g1.resp.ControlLease,
	}, true)
	defer g2.conn.Close()
	if g2.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected g2 (empty nodeID + matching pub+clientInstanceId) to inherit controller, got %q", g2.resp.Role)
	}
	select {
	case <-g1.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected g1 replaced on hot-migration with empty nodeID")
	}
}
