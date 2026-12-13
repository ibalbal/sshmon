package ptyhost

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestPTYFrameDetachVsClose(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)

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
	//    does NOT auto-promote the remaining observer.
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

	if mgr.ActiveCount() != 1 {
		t.Fatalf("unexpected termination while observer was still attached! active=%d", mgr.ActiveCount())
	}
	fake.Mu.Lock()
	resizeCount := len(fake.ResizeCalls)
	fake.Mu.Unlock()
	if resizeCount != 1 {
		t.Fatalf("expected no surprise resize after controller detach, got %+v", fake.ResizeCalls)
	}

	// 2. Observer PTYFrameClose(4) MUST be denied via closeDenied!
	if err := iosCli.fw.WriteCloseRequest("req-ios-obs"); err != nil {
		t.Fatalf("ios WriteCloseRequest: %v", err)
	}
	ft, payload := iosCli.readFrameBounded(t, 2*time.Second)
	if ft != proto.PTYFrameControl {
		t.Fatalf("expected closeDenied control frame, got ft=%d payload=%q", ft, payload)
	}
	var closeDenied proto.PTYCloseDeniedPayload
	if err := json.Unmarshal(payload, &closeDenied); err != nil || closeDenied.RequestID != "req-ios-obs" {
		t.Fatalf("unexpected closeDenied frame %q: err=%v", payload, err)
	}
	if mgr.ActiveCount() != 1 {
		t.Fatalf("observer PTYFrameClose terminated session! active=%d", mgr.ActiveCount())
	}

	// 3. The last attachment leaves and the session remains.
	if err := iosCli.fw.WriteDetach(); err != nil {
		t.Fatalf("ios WriteDetach: %v", err)
	}
	select {
	case <-iosCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("ios attachment did not exit after PTYFrameDetach")
	}
	if mgr.Lookup(sess.ID()) != sess {
		t.Fatal("last detach killed the session")
	}

	// 4. Reattach with valid controlLease and explicitly close the existing session:
	//    host must send PTYFrameExit to attached clients before closing their streams.
	c2 := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{
		ClientInstanceID: "m1", Cols: 100, Rows: 30, ControlLease: macCli.resp.ControlLease,
	}, true)
	defer c2.conn.Close()
	if c2.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected c2 to restore controller with valid lease, got %q", c2.resp.Role)
	}
	obs2 := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{ClientInstanceID: "i1", AttachMode: proto.PTYAttachObserve}, true)
	defer obs2.conn.Close()
	_ = c2.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Type == proto.PTYControlPresenceUpdate })
	_ = obs2.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Type == proto.PTYControlPresenceUpdate })
	if err := c2.fw.WriteCloseRequest("req-mac-close"); err != nil {
		t.Fatal(err)
	}
	if ft, _ := c2.readFrameBounded(t, 2*time.Second); ft != proto.PTYFrameExit {
		t.Fatalf("expected PTYFrameExit on c2 before stream close, got ft=%d", ft)
	}
	if ft, _ := obs2.readFrameBounded(t, 2*time.Second); ft != proto.PTYFrameExit {
		t.Fatalf("expected PTYFrameExit on obs2 before stream close, got ft=%d", ft)
	}
	waitSignal(t, c2.done, "c2 done after PTYFrameExit")
	waitSignal(t, obs2.done, "obs2 done after PTYFrameExit")
	if mgr.ActiveCount() != 0 {
		t.Fatal("controller close retained session")
	}
	if err := sess.expandRing(2 * 1024 * 1024); err == nil {
		t.Fatal("expandRing allowed on removed session")
	}
}

// The fake clock owns the same deadlines used by exit history and shares.
// Advancing it never depends on scheduler timing or a wall-clock sleep.
type manualClock struct {
	now       time.Duration
	scheduled []*manualTimer
}

type manualTimer struct {
	at   time.Duration
	fire func()
}

func (timer *manualTimer) Stop() bool {
	live := timer.fire != nil
	timer.fire = nil
	return live
}

func (clock *manualClock) after(d time.Duration, f func()) timer {
	entry := &manualTimer{clock.now + d, f}
	clock.scheduled = append(clock.scheduled, entry)
	return entry
}

func (clock *manualClock) advance(d time.Duration) {
	clock.now += d
	for _, entry := range clock.scheduled {
		if entry.fire != nil && entry.at <= clock.now {
			fire := entry.fire
			entry.Stop()
			fire()
		}
	}
}

func useManualClock(m *Host) *manualClock {
	clock := new(manualClock)
	m.afterFunc = clock.after
	m.now = func() time.Time { return time.Unix(1800000000, 0).UTC().Add(clock.now) }
	return clock
}

func detachClient(t *testing.T, cli *ptyTestClient) {
	t.Helper()
	defer cli.conn.Close()
	if err := cli.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	<-cli.done
}

func TestPTYUnknownShareEndsOnLastDetach(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	clock := useManualClock(m)
	guest := Caller{IsGuest: true, UserID: "guest", GrantID: "grant", ShareID: "qa"}
	s := createSession(t, m, guest, "id", CreateOptions{})
	first := attachTestClient(t, t.Context(), s, guest, proto.StreamOpenRequest{ClientInstanceID: "first"}, false)
	second := attachTestClient(t, t.Context(), s, guest, proto.StreamOpenRequest{ClientInstanceID: "second", AttachMode: proto.PTYAttachObserve}, true)
	detachClient(t, first)
	if m.Lookup(s.ID()) != s || s.isClosed() {
		t.Fatal("share ended while an observer remained attached")
	}
	detachClient(t, second)
	if m.ActiveCount() != 0 || !s.isClosed() || len(clock.scheduled) != 0 {
		t.Fatal("share without deadline must end synchronously on final detach")
	}
	<-s.Done()
}

