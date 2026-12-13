package ptyhost

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func readCloseDeniedBounded(t *testing.T, c *ptyTestClient) proto.PTYCloseDeniedPayload {
	t.Helper()
	deadline := time.Now().Add(defaultTestTimeout)
	for time.Now().Before(deadline) {
		ft, payload := c.readFrameBounded(t, time.Until(deadline))
		if ft != proto.PTYFrameControl {
			continue
		}
		var header struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(payload, &header) != nil || header.Type != proto.PTYControlCloseDenied {
			continue
		}
		var cd proto.PTYCloseDeniedPayload
		if err := json.Unmarshal(payload, &cd); err != nil {
			t.Fatalf("decode closeDenied %q: %v", payload, err)
		}
		return cd
	}
	t.Fatal("timed out waiting for closeDenied control frame")
	return proto.PTYCloseDeniedPayload{}
}

func readExitCodeBounded(t *testing.T, c *ptyTestClient) int {
	t.Helper()
	deadline := time.Now().Add(defaultTestTimeout)
	for time.Now().Before(deadline) {
		ft, payload := c.readFrameBounded(t, time.Until(deadline))
		if ft != proto.PTYFrameExit {
			continue
		}
		var ep frame.ExitPayload
		if err := json.Unmarshal(payload, &ep); err != nil {
			t.Fatalf("decode PTYFrameExit %q: %v", payload, err)
		}
		return ep.ExitCode
	}
	t.Fatal("timed out waiting for PTYFrameExit")
	return -1
}

func TestPTYClause6CloseRequestValidationAndDenialFlood(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(m.CloseAll)

	ctrlCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-c6", NodeID: "mac", ClientInstanceID: "ctrl", DeviceName: "Mac"}
	obsCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-c6", NodeID: "ios", ClientInstanceID: "obs", DeviceName: "iPhone"}
	s := createSession(t, m, ctrlCaller, "c6-flood", CreateOptions{WriteMode: proto.PTYWriteModeExclusive})

	ctrl := attachTestClient(t, t.Context(), s, ctrlCaller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", DeviceName: "Mac"}, false)
	defer ctrl.conn.Close()

	// 1. Invalid PTYFrameClose payloads return ErrInvalidCloseRequest without killing the session.
	invalidPayloads := [][]byte{
		nil,
		[]byte(`{}`),
		[]byte(`{"requestID":""}`),
		[]byte(`{"requestID":"` + strings.Repeat("a", proto.MaxPTYCloseRequestIDBytes+1) + `"}`),
		[]byte(`{"requestID":"ok","extra":1}`),
		[]byte(`not-json`),
	}
	for i, bad := range invalidPayloads {
		cli, srv := testkit.NewDuplexPipePair()
		errCh := make(chan error, 1)
		go func() {
			_, err := s.AttachStream(t.Context(), srv, obsCaller, proto.StreamOpenRequest{
				ClientInstanceID: "bad-close", AttachMode: proto.PTYAttachObserve,
			}, true, AttachmentHooks{
				Open: func(resp proto.StreamOpenResponse) error { return frame.WriteJSONLine(srv, resp) },
			})
			errCh <- err
		}()
		br := frame.NewWriter(cli)
		var resp proto.StreamOpenResponse
		if err := frame.ReadJSONLine(bufio.NewReader(cli), frame.MaxHeaderLine, &resp); err != nil || !resp.OK {
			t.Fatalf("case %d open resp: err=%v resp=%+v", i, err, resp)
		}
		if err := br.WriteFrame(proto.PTYFrameClose, bad); err != nil {
			t.Fatalf("case %d write bad close: %v", i, err)
		}
		select {
		case err := <-errCh:
			if !errors.Is(err, ErrInvalidCloseRequest) {
				t.Fatalf("case %d err = %v, want %v", i, err, ErrInvalidCloseRequest)
			}
		case <-time.After(defaultTestTimeout):
			t.Fatalf("case %d timed out waiting for ErrInvalidCloseRequest", i)
		}
		_ = cli.Close()
		if m.ActiveCount() != 1 || s.isClosed() {
			t.Fatalf("case %d invalid close killed session", i)
		}
	}

	// 2. Heavy flood of >64 write control_denied + >64 presence_update must NEVER drop closeDenied,
	//    and a duplicate request while blocked must still yield just one verdict.
	var obsStream *blockingWriteStream
	obs := attachTestClientWithServerStream(t, t.Context(), s, obsCaller, proto.StreamOpenRequest{
		ClientInstanceID: "obs", DeviceName: "iPhone", AttachMode: proto.PTYAttachObserve,
	}, true, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		obsStream = newBlockingWriteStream(base)
		return obsStream
	})
	t.Cleanup(obsStream.unblock)
	_ = obs.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate
	})

	obsStream.arm()
	if err := s.SetRoute(proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, obsStream.blocked, "observer blocked for flood")

	for i := 0; i < 40; i++ {
		if err := obs.fw.WriteData([]byte("x")); err != nil {
			t.Fatal(err)
		}
		s.mu.Lock()
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
	}
	if err := obs.fw.WriteCloseRequest("req-first"); err != nil {
		t.Fatal(err)
	}
	// A retry uses the same request ID.
	if err := obs.fw.WriteCloseRequest("req-first"); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 40; i++ {
		if err := obs.fw.WriteData([]byte("y")); err != nil {
			t.Fatal(err)
		}
		s.mu.Lock()
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
	}
	if err := obs.fw.WritePing(); err != nil {
		t.Fatal(err)
	}

	obsStream.unblock()

	var closeDenieds []proto.PTYCloseDeniedPayload
	var writeDeniedCount int
	for {
		ft, payload := obs.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft != proto.PTYFrameControl {
			continue
		}
		var header proto.PTYControlPayload
		if err := json.Unmarshal(payload, &header); err != nil {
			t.Fatalf("decode control %q: %v", payload, err)
		}
		switch header.Type {
		case proto.PTYControlDenied:
			writeDeniedCount++
		case proto.PTYControlCloseDenied:
			var cd proto.PTYCloseDeniedPayload
			if err := json.Unmarshal(payload, &cd); err != nil {
				t.Fatalf("decode closeDenied %q: %v", payload, err)
			}
			closeDenieds = append(closeDenieds, cd)
		}
	}
	if writeDeniedCount == 0 {
		t.Fatal("expected write control_denied frames during flood")
	}
	if len(closeDenieds) != 1 || closeDenieds[0].RequestID != "req-first" {
		t.Fatalf("closeDenieds = %+v, want exactly 1 for req-first", closeDenieds)
	}
	if len(closeDenieds[0].Reason) == 0 || len(closeDenieds[0].Reason) > proto.MaxPTYHostReasonBytes || !utf8.ValidString(closeDenieds[0].Reason) {
		t.Fatalf("invalid closeDenied reason: %q", closeDenieds[0].Reason)
	}
	if m.ActiveCount() != 1 || s.isClosed() {
		t.Fatal("observer close flood terminated session")
	}
}

