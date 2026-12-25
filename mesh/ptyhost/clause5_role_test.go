package ptyhost

import (
	"io"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestPTYClause5ControlLeaseLifecycleAndNoAutoPromotion(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(m.CloseAll)

	aliceMac := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-lease", NodeID: "mac", ClientInstanceID: "mac-1", DeviceName: "Mac"}
	alicePhone := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-lease", NodeID: "ios", ClientInstanceID: "ios-1", DeviceName: "iPhone"}
	s := createSession(t, m, aliceMac, "lease-sess", CreateOptions{})

	var macStream *blockingWriteStream
	mac1 := attachTestClientWithServerStream(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-1", DeviceName: "Mac",
	}, false, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		macStream = newBlockingWriteStream(base)
		return macStream
	})
	t.Cleanup(macStream.unblock)
	lease1 := mac1.resp.ControlLease
	if mac1.resp.Role != proto.PTYRoleController || lease1 == "" {
		t.Fatalf("initial controller resp = %+v, want non-empty controlLease", mac1.resp)
	}

	phone1 := attachTestClient(t, t.Context(), s, alicePhone, proto.StreamOpenRequest{
		ClientInstanceID: "ios-1", DeviceName: "iPhone", AttachMode: proto.PTYAttachObserve,
	}, true)
	if phone1.resp.Role != proto.PTYRoleObserver || phone1.resp.ControlLease != "" {
		t.Fatalf("observer resp = %+v, want empty controlLease", phone1.resp)
	}
	macPres := readControlType(t, mac1, proto.PTYControlPresenceUpdate)
	if macPres.YourRole != proto.PTYRoleController || macPres.ControlLease != lease1 {
		t.Fatalf("controller presence = %+v, want lease %q", macPres, lease1)
	}
	phonePres := readControlType(t, phone1, proto.PTYControlPresenceUpdate)
	if phonePres.YourRole != proto.PTYRoleObserver || phonePres.ControlLease != "" {
		t.Fatalf("observer presence = %+v, want empty lease", phonePres)
	}

	// Wrong authenticated caller attempting resume with Mac's lease MUST stay observer.
	spoof := attachTestClient(t, t.Context(), s, alicePhone, proto.StreamOpenRequest{
		ClientInstanceID: "ios-spoof", DeviceName: "iPhone", ControlLease: lease1,
	}, true)
	if spoof.resp.Role != proto.PTYRoleObserver || spoof.resp.ControlLease != "" {
		t.Fatalf("wrong caller with controller lease = %+v, want observer", spoof.resp)
	}
	_ = spoof.conn.Close()
	waitSignal(t, spoof.done, "spoof close")
	_ = mac1.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	_ = phone1.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})

	// Disconnect mac1 so controller slot becomes vacant (controllerID == 0).
	_ = mac1.conn.Close()
	waitSignal(t, mac1.done, "mac1 disconnect")
	_ = phone1.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.ControllerID == 0
	})

	// While controller slot is vacant, observer reattaching without lease MUST stay observer.
	phoneVacant := attachTestClient(t, t.Context(), s, alicePhone, proto.StreamOpenRequest{
		ClientInstanceID: "ios-2", DeviceName: "iPhone", AttachMode: proto.PTYAttachAttach,
	}, true)
	if phoneVacant.resp.Role != proto.PTYRoleObserver || phoneVacant.resp.ControlLease != "" {
		t.Fatalf("vacant-slot resume without lease auto-promoted: %+v", phoneVacant.resp)
	}
	_ = phoneVacant.conn.Close()
	waitSignal(t, phoneVacant.done, "phoneVacant close")

	// New-handle resume for the SAME authenticated caller with valid lease1 restores controller.
	var mac2Stream *blockingWriteStream
	mac2 := attachTestClientWithServerStream(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-2", DeviceName: "Mac", ControlLease: lease1,
	}, true, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		mac2Stream = newBlockingWriteStream(base)
		return mac2Stream
	})
	t.Cleanup(mac2Stream.unblock)
	if mac2.resp.Role != proto.PTYRoleController || mac2.resp.ControlLease == "" || mac2.resp.ControlLease == lease1 {
		t.Fatalf("new-handle controller resume resp = %+v, want controller with fresh lease", mac2.resp)
	}
	lease1 = mac2.resp.ControlLease
	_ = mac2.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})

	// Stall mac2 outbound so demotion notice is NEVER delivered before mac2 disconnects.
	mac2Stream.arm()
	if err := s.SetRoute(proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, mac2Stream.blocked, "mac2 outbound stalled before demotion")

	// Phone claims control -> gets new lease2, invalidating lease1.
	if err := phone1.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
		t.Fatal(err)
	}
	phoneCtrl := phone1.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})
	lease2 := phoneCtrl.ControlLease
	if lease2 == "" || lease2 == lease1 {
		t.Fatalf("claim_control lease = %q (old %q), want distinct non-empty lease", lease2, lease1)
	}

	// Disconnect mac2 before demotion notice arrives, AND disconnect phone1 so controller slot is vacant.
	_ = mac2.conn.Close()
	mac2Stream.unblock()
	waitSignal(t, mac2.done, "mac2 disconnect before demotion notice")
	_ = phone1.conn.Close()
	waitSignal(t, phone1.done, "phone1 disconnect")

	// Mac resumes with invalidated lease1 while controller slot is vacant -> MUST stay observer.
	mac3 := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-3", DeviceName: "Mac", ControlLease: lease1,
	}, true)
	if mac3.resp.Role != proto.PTYRoleObserver || mac3.resp.ControlLease != "" {
		t.Fatalf("demoted controller resumed with stale lease = %+v, want observer", mac3.resp)
	}
	_ = mac3.conn.Close()
	waitSignal(t, mac3.done, "mac3 close")

	// Phone resumes with valid lease2 -> controller, then calls release_control -> invalidates lease2.
	phone2 := attachTestClient(t, t.Context(), s, alicePhone, proto.StreamOpenRequest{
		ClientInstanceID: "ios-3", DeviceName: "iPhone", ControlLease: lease2,
	}, true)
	if phone2.resp.Role != proto.PTYRoleController || phone2.resp.ControlLease == "" || phone2.resp.ControlLease == lease2 {
		t.Fatalf("phone2 resume with lease2 = %+v, want controller", phone2.resp)
	}
	lease2 = phone2.resp.ControlLease
	if err := phone2.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlReleaseControl}); err != nil {
		t.Fatal(err)
	}
	relPres := phone2.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleObserver
	})
	if relPres.ControlLease != "" {
		t.Fatalf("release_control presence still carried lease %q", relPres.ControlLease)
	}
	_ = phone2.conn.Close()
	waitSignal(t, phone2.done, "phone2 close")

	phone3 := attachTestClient(t, t.Context(), s, alicePhone, proto.StreamOpenRequest{
		ClientInstanceID: "ios-4", DeviceName: "iPhone", ControlLease: lease2,
	}, true)
	if phone3.resp.Role != proto.PTYRoleObserver || phone3.resp.ControlLease != "" {
		t.Fatalf("released lease unexpectedly restored controller: %+v", phone3.resp)
	}

	// Explicit observe on hot-migration of controller invalidates lease.
	takeover := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-4", DeviceName: "Mac", AttachMode: proto.PTYAttachTakeover,
	}, true)
	lease3 := takeover.resp.ControlLease
	if takeover.resp.Role != proto.PTYRoleController || lease3 == "" {
		t.Fatalf("takeover resp = %+v", takeover.resp)
	}
	obsMig := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-4", DeviceName: "Mac", AttachMode: proto.PTYAttachObserve,
	}, true)
	if obsMig.resp.Role != proto.PTYRoleObserver || obsMig.resp.ControlLease != "" {
		t.Fatalf("observe hot-migration = %+v, want observer", obsMig.resp)
	}
	waitSignal(t, takeover.done, "takeover leg replaced by observe")
	_ = obsMig.conn.Close()
	waitSignal(t, obsMig.done, "obsMig close")

	staleAfterObserve := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-5", DeviceName: "Mac", ControlLease: lease3,
	}, true)
	if staleAfterObserve.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("lease survived observe migration: %+v", staleAfterObserve.resp)
	}
	_ = staleAfterObserve.conn.Close()
	waitSignal(t, staleAfterObserve.done, "staleAfterObserve close")

	// Hot-migration of controller with attachMode=attach and empty/invalid lease downgrades AND invalidates lease.
	takeover2 := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-6", DeviceName: "Mac", AttachMode: proto.PTYAttachTakeover,
	}, true)
	lease4 := takeover2.resp.ControlLease
	if takeover2.resp.Role != proto.PTYRoleController || lease4 == "" {
		t.Fatalf("takeover2 resp = %+v", takeover2.resp)
	}
	badMig := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-6", DeviceName: "Mac", AttachMode: proto.PTYAttachAttach, ControlLease: "wrong-lease",
	}, true)
	if badMig.resp.Role != proto.PTYRoleObserver || badMig.resp.ControlLease != "" {
		t.Fatalf("invalid-lease hot-migration = %+v, want observer", badMig.resp)
	}
	waitSignal(t, takeover2.done, "takeover2 leg replaced by invalid-lease migration")
	_ = badMig.conn.Close()
	waitSignal(t, badMig.done, "badMig close")

	staleAfterBadMig := attachTestClient(t, t.Context(), s, aliceMac, proto.StreamOpenRequest{
		ClientInstanceID: "mac-7", DeviceName: "Mac", ControlLease: lease4,
	}, true)
	if staleAfterBadMig.resp.Role != proto.PTYRoleObserver || staleAfterBadMig.resp.ControlLease != "" {
		t.Fatalf("lease4 survived invalid-lease hot-migration downgrade: %+v", staleAfterBadMig.resp)
	}
}

