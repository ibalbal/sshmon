package ptyhost

import (
	"bufio"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestPTYInputSafetyRequiresAckShellGeneration(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "input-safety", CreateOptions{WriteMode: proto.PTYWriteModeShared})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	a := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "a"}, false)
	defer a.conn.Close()
	b := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "b", AttachMode: proto.PTYAttachObserve}, true)
	defer b.conn.Close()
	readControlType(t, a, proto.PTYControlPresenceUpdate)
	readControlType(t, b, proto.PTYControlPresenceUpdate)

	// Initial generation 1 input works immediately.
	if err := a.fw.WriteData([]byte("ok1")); err != nil {
		t.Fatal(err)
	}
	if err := a.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, a)
	if got := handle.writtenFor(1); got != "ok1" {
		t.Fatalf("gen 1 written = %q, want ok1", got)
	}

	// Replace shell -> gen 2.
	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d %v", gen, err)
	}
	handle.setActiveGen(2)
	if ctrl := readControlType(t, a, proto.PTYControlShellReplaced); ctrl.ShellGeneration != 2 {
		t.Fatalf("a shellReplaced = %+v", ctrl)
	}
	readControlType(t, a, "route")
	if ctrl := readControlType(t, b, proto.PTYControlShellReplaced); ctrl.ShellGeneration != 2 {
		t.Fatalf("b shellReplaced = %+v", ctrl)
	}
	readControlType(t, b, "route")

	// Before ackShellGeneration(2), input from a is discarded + inputDropped and never reaches gen 2.
	if err := a.fw.WriteData([]byte("stale")); err != nil {
		t.Fatal(err)
	}
	if drop := readControlType(t, a, proto.PTYControlInputDropped); drop.Bytes != len("stale") {
		t.Fatalf("stale drop = %+v", drop)
	}
	// Invalid acks (0, stale 1, future 99) must not unlock writes.
	for _, badGen := range []uint64{0, 1, 99} {
		if err := a.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: badGen}); err != nil {
			t.Fatal(err)
		}
	}
	if err := a.fw.WriteData([]byte("still-stale")); err != nil {
		t.Fatal(err)
	}
	if drop := readControlType(t, a, proto.PTYControlInputDropped); drop.Bytes != len("still-stale") {
		t.Fatalf("invalid-ack drop = %+v", drop)
	}
	if got := handle.writtenFor(2); got != "" {
		t.Fatalf("stale input leaked to gen 2: %q", got)
	}

	// Ack gen 2 on attachment a unlocks only attachment a; attachment b remains blocked.
	if err := a.fw.WriteControlJSON(proto.PTYAckShellGenerationPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: 2}); err != nil {
		t.Fatal(err)
	}
	if err := a.fw.WriteData([]byte("fresh2")); err != nil {
		t.Fatal(err)
	}
	if err := a.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, a)
	if got := handle.writtenFor(2); got != "fresh2" {
		t.Fatalf("gen 2 written = %q, want fresh2", got)
	}

	if err := b.fw.WriteData([]byte("b-stale")); err != nil {
		t.Fatal(err)
	}
	if drop := readControlType(t, b, proto.PTYControlInputDropped); drop.Bytes != len("b-stale") {
		t.Fatalf("b stale drop = %+v", drop)
	}
	if got := handle.writtenFor(2); got != "fresh2" {
		t.Fatalf("b stale input leaked to gen 2: %q", got)
	}
}

func TestPTYObserverCloseDeniedInSharedModeKeepsAttachmentAlive(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "shared-close", CreateOptions{WriteMode: proto.PTYWriteModeShared})

	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "ctrl"}, false)
	defer ctrl.conn.Close()
	obs := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "obs", AttachMode: proto.PTYAttachObserve}, true)
	defer obs.conn.Close()
	if obs.resp.Role != proto.PTYRoleObserver || obs.resp.WriteMode != proto.PTYWriteModeShared {
		t.Fatalf("obs resp = %+v", obs.resp)
	}
	readControlType(t, obs, proto.PTYControlPresenceUpdate)

	if err := obs.fw.WriteCloseRequest("req-obs-shared"); err != nil {
		t.Fatal(err)
	}
	ft, payload := obs.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFrameControl {
		t.Fatalf("expected closeDenied control frame, got ft=%d payload=%q", ft, payload)
	}
	var closeDenied proto.PTYCloseDeniedPayload
	if err := json.Unmarshal(payload, &closeDenied); err != nil || closeDenied.RequestID != "req-obs-shared" || closeDenied.Reason == "" {
		t.Fatalf("observer close denial = %q err=%v", payload, err)
	}
	if m.ActiveCount() != 1 || s.isClosed() {
		t.Fatal("observer close in shared mode terminated session")
	}
	// Observer attachment stays alive and continues receiving output.
	s.bufferPTYOutputGen([]byte("alive"), 1)
	readOutputGenFrame(t, obs, 1, 0)
	readDataExactFrame(t, obs, "alive")
}