func TestPTYUnknownShareRejectsDetachedCreation(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	useManualClock(m)
	guest := Caller{IsGuest: true, UserID: "guest", GrantID: "grant", ShareID: "qa"}
	response := m.HandleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession})
	if response.OK || response.DenyReason != proto.DenyNotPermitted || m.ActiveCount() != 0 {
		t.Fatalf("detached creation without deadline: %+v", response)
	}
}

func TestPTYDetachedShareUsesEarliestDeadline(t *testing.T) {
	for _, tc := range []struct {
		name                      string
		ticket, directory, update time.Duration
	}{
		{"ticketOnly", time.Hour, 0, 0},
		{"directoryOnly", 0, time.Hour, 0},
		{"ticketFirst", time.Hour, 2 * time.Hour, 0},
		{"directoryFirst", 2 * time.Hour, time.Hour, 0},
		{"deadlineAfterAttach", 0, 0, time.Hour},
		{"directoryShortensTicket", 2 * time.Hour, 0, time.Hour},
		{"directoryCannotExtendTicket", time.Hour, 0, 2 * time.Hour},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, _, _, _ := newStubPTYManager(64)
			defer m.CloseAll()
			clock := useManualClock(m)
			guest := Caller{IsGuest: true, UserID: "guest", GrantID: "grant", ShareID: "qa"}
			if tc.ticket != 0 {
				guest.GrantExpiresAt = m.now().Add(tc.ticket).Unix()
			}
			if tc.directory != 0 {
				at := m.now().Add(tc.directory)
				guest.ShareExpiresAt = &at
			}
			s := createSession(t, m, guest, "id", CreateOptions{})
			cli := attachTestClient(t, t.Context(), s, guest, proto.StreamOpenRequest{ClientInstanceID: "client"}, false)
			if tc.update != 0 {
				at := m.now().Add(tc.update)
				s.UpdateShare("QA", &at)
			}
			detachClient(t, cli)
			rows := m.listInfo(guest)
			if len(rows) != 1 || rows[0].Opener.ShareExpiresAt == nil || !rows[0].Opener.ShareExpiresAt.Equal(m.now().Add(time.Hour)) {
				t.Fatalf("expected retained session with earliest expiry, got %+v", rows)
			}
			clock.advance(time.Hour - time.Nanosecond)
			if m.Lookup(s.ID()) != s || s.isClosed() {
				t.Fatal("share ended before deadline")
			}
			clock.advance(time.Nanosecond)
			if m.Lookup(s.ID()) != nil || !s.isClosed() {
				t.Fatal("share survived deadline")
			}
		})
	}
}

func TestPTYDetachLifetimeAndShareExpiry(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	clock := useManualClock(m)
	expiry := m.now().Add(48 * time.Hour)
	guest := Caller{IsGuest: true, UserID: "guest", GrantID: "grant", ShareID: "qa", ShareExpiresAt: &expiry}
	for id, c := range map[string]Caller{"local": {Local: true}, "own": {UserID: "owner"}, "guest": guest} {
		s := createSession(t, m, c, id, CreateOptions{})
		cli := attachTestClient(t, t.Context(), s, c, proto.StreamOpenRequest{ClientInstanceID: id}, false)
		detachClient(t, cli)
	}
	if len(clock.scheduled) != 1 {
		t.Fatalf("detach armed extra deadlines: %d", len(clock.scheduled))
	}
	clock.advance(24 * time.Hour)
	if m.ActiveCount() != 3 {
		t.Fatal("session expired before deadline")
	}
	if count := m.RevokeByGrantOrShare("", "qa"); count != 1 || m.Lookup("guest") != nil {
		t.Fatal("share survived revocation")
	}
	clock.advance(365 * 24 * time.Hour)
	if m.ActiveCount() != 2 {
		t.Fatal("owner session expired on a timer")
	}
}

func TestPTYExitHistoryAndLateShareExpiry(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	clock := useManualClock(m)
	caller := Caller{IsGuest: true, GrantID: "grant", ShareID: "qa", UserID: "guest"}
	old := createSession(t, m, caller, "id", CreateOptions{})
	expiry := m.now().Add(time.Hour)
	old.UpdateShare("QA", &expiry)
	later := expiry.Add(time.Hour)
	old.UpdateShare("QA", &later)
	timer := clock.scheduled[0].fire
	m.CloseSessionClean("id", old)
	s := createSession(t, m, caller, "id", CreateOptions{})
	timer()
	if m.Lookup("id") != s {
		t.Fatal("stale timer killed a new process with the same id")
	}
	s.pty.(*testkit.FakePTYHandle).Finish(0)
	<-s.Done()
	clock.advance(5*time.Minute - time.Nanosecond)
	rows := m.listInfo(caller)
	if len(rows) != 1 || !rows[0].Exited || rows[0].ExitCode == nil || *rows[0].ExitCode != 0 {
		t.Fatalf("exit history %+v", rows)
	}
	clock.advance(time.Nanosecond)
	if m.ActiveCount() != 0 {
		t.Fatal("exit record retained too long")
	}
}
