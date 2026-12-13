package ptyhost

import (
	"encoding/json"
	"io"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestPTYObserverCloseDeniedSurvivesPresenceFlood(t *testing.T) {
	for _, writeMode := range []string{proto.PTYWriteModeExclusive, proto.PTYWriteModeShared} {
		t.Run(writeMode, func(t *testing.T) {
			handle := newDeterministicGenHandle()
			m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
				return handle, nil
			}))
			t.Cleanup(m.CloseAll)

			ctrlCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-flood", NodeID: "mac", ClientInstanceID: "ctrl", DeviceName: "Mac"}
			obsCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-flood", NodeID: "ios", ClientInstanceID: "obs", DeviceName: "iPhone"}
			s := createSession(t, m, ctrlCaller, "flood-"+writeMode, CreateOptions{WriteMode: writeMode})
			route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

			ctrl := attachTestClient(t, t.Context(), s, ctrlCaller, proto.StreamOpenRequest{
				ClientInstanceID: "ctrl", DeviceName: "Mac",
			}, false)
			var obsStream *blockingWriteStream
			obs := attachTestClientWithServerStream(t, t.Context(), s, obsCaller, proto.StreamOpenRequest{
				ClientInstanceID: "obs", DeviceName: "iPhone", AttachMode: proto.PTYAttachObserve,
			}, true, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
				obsStream = newBlockingWriteStream(base)
				return obsStream
			})
			t.Cleanup(func() {
				obsStream.unblock()
				handle.Terminate()
			})

			readControlType(t, ctrl, proto.PTYControlPresenceUpdate)
			readControlType(t, obs, proto.PTYControlPresenceUpdate)

			// Stall observer's outbound pump mid-write so queued control frames accumulate.
			obsStream.arm()
			if err := s.SetRoute(route); err != nil {
				t.Fatal(err)
			}
			waitSignal(t, obsStream.blocked, "observer outbound write barrier")

			// Flood >32 presence updates and routes before observer sends close.
			for i := 0; i < 40; i++ {
				s.mu.Lock()
				s.enqueuePresenceUpdateLocked()
				s.mu.Unlock()
			}
			// Also trigger shell replacement + stale write in shared mode to verify inputDropped survives too.
			if writeMode == proto.PTYWriteModeShared {
				if _, err := s.ReplaceShell(route); err != nil {
					t.Fatal(err)
				}
				handle.setActiveGen(2)
				if err := obs.fw.WriteData([]byte("stale-under-flood")); err != nil {
					t.Fatal(err)
				}
			}

			// Observer sends close + sync Ping (io.Pipe guarantees inputClose ran under s.mu).
			if err := obs.fw.WriteCloseRequest("req-obs-flood"); err != nil {
				t.Fatal(err)
			}
			if err := obs.fw.WritePing(); err != nil {
				t.Fatal(err)
			}

			// Flood another >32 presence updates AFTER close denial was queued.
			for i := 0; i < 40; i++ {
				s.mu.Lock()
				s.enqueuePresenceUpdateLocked()
				s.mu.Unlock()
			}
			if err := s.SetRoute(route); err != nil {
				t.Fatal(err)
			}

			obsStream.unblock()

			// Drain frames through sync Pong, counting closeDenied and inputDropped.
			var closeDeniedCount int
			var lastCloseDenied proto.PTYCloseDeniedPayload
			var droppedBytes int
			var presenceCount int
			for {
				ft, payload := obs.readFrameBounded(t, defaultTestTimeout)
				if ft == proto.PTYFramePong {
					break
				}
				if ft != proto.PTYFrameControl {
					t.Fatalf("unexpected non-control frame ft=%d before pong", ft)
				}
				var ctrlMsg proto.PTYControlPayload
				if err := json.Unmarshal(payload, &ctrlMsg); err != nil {
					t.Fatalf("decode control %q: %v", payload, err)
				}
				switch ctrlMsg.Type {
				case proto.PTYControlCloseDenied:
					var cd proto.PTYCloseDeniedPayload
					if err := json.Unmarshal(payload, &cd); err != nil {
						t.Fatalf("decode closeDenied %q: %v", payload, err)
					}
					closeDeniedCount++
					lastCloseDenied = cd
				case proto.PTYControlInputDropped:
					droppedBytes += ctrlMsg.Bytes
				case proto.PTYControlPresenceUpdate:
					presenceCount++
				}
			}

			if closeDeniedCount != 1 {
				t.Fatalf("closeDenied count = %d, want exactly 1", closeDeniedCount)
			}
			if lastCloseDenied.RequestID != "req-obs-flood" || lastCloseDenied.Reason == "" {
				t.Fatalf("unexpected closeDenied = %+v", lastCloseDenied)
			}
			if writeMode == proto.PTYWriteModeShared && droppedBytes != len("stale-under-flood") {
				t.Fatalf("inputDropped bytes = %d, want %d", droppedBytes, len("stale-under-flood"))
			}
			if presenceCount > 1 {
				t.Fatalf("expected coalesced presence updates, got %d before pong", presenceCount)
			}
			if m.ActiveCount() != 1 || s.isClosed() {
				t.Fatal("observer close under flood terminated session")
			}

			// Observer stays alive and receives subsequent output (after draining any post-pong presence).
			s.bufferPTYOutputGen([]byte("still-alive"), s.shellGeneration)
			if got := obs.readDataContaining(t, "still-alive", defaultTestTimeout); got != "still-alive" {
				t.Fatalf("observer output after denied close = %q, want still-alive", got)
			}
		})
	}
}