func TestPTYClause6CloseVerdictLegSwitchDedupAndExpiry(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	t.Cleanup(m.CloseAll)
	clock := useManualClock(m)
	m.closeVerdictTTL = 30 * time.Second

	ctrlCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-verdict", NodeID: "mac", ClientInstanceID: "ctrl", DeviceName: "Mac"}
	obsCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-verdict", NodeID: "ios", ClientInstanceID: "obs-logical", DeviceName: "iPhone"}
	otherCaller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-verdict", NodeID: "ipad", ClientInstanceID: "ipad-logical", DeviceName: "iPad"}
	s := createSession(t, m, ctrlCaller, "verdict-sess", CreateOptions{})

	ctrl := attachTestClient(t, t.Context(), s, ctrlCaller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", DeviceName: "Mac"}, false)
	defer ctrl.conn.Close()

	var obs1Stream *blockingWriteStream
	obs1 := attachTestClientWithServerStream(t, t.Context(), s, obsCaller, proto.StreamOpenRequest{
		ClientInstanceID: "obs-logical", DeviceName: "iPhone", AttachMode: proto.PTYAttachObserve,
	}, true, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		obs1Stream = newBlockingWriteStream(base)
		return obs1Stream
	})
	t.Cleanup(obs1Stream.unblock)
	_ = obs1.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate
	})

	// Stall obs1 outbound before host sends closeDenied for req-leg-switch.
	obs1Stream.arm()
	if err := s.SetRoute(proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: m.now()}); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, obs1Stream.blocked, "obs1 outbound blocked before close verdict")

	if err := obs1.fw.WriteCloseRequest("req-leg-switch"); err != nil {
		t.Fatal(err)
	}
	// Deterministic barrier: unbuffered DuplexPipeConn ensures WritePing cannot return
	// until readAttachmentInput has completed inputClose under s.mu and read the Ping frame.
	if err := obs1.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	obsLogicalKey := logicalAttachKeyFor(obsCaller, "obs-logical")
	s.mu.Lock()
	st := s.closeStates[obsLogicalKey]
	recorded := st != nil && st.active != nil && st.active.requestID == "req-leg-switch"
	s.mu.Unlock()
	if !recorded {
		t.Fatal("host did not record unsent closeDenied verdict before leg switch")
	}

	// Switch physical leg (same ClientInstanceID) before leg 1 delivers verdict.
	obs2 := attachTestClient(t, t.Context(), s, obsCaller, proto.StreamOpenRequest{
		ClientInstanceID: "obs-logical", DeviceName: "iPhone", AttachMode: proto.PTYAttachObserve,
	}, true)
	obs1Stream.unblock()
	waitSignal(t, obs1.done, "obs1 replaced by obs2")

	// Leg 2 MUST automatically receive the redelivered closeDenied.
	cd := readCloseDeniedBounded(t, obs2)
	if cd.RequestID != "req-leg-switch" || cd.Reason == "" {
		t.Fatalf("redelivered closeDenied = %+v, want req-leg-switch", cd)
	}

	// Now obs2 becomes controller via claim_control and replays duplicate requestID "req-leg-switch":
	// host MUST return original denied verdict WITHOUT executing close.
	if err := obs2.fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
		t.Fatal(err)
	}
	_ = obs2.readControlMatching(t, defaultTestTimeout, func(c proto.PTYControlPayload) bool {
		return c.Type == proto.PTYControlPresenceUpdate && c.YourRole == proto.PTYRoleController
	})
	if err := obs2.fw.WriteCloseRequest("req-leg-switch"); err != nil {
		t.Fatal(err)
	}
	dupCD := readCloseDeniedBounded(t, obs2)
	if dupCD.RequestID != "req-leg-switch" || dupCD.Reason != cd.Reason {
		t.Fatalf("duplicate requestID after promotion = %+v, want original %+v", dupCD, cd)
	}
	if m.ActiveCount() != 1 || s.isClosed() {
		t.Fatal("duplicate requestID re-executed close after promotion")
	}

	// Distinct caller using the same requestID string is isolated.
	other := attachTestClient(t, t.Context(), s, otherCaller, proto.StreamOpenRequest{
		ClientInstanceID: "ipad-logical", DeviceName: "iPad", AttachMode: proto.PTYAttachObserve,
	}, true)
	if err := other.fw.WriteCloseRequest("req-leg-switch"); err != nil {
		t.Fatal(err)
	}
	otherCD := readCloseDeniedBounded(t, other)
	if otherCD.RequestID != "req-leg-switch" {
		t.Fatalf("other caller closeDenied = %+v", otherCD)
	}
	// Explicit detach clears stored verdicts for other's logical attachment.
	if err := other.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, other.done, "other detach")
	s.mu.Lock()
	_, otherExists := s.closeStates[logicalAttachKeyFor(otherCaller, "ipad-logical")]
	s.mu.Unlock()
	if otherExists {
		t.Fatal("PTYFrameDetach did not clean up logical close state")
	}

	// Recovery window expiry cleans up verdicts for disconnected logical attachments.
	_ = obs2.conn.Close()
	waitSignal(t, obs2.done, "obs2 disconnect")
	clock.advance(31 * time.Second)
	s.mu.Lock()
	s.pruneCloseStatesLocked(m.now())
	_, expiredExists := s.closeStates[obsLogicalKey]
	s.mu.Unlock()
	if expiredExists {
		t.Fatal("expired close verdict was not pruned after recovery window TTL")
	}

	// Re-close with a fresh requestID as controller succeeds and sends PTYFrameExit BEFORE stream close.
	ctrl2 := attachTestClient(t, t.Context(), s, ctrlCaller, proto.StreamOpenRequest{
		ClientInstanceID: "ctrl", DeviceName: "Mac", AttachMode: proto.PTYAttachTakeover,
	}, true)
	if err := ctrl2.fw.WriteCloseRequest("req-final-close"); err != nil {
		t.Fatal(err)
	}
	exitCode := readExitCodeBounded(t, ctrl2)
	if exitCode != 0 {
		t.Fatalf("controller close exit code = %d, want 0", exitCode)
	}
	waitSignal(t, ctrl2.done, "ctrl2 done after PTYFrameExit")
	if m.ActiveCount() != 0 {
		t.Fatalf("active sessions after controller close = %d, want 0", m.ActiveCount())
	}
	if _, ok := s.SnapshotInfo(); ok {
		t.Fatal("SnapshotInfo returned true after controller close")
	}
}

func TestPTYClause6RealProcessExitSendsPTYFrameExitBeforeClose(t *testing.T) {
	m, mu, handles, _ := newStubPTYManager(4096)
	t.Cleanup(m.CloseAll)

	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "real-exit", CreateOptions{})
	cli := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1", DeviceName: "Mac"}, false)

	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	fake.Finish(42)

	if code := readExitCodeBounded(t, cli); code != 42 {
		t.Fatalf("real process exit code = %d, want 42", code)
	}
	waitSignal(t, cli.done, "cli done after real exit")
}