func TestPTYAccessScopeDerivedStrictlyFromCaller(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()

	localOwner := Caller{Local: true, UserID: "u-owner", DeviceName: "Mac"}
	sameAccount := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-owner", NodeID: "iphone", DeviceName: "iPhone"}
	guest := Caller{
		Pub: testkit.MustGenTestPubKey(t), IsGuest: true, OwnerUserID: "u-owner",
		UserID: "u-guest", GrantID: "grant-1", ShareID: "share-1", DeviceName: "GuestMac",
	}

	sOwner := createSession(t, m, localOwner, "scope-owner", CreateOptions{
		Labels: map[string]string{"role": "guest", "share": "true"},
	})
	cLocal := attachTestClient(t, t.Context(), sOwner, localOwner, proto.StreamOpenRequest{ClientInstanceID: "l1"}, false)
	if cLocal.resp.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("local accessScope = %q, want owner", cLocal.resp.AccessScope)
	}
	_ = cLocal.conn.Close()
	waitSignal(t, cLocal.done, "local owner close")

	cPeer := attachTestClient(t, t.Context(), sOwner, sameAccount, proto.StreamOpenRequest{ClientInstanceID: "p1"}, true)
	if cPeer.resp.AccessScope != proto.PTYAccessScopeOwner {
		t.Fatalf("same-account accessScope = %q, want owner", cPeer.resp.AccessScope)
	}
	_ = cPeer.conn.Close()
	waitSignal(t, cPeer.done, "same-account close")

	// Unidentified caller (Session.Attach without Local or UserID) -> omitted/empty accessScope.
	cli, srv := testkit.NewDuplexPipePair()
	done := make(chan struct{})
	go func() {
		defer close(done)
		sOwner.Attach(t.Context(), srv, proto.StreamOpenRequest{ClientInstanceID: "anon", DeviceName: "Mac"}, proto.RouteLocal, true)
	}()
	t.Cleanup(func() {
		_ = cli.Close()
		_ = srv.Close()
		waitSignal(t, done, "anon attach cleanup")
	})
	var anonResp proto.StreamOpenResponse
	rawLineCh := make(chan string, 1)
	readErrCh := make(chan error, 1)
	go func() {
		line, err := bufio.NewReader(cli).ReadString('\n')
		rawLineCh <- line
		readErrCh <- err
	}()
	timer := time.NewTimer(defaultTestTimeout)
	defer timer.Stop()
	var rawLine string
	select {
	case err := <-readErrCh:
		if err != nil {
			t.Fatal(err)
		}
		rawLine = <-rawLineCh
	case <-timer.C:
		_ = cli.Close()
		<-readErrCh
		t.Fatalf("timed out reading anon open resp")
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(rawLine)), &anonResp); err != nil || !anonResp.OK {
		t.Fatalf("anon open resp = %q err=%v", rawLine, err)
	}
	if anonResp.AccessScope != "" || strings.Contains(rawLine, "accessScope") {
		t.Fatalf("expected omitted accessScope for unidentified caller, got %q", rawLine)
	}
	_ = cli.Close()
	waitSignal(t, done, "anon attach exit")

	sGuest := createSession(t, m, guest, "scope-guest", CreateOptions{})
	cGuest := attachTestClient(t, t.Context(), sGuest, guest, proto.StreamOpenRequest{ClientInstanceID: "g1"}, false)
	if cGuest.resp.AccessScope != proto.PTYAccessScopeGuest {
		t.Fatalf("guest accessScope = %q, want guest", cGuest.resp.AccessScope)
	}
	_ = cGuest.conn.Close()
	waitSignal(t, cGuest.done, "guest attach close")
}

