package ptyhost

import (
	"context"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestPTYObserverSecurityInvariantNeverAutoPromoted(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	owner := Caller{
		Pub:              testkit.MustGenTestPubKey(t),
		UserID:           "u-sec",
		NodeID:           "node-1",
		ClientInstanceID: "inst-owner",
		DeviceName:       "OwnerMac",
	}
	// Different Ed25519 key attempting to spoof owner's nodeID + clientInstanceID on the same account.
	spoofPeer := Caller{
		Pub:              testkit.MustGenTestPubKey(t),
		UserID:           "u-sec",
		NodeID:           "node-1",
		ClientInstanceID: "inst-owner",
		DeviceName:       "SpoofDevice",
	}
	// Second window on owner device (distinct clientInstanceID) joining via default attach while owner controls.
	win2 := Caller{
		Pub:              owner.Pub,
		UserID:           "u-sec",
		NodeID:           "node-1",
		ClientInstanceID: "inst-win2",
		DeviceName:       "OwnerWin2",
	}
	explicitObs := Caller{
		Pub:              testkit.MustGenTestPubKey(t),
		UserID:           "u-sec",
		NodeID:           "node-ios",
		ClientInstanceID: "inst-ios",
		DeviceName:       "iPhone",
	}
	crossGrant := Caller{
		Pub:     testkit.MustGenTestPubKey(t),
		UserID:  "u-guest",
		GrantID: "grant-other",
		IsGuest: true,
	}

	sess, _, err := mgr.GetOrCreate("sec-inv", owner, CreateOptions{Cols: 120, Rows: 40})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if err := sess.AuthorizeCaller(crossGrant); err == nil {
		t.Fatal("expected cross-grant caller rejected")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	ownerCli := attachTestClient(t, ctx, sess, owner, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 120, Rows: 40, ClientInstanceID: "inst-owner",
	}, false)
	defer ownerCli.conn.Close()
	if ownerCli.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected owner controller, got %q", ownerCli.resp.Role)
	}

	// 1. Different pubkey claiming same nodeID + clientInstanceID MUST NOT replace owner or gain controller.
	spoofCli := attachTestClient(t, ctx, sess, spoofPeer, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-owner",
	}, true)
	defer spoofCli.conn.Close()
	if spoofCli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: different pubkey spoofing clientInstanceId got role=%q", spoofCli.resp.Role)
	}
	select {
	case <-ownerCli.done:
		t.Fatal("SECURITY VIOLATION: spoofPeer kicked legitimate owner leg")
	default:
	}

	// 2. Second window on same peer joins as observer.
	win2Cli := attachTestClient(t, ctx, sess, win2, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-win2",
	}, true)
	defer win2Cli.conn.Close()
	if win2Cli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("expected win2 observer, got %q", win2Cli.resp.Role)
	}

	// 3. Owner detaches -> controllerID clears to 0 without auto-promoting any observer.
	_ = ownerCli.fw.WriteDetach()
	<-ownerCli.done
	info, ok := sess.SnapshotInfo()
	if !ok || info.ControllerID != 0 {
		t.Fatalf("expected controllerID=0 after owner detach, got ok=%v info=%+v", ok, info)
	}

	// 4. Migrating an existing observer leg (win2) while controllerID==0 MUST keep observer role!
	win2Migrated := attachTestClient(t, ctx, sess, win2, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-win2",
	}, true)
	defer win2Migrated.conn.Close()
	if win2Migrated.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: migrating observer auto-promoted to %q when controllerID==0", win2Migrated.resp.Role)
	}
	<-win2Cli.done

	// 5. Explicit PTYAttachObserve joining uncontrolled session MUST remain observer.
	obsCli := attachTestClient(t, ctx, sess, explicitObs, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 60, Rows: 20, AttachMode: proto.PTYAttachObserve, ClientInstanceID: "inst-ios",
	}, true)
	defer obsCli.conn.Close()
	if obsCli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: PTYAttachObserve on uncontrolled session got role=%q", obsCli.resp.Role)
	}

	// Observer writes must still be denied while uncontrolled.
	_ = obsCli.fw.WriteData([]byte("blocked\n"))
	_ = obsCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied && c.ControllerID == 0
	})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	fake.Mu.Lock()
	written := fake.Written.String()
	fake.Mu.Unlock()
	if written != "" {
		t.Fatalf("expected observer write dropped, got %q", written)
	}

	// 6. Legacy reconnect (empty clientInstanceId, ResumeOffset > 0) with both controller and
	//    observer legs from the same pubkey must deterministically replace the controller leg.
	legPub := testkit.MustGenTestPubKey(t)
	legCaller := Caller{Pub: legPub, UserID: "u-leg2", NodeID: "node-leg2", DeviceName: "Legacy"}
	sessLeg, _, err := mgr.GetOrCreate("sec-leg-pref", legCaller, CreateOptions{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("create sec-leg-pref: %v", err)
	}
	legCtrl := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24,
	}, false)
	defer legCtrl.conn.Close()
	legObs := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24, ResumeOffset: 0,
	}, true)
	defer legObs.conn.Close()
	if legCtrl.resp.Role != proto.PTYRoleController || legObs.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("unexpected legacy roles: ctrl=%q obs=%q", legCtrl.resp.Role, legObs.resp.Role)
	}
	legReconn := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24, ResumeOffset: 5,
	}, true)
	defer legReconn.conn.Close()
	if legReconn.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected legacy ResumeOffset>0 reconnect to replace controller, got %q", legReconn.resp.Role)
	}
	select {
	case <-legCtrl.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected legacy controller leg replaced")
	}
	select {
	case <-legObs.done:
		t.Fatal("legacy observer leg must remain attached when controller reconnects")
	default:
	}
}
