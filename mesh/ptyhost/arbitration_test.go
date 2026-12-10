package ptyhost

import (
	"bytes"
	"context"
	"encoding/json"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestMultiAttachObserverInputDeniedAndResizeIgnored(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	mac := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "mac", ClientInstanceID: "m1", DeviceName: "MacBook Pro"}
	ios := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "ios", ClientInstanceID: "i1", DeviceName: "iPhone 16"}

	sess, _, err := mgr.GetOrCreate("arb-sess", mac, CreateOptions{Cols: 180, Rows: 50})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "arb-sess", Cols: 180, Rows: 50}, false)
	defer macCli.conn.Close()

	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "arb-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	// Drain initial presence updates.
	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })

	// Observer input is dropped and triggers control_denied naming current controller device.
	if err := iosCli.fw.WriteData([]byte("rm -rf /\n")); err != nil {
		t.Fatalf("ios WriteData: %v", err)
	}
	denied := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})
	if denied.ControllerDeviceName != "MacBook Pro" || denied.YourRole != proto.PTYRoleObserver {
		t.Fatalf("unexpected control_denied payload: %+v", denied)
	}

	// Observer resize MUST be ignored so Mac stays 180x50.
	if err := iosCli.fw.WriteResize(48, 20); err != nil {
		t.Fatalf("ios WriteResize: %v", err)
	}
	// Ping roundtrip on observer confirms the preceding resize frame was already processed.
	if err := iosCli.fw.WritePing(); err != nil {
		t.Fatalf("ios WritePing: %v", err)
	}
	for {
		ft, _, err := frame.Read(iosCli.br)
		if err != nil {
			t.Fatalf("ios wait pong: %v", err)
		}
		if ft == proto.PTYFramePong {
			break
		}
	}

	fake.Mu.Lock()
	writtenSnap := fake.Written.String()
	resizes := append([][2]uint16(nil), fake.ResizeCalls...)
	refreshes := append([][2]uint16(nil), fake.RefreshCalls...)
	fake.Mu.Unlock()
	if writtenSnap != "" {
		t.Fatalf("expected observer input dropped, got written=%q", writtenSnap)
	}
	if len(resizes) != 1 || resizes[0] != [2]uint16{180, 50} || len(refreshes) != 0 {
		t.Fatalf("expected PTY to remain 180x50 with no observer resize, got resizes=%+v refreshes=%+v", resizes, refreshes)
	}

	// Observer cannot change writeMode.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlSetWriteMode, WriteMode: proto.PTYWriteModeShared}); err != nil {
		t.Fatalf("ios set_write_mode: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})

	// Controller switches to shared writeMode -> observer input & resize are now allowed.
	if err := macCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlSetWriteMode, WriteMode: proto.PTYWriteModeShared}); err != nil {
		t.Fatalf("mac set_write_mode: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.WriteMode == proto.PTYWriteModeShared
	})
	if err := iosCli.fw.WriteData([]byte("shared_ok")); err != nil {
		t.Fatalf("ios shared WriteData: %v", err)
	}
	if err := iosCli.fw.WriteResize(120, 32); err != nil {
		t.Fatalf("ios shared WriteResize: %v", err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "shared observer write & resize", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return fake.Written.String() == "shared_ok" && len(fake.ResizeCalls) == 2 && fake.ResizeCalls[1] == [2]uint16{120, 32}
	})
}

