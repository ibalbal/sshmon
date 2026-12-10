package ptyhost

import (
	"context"
	"sshmon/mesh/internal/testkit"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestPTYFrameDetachVsCloseAndLastAttachmentTimer(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	mgr.SetDetachedTTLForTest(120 * time.Millisecond)
	defer mgr.CloseAll()

	mac := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "mac", ClientInstanceID: "m1", DeviceName: "Mac"}
	ios := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "ios", ClientInstanceID: "i1", DeviceName: "iPhone"}

	sess, _, err := mgr.GetOrCreate("detach-sess", mac, CreateOptions{Cols: 160, Rows: 45})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{ClientInstanceID: "m1", Kind: proto.StreamPeerPTY, SessionID: "detach-sess", Cols: 160, Rows: 45}, false)
	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{ClientInstanceID: "i1", Kind: proto.StreamPeerPTY, SessionID: "detach-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Type == proto.PTYControlPresenceUpdate })

	// 1. Controller sends explicit PTYFrameDetach(9): disconnects ONLY Mac, keeps session alive,
	//    does NOT auto-promote observer, and does NOT start detachTimer while iPhone remains attached.
	if err := macCli.fw.WriteDetach(); err != nil {
		t.Fatalf("mac WriteDetach: %v", err)
	}
	select {
	case <-macCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("mac attachment did not exit after PTYFrameDetach")
	}
	_ = macCli.conn.Close()

	pres := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.ControllerID == 0 && len(c.Attachments) == 1
	})
	if pres.YourRole != proto.PTYRoleObserver {
		t.Fatalf("expected observer NOT to auto-promote when controller detaches, got %q", pres.YourRole)
	}

	time.Sleep(220 * time.Millisecond) // > 120ms detachedTTL
	if mgr.ActiveCount() != 1 {
		t.Fatalf("detachTimer fired while observer was still attached! active=%d", mgr.ActiveCount())
	}
	fake.Mu.Lock()
	resizeCount := len(fake.ResizeCalls)
	fake.Mu.Unlock()
	if resizeCount != 1 {
		t.Fatalf("expected no surprise resize after controller detach, got %+v", fake.ResizeCalls)
	}

	// 2. Observer PTYFrameClose(4) MUST be denied!
	if err := iosCli.fw.WriteClose(); err != nil {
		t.Fatalf("ios WriteClose: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlDenied
	})
	if mgr.ActiveCount() != 1 {
		t.Fatalf("observer PTYFrameClose terminated session! active=%d", mgr.ActiveCount())
	}

	// 3. Last attachment detaches -> detachTimer now fires and reaps session.
	if err := iosCli.fw.WriteDetach(); err != nil {
		t.Fatalf("ios WriteDetach: %v", err)
	}
	select {
	case <-iosCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("ios attachment did not exit after PTYFrameDetach")
	}
	testkit.WaitForCondition(t, 2*time.Second, "session reaped after last attachment detached", func() bool {
		return mgr.ActiveCount() == 0
	})

	// 4. Reattach cancels detachTimer, and controller PTYFrameClose(4) closes cleanly immediately.
	sess2, _, err := mgr.GetOrCreate("close-sess", mac, CreateOptions{Cols: 100, Rows: 30})
	if err != nil {
		t.Fatalf("create close-sess: %v", err)
	}
	c1 := attachTestClient(t, ctx, sess2, mac, proto.StreamOpenRequest{ClientInstanceID: "m1", Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 100, Rows: 30}, false)
	_ = c1.fw.WriteDetach()
	<-c1.done
	_ = c1.conn.Close()

	time.Sleep(40 * time.Millisecond) // before 120ms TTL expires
	c2 := attachTestClient(t, ctx, sess2, mac, proto.StreamOpenRequest{ClientInstanceID: "m1", Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 100, Rows: 30}, true)
	defer c2.conn.Close()
	obs2 := attachTestClient(t, ctx, sess2, ios, proto.StreamOpenRequest{ClientInstanceID: "i1", Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer obs2.conn.Close()

	time.Sleep(180 * time.Millisecond)
	if mgr.ActiveCount() != 1 {
		t.Fatalf("expected detachTimer cancelled on reattach, active=%d", mgr.ActiveCount())
	}

	if err := c2.fw.WriteClose(); err != nil {
		t.Fatalf("controller WriteClose: %v", err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "controller PTYFrameClose removes session", func() bool {
		return mgr.ActiveCount() == 0
	})
	select {
	case <-obs2.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected observer stream to close when controller terminated session")
	}
}

func TestManagedPTYDetachTimerTOCTOUAndCreateSessionImmediateTTL(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	mgr.SetDetachedTTLForTest(80 * time.Millisecond)
	defer mgr.CloseAll()

	caller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-ttl"}

	// 1. Stale session instance whose detachTimer fires after being replaced in m.sessions
	//    by a newly recreated same-ID session MUST NOT kill the new session!
	oldSess, _, err := mgr.GetOrCreate("reuse-id", caller, CreateOptions{StartDetachedTTL: true})
	if err != nil {
		t.Fatalf("create oldSess: %v", err)
	}
	// Replace in manager with a brand new session of the same ID while keeping oldSess's timer armed.
	mgr.mu.Lock()
	delete(mgr.sessions, "reuse-id")
	mgr.mu.Unlock()
	newSess, resumed, err := mgr.GetOrCreate("reuse-id", caller, CreateOptions{})
	if err != nil || resumed || newSess == oldSess {
		t.Fatalf("recreate newSess failed: err=%v resumed=%v same=%v", err, resumed, newSess == oldSess)
	}
	time.Sleep(160 * time.Millisecond)
	if cur := mgr.Lookup("reuse-id"); cur != newSess {
		t.Fatalf("stale detachTimer killed newly recreated same-ID session! cur=%v", cur)
	}
	oldSess.Terminate()

	// 2. Rapid create_session -> attach -> detach reaps cleanly without timer gen=0 overwrite leak.
	crResp := mgr.HandleCtrlRequest(caller, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "rapid-ttl"})
	if !crResp.OK {
		t.Fatalf("create rapid-ttl: %+v", crResp)
	}
	rapidSess := mgr.Lookup("rapid-ttl")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cli := attachTestClient(t, ctx, rapidSess, caller, proto.StreamOpenRequest{ClientInstanceID: "ttl-client", Kind: proto.StreamPeerPTY, SessionID: "rapid-ttl"}, true)
	_ = cli.fw.WriteDetach()
	<-cli.done
	_ = cli.conn.Close()

	testkit.WaitForCondition(t, 2*time.Second, "rapid attach+detach session reaped", func() bool {
		return mgr.Lookup("rapid-ttl") == nil
	})

	// 3. expandRing rejects a session already removed from manager.
	if err := oldSess.expandRing(2 * 1024 * 1024); err == nil {
		t.Fatal("expected expandRing rejected on closed/removed session")
	}
}