func TestResumeRotatesLeaseBeforeUndeliveredDemotion(t *testing.T) {
	h, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(h.CloseAll)
	caller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u", NodeID: "mac"}
	s := createSession(t, h, caller, "lease-switch", CreateOptions{})
	var outbound *blockingWriteStream
	a := attachTestClientWithServerStream(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "A"}, false, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		outbound = newBlockingWriteStream(base)
		return outbound
	})
	defer outbound.unblock()
	readNextOutputSize(t, a, 80, 24, 0)
	outbound.arm()
	if err := s.SetRoute(proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: h.now()}); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, outbound.blocked, "A blocked before B resumes")
	resume := func(id string) *ptyTestClient {
		return attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
			ClientInstanceID: id, AttachMode: proto.PTYAttachAttach, ControlLease: a.resp.ControlLease,
		}, true)
	}
	b := resume("B")
	if b.resp.Role != proto.PTYRoleController || b.resp.ControlLease == "" || b.resp.ControlLease == a.resp.ControlLease {
		t.Fatalf("B did not rotate lease: %+v", b.resp)
	}
	_ = a.conn.Close()
	outbound.unblock()
	waitSignal(t, a.done, "A disconnected without receiving demotion")
	if stale := resume("A"); stale.resp.Role != proto.PTYRoleObserver || stale.resp.ControlLease != "" {
		t.Fatalf("A reclaimed with stale lease: %+v", stale.resp)
	}
}