func TestMultiAttachClaimControlHandoffAndResizeAdoption(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	mac := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "mac", ClientInstanceID: "m1", DeviceName: "MacBook Pro"}
	ios := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "ios", ClientInstanceID: "i1", DeviceName: "iPhone 16"}
	ipad := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "ipad", ClientInstanceID: "p1", DeviceName: "iPad Pro"}

	sess, _, err := mgr.GetOrCreate("claim-sess", mac, CreateOptions{Cols: 180, Rows: 50})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "claim-sess", Cols: 180, Rows: 50}, false)
	defer macCli.conn.Close()

	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "claim-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })

	// iPhone updates its local viewport size while observing (must not resize PTY yet).
	if err := iosCli.fw.WriteResize(64, 30); err != nil {
		t.Fatalf("ios WriteResize: %v", err)
	}
	// iPhone claims control -> broadcasts presence_update to both peers and adopts 64x30.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlClaimControl}); err != nil {
		t.Fatalf("ios claim_control: %v", err)
	}

	macUpdate := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPhone 16"
	})
	if macUpdate.YourRole != proto.PTYRoleObserver || macUpdate.Cols != 64 || macUpdate.Rows != 30 {
		t.Fatalf("unexpected mac presence after handoff: %+v", macUpdate)
	}
	iosUpdate := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPhone 16"
	})
	if iosUpdate.YourRole != proto.PTYRoleController {
		t.Fatalf("unexpected ios presence after handoff: %+v", iosUpdate)
	}

	testkit.WaitForCondition(t, 2*time.Second, "PTY adopted iPhone 64x30", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return len(fake.ResizeCalls) >= 2 && fake.ResizeCalls[len(fake.ResizeCalls)-1] == [2]uint16{64, 30}
	})

	// Demoted Mac input is now rejected with control_denied naming iPhone 16.
	if err := macCli.fw.WriteData([]byte("blocked")); err != nil {
		t.Fatalf("mac WriteData: %v", err)
	}
	denied := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})
	if denied.ControllerDeviceName != "iPhone 16" {
		t.Fatalf("expected controllerDeviceName='iPhone 16', got %+v", denied)
	}

	// New controller iPhone writes cleanly.
	if err := iosCli.fw.WriteData([]byte("ios_cmd")); err != nil {
		t.Fatalf("ios WriteData: %v", err)
	}
	testkit.WaitForCondition(t, 2*time.Second, "ios input received", func() bool {
		fake.Mu.Lock()
		defer fake.Mu.Unlock()
		return fake.Written.String() == "ios_cmd"
	})

	// release_control clears controllerID without auto-promoting Mac.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlReleaseControl}); err != nil {
		t.Fatalf("ios release_control: %v", err)
	}
	released := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerID == 0
	})
	if released.YourRole != proto.PTYRoleObserver {
		t.Fatalf("expected Mac to stay observer on release_control, got %+v", released)
	}

	// AttachMode=takeover grabs control immediately.
	ipadCli := attachTestClient(t, ctx, sess, ipad, proto.StreamOpenRequest{
		Kind:       proto.StreamPeerPTY,
		SessionID:  "claim-sess",
		Cols:       110,
		Rows:       38,
		AttachMode: proto.PTYAttachTakeover,
	}, true)
	defer ipadCli.conn.Close()
	if ipadCli.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected takeover role=controller, got %q", ipadCli.resp.Role)
	}
	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPad Pro"
	})
}

func TestPTYFrameControlAndDetachRoundtrip(t *testing.T) {
	var buf bytes.Buffer
	fw := frame.NewWriter(&buf)

	want := proto.PTYControlPayload{
		Action:               proto.PTYControlClaimControl,
		Cols:                 120,
		Rows:                 40,
		ControllerDeviceName: "iPhone",
	}
	if err := fw.WriteControl(want); err != nil {
		t.Fatalf("WriteControl: %v", err)
	}
	if err := fw.WriteDetach(); err != nil {
		t.Fatalf("WriteDetach: %v", err)
	}

	ft1, p1, err := frame.Read(&buf)
	if err != nil || ft1 != proto.PTYFrameControl {
		t.Fatalf("frame 1: ft=%d err=%v", ft1, err)
	}
	var got proto.PTYControlPayload
	if err := json.Unmarshal(p1, &got); err != nil || got.Action != want.Action || got.Cols != 120 || got.Rows != 40 {
		t.Fatalf("unmarshal control: err=%v got=%+v", err, got)
	}

	ft2, p2, _, err := frame.ReadInto(&buf, nil)
	if err != nil || ft2 != proto.PTYFrameDetach || len(p2) != 0 {
		t.Fatalf("frame 2: ft=%d len=%d err=%v", ft2, len(p2), err)
	}

	// Verify backward-compatible JSON omitempty on StreamOpenRequest.
	raw, err := json.Marshal(proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("marshal legacy StreamOpenRequest: %v", err)
	}
	for _, forbidden := range []string{"cwd", "command", "args", "env", "attachMode", "clientInstanceId", "deviceName", "labels", "ringCapacityBytes"} {
		if strings.Contains(string(raw), `"`+forbidden+`"`) {
			t.Fatalf("expected %q omitted from minimal StreamOpenRequest JSON, got %s", forbidden, string(raw))
		}
	}
}