func TestPTYRoleDemotionRacingWithCloseDeliversControlDenied(t *testing.T) {
	for _, writeMode := range []string{proto.PTYWriteModeExclusive, proto.PTYWriteModeShared} {
		t.Run(writeMode, func(t *testing.T) {
			m, _, _, _ := newStubPTYManager(4096)
			t.Cleanup(m.CloseAll)

			callerA := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-demote", NodeID: "devA", ClientInstanceID: "a1", DeviceName: "DeviceA"}
			callerB := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-demote", NodeID: "devB", ClientInstanceID: "b1", DeviceName: "DeviceB"}
			s := createSession(t, m, callerA, "demote-close-"+writeMode, CreateOptions{WriteMode: writeMode})
			route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

			var aStream *blockingWriteStream
			devA := attachTestClientWithServerStream(t, t.Context(), s, callerA, proto.StreamOpenRequest{
				ClientInstanceID: "a1", DeviceName: "DeviceA",
			}, false, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
				aStream = newBlockingWriteStream(base)
				return aStream
			})
			t.Cleanup(aStream.unblock)

			devB := attachTestClient(t, t.Context(), s, callerB, proto.StreamOpenRequest{
				ClientInstanceID: "b1", DeviceName: "DeviceB", AttachMode: proto.PTYAttachObserve,
			}, true)

			readControlType(t, devA, proto.PTYControlPresenceUpdate)
			readControlType(t, devB, proto.PTYControlPresenceUpdate)

			// Stall A's outbound stream so A cannot observe its demotion before sending close.
			aStream.arm()
			if err := s.SetRoute(route); err != nil {
				t.Fatal(err)
			}
			waitSignal(t, aStream.blocked, "DeviceA outbound write barrier")

			// B claims control, demoting A on the host; wait for B's presence_update as deterministic confirmation.
			if err := devB.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
				t.Fatal(err)
			}
			bPres := devB.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
				return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController && c.ControllerDeviceName == "DeviceB"
			})
			if bPres.YourRole != proto.PTYRoleController {
				t.Fatalf("devB did not become controller: %+v", bPres)
			}

			// Flood presence updates while A is still stalled, then A sends close believing it is controller.
			for i := 0; i < 40; i++ {
				s.mu.Lock()
				s.enqueuePresenceUpdateLocked()
				s.mu.Unlock()
			}
			if err := devA.fw.WriteCloseRequest("req-demoted-close"); err != nil {
				t.Fatal(err)
			}
			if err := devA.fw.WritePing(); err != nil {
				t.Fatal(err)
			}

			aStream.unblock()

			var closeDeniedCount int
			var closeDenied proto.PTYCloseDeniedPayload
			var presenceCount int
			var lastPresence proto.PTYControlPayload
			for {
				ft, payload := devA.readFrameBounded(t, defaultTestTimeout)
				if ft == proto.PTYFramePong {
					break
				}
				if ft != proto.PTYFrameControl {
					continue
				}
				var ctrlMsg proto.PTYControlPayload
				if err := json.Unmarshal(payload, &ctrlMsg); err != nil {
					t.Fatalf("decode control %q: %v", payload, err)
				}
				switch ctrlMsg.Type {
				case proto.PTYControlCloseDenied:
					var cd proto.PTYCloseDeniedPayload
					if err := json.Unmarshal(payload, &cd); err != nil {
						t.Fatalf("decode closeDenied %q: %v", payload, err)
					}
					closeDeniedCount++
					closeDenied = cd
				case proto.PTYControlPresenceUpdate:
					presenceCount++
					lastPresence = ctrlMsg
				}
			}

			if closeDeniedCount != 1 {
				t.Fatalf("demoted controller close closeDenied count = %d, want 1", closeDeniedCount)
			}
			if closeDenied.RequestID != "req-demoted-close" || closeDenied.Reason == "" {
				t.Fatalf("unexpected demoted closeDenied = %+v", closeDenied)
			}
			if presenceCount != 1 || lastPresence.YourRole != proto.PTYRoleObserver || lastPresence.ControllerDeviceName != "DeviceB" || lastPresence.ControlLease != "" {
				t.Fatalf("expected 1 coalesced observer presence_update before pong, got count=%d %+v", presenceCount, lastPresence)
			}
			if m.ActiveCount() != 1 || s.isClosed() {
				t.Fatal("demoted controller close terminated session")
			}

			// A stays alive and receives subsequent output.
			s.bufferPTYOutputGen([]byte("post-demote-alive"), 1)
			if got := devA.readDataContaining(t, "post-demote-alive", defaultTestTimeout); got != "post-demote-alive" {
				t.Fatalf("devA output = %q, want post-demote-alive", got)
			}
		})
	}
}