func TestPTYReattachHonorsAckedShellGeneration(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	t.Cleanup(m.CloseAll)
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "reattach-ack", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	// Establish initial controller lease before detaching so reattach restores controller at G1.
	c0 := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1"}, false)
	lease := c0.resp.ControlLease
	if c0.resp.Role != proto.PTYRoleController || lease == "" {
		t.Fatalf("initial attach resp = %+v", c0.resp)
	}
	_ = c0.conn.Close()
	waitSignal(t, c0.done, "c0 disconnect")

	// Replace shell twice while detached: G1 -> G2 -> G3.
	if _, err := s.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	if gen, err := s.ReplaceShell(route); err != nil || gen != 3 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	handle.setActiveGen(3)

	// Invalid ackedShellGeneration (> current session generation or on non-resumed create) is rejected cleanly.
	for _, tc := range []struct {
		name    string
		resumed bool
		acked   uint64
	}{
		{"futureOnResume", true, 99},
		{"nonZeroOnCreate", false, 1},
	} {
		badCli, badSrv := testkit.NewDuplexPipePair()
		defer badCli.Close()
		_, err := s.AttachStream(t.Context(), badSrv, caller, proto.StreamOpenRequest{
			ClientInstanceID: "bad-" + tc.name, AckedShellGeneration: tc.acked,
		}, tc.resumed, AttachmentHooks{})
		if err != ErrInvalidAckedShellGeneration {
			t.Fatalf("%s err = %v, want %v", tc.name, err, ErrInvalidAckedShellGeneration)
		}
	}

	// Reattach carrying AckedShellGeneration=1 + valid ControlLease while host is on G3 MUST keep ackedShellGen=1.
	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "c1", AckedShellGeneration: 1, ControlLease: lease,
	}, true)
	if c.resp.ShellGeneration != 3 {
		t.Fatalf("resp.ShellGeneration = %d, want 3", c.resp.ShellGeneration)
	}

	// Unacked writes and stale ackShellGeneration(2) MUST be dropped with inputDropped.
	if err := c.fw.WriteData([]byte("stale-g1")); err != nil {
		t.Fatal(err)
	}
	if drop := readControlType(t, c, proto.PTYControlInputDropped); drop.Bytes != len("stale-g1") {
		t.Fatalf("drop 1 = %+v", drop)
	}
	if err := c.fw.WriteControlJSON(proto.PTYAckShellGenerationPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: 2}); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WriteData([]byte("stale-g2")); err != nil {
		t.Fatal(err)
	}
	if drop := readControlType(t, c, proto.PTYControlInputDropped); drop.Bytes != len("stale-g2") {
		t.Fatalf("drop 2 = %+v", drop)
	}
	if got := handle.writtenFor(3); got != "" {
		t.Fatalf("stale input leaked to G3: %q", got)
	}

	// Valid ackShellGeneration(3) restores writes on G3.
	if err := c.fw.WriteControlJSON(proto.PTYAckShellGenerationPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: 3}); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WriteData([]byte("ok-g3")); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, c)
	if got := handle.writtenFor(3); got != "ok-g3" {
		t.Fatalf("G3 written = %q, want ok-g3", got)
	}
}

func TestPTYStrictAckShellGenerationRealFrames(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	t.Cleanup(m.CloseAll)
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "strict-ack", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1"}, false)
	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	handle.setActiveGen(2)
	readControlType(t, c, proto.PTYControlShellReplaced)
	readControlType(t, c, "route")

	invalidFrames := []struct {
		name string
		raw  string
	}{
		{"missingField", `{"type":"ackShellGeneration"}`},
		{"zero", `{"type":"ackShellGeneration","shellGeneration":0}`},
		{"negative", `{"type":"ackShellGeneration","shellGeneration":-1}`},
		{"stringType", `{"type":"ackShellGeneration","shellGeneration":"2"}`},
		{"floatType", `{"type":"ackShellGeneration","shellGeneration":2.5}`},
		{"boolType", `{"type":"ackShellGeneration","shellGeneration":true}`},
		{"nullValue", `{"type":"ackShellGeneration","shellGeneration":null}`},
		{"unknownField", `{"type":"ackShellGeneration","shellGeneration":2,"extra":1}`},
		{"trailingToken", `{"type":"ackShellGeneration","shellGeneration":2}{}`},
		{"paddedType", `{"type":" ackShellGeneration ","shellGeneration":2}`},
		{"staleAck", `{"type":"ackShellGeneration","shellGeneration":1}`},
		{"futureAck", `{"type":"ackShellGeneration","shellGeneration":99}`},
	}
	for _, tc := range invalidFrames {
		if err := c.fw.WriteFrame(proto.PTYFrameControl, []byte(tc.raw)); err != nil {
			t.Fatalf("%s write ack: %v", tc.name, err)
		}
		probe := "drop-" + tc.name
		if err := c.fw.WriteData([]byte(probe)); err != nil {
			t.Fatalf("%s write data: %v", tc.name, err)
		}
		if drop := readControlType(t, c, proto.PTYControlInputDropped); drop.Bytes != len(probe) {
			t.Fatalf("%s: expected inputDropped(%d), got %+v", tc.name, len(probe), drop)
		}
	}
	if got := handle.writtenFor(2); got != "" {
		t.Fatalf("invalid/stale ack leaked input into G2: %q", got)
	}

	if err := c.fw.WriteFrame(proto.PTYFrameControl, []byte(`{"type":"ackShellGeneration","shellGeneration":2}`)); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WriteData([]byte("clean-g2")); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, c)
	if got := handle.writtenFor(2); got != "clean-g2" {
		t.Fatalf("G2 written = %q, want clean-g2", got)
	}
}
