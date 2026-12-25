package ptyhost

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func readNextOutputSize(t *testing.T, c *ptyTestClient, cols, rows uint16, at uint64) {
	t.Helper()
	for {
		ft, payload := c.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameData {
			t.Fatalf("data %q arrived before outputSize %dx%d at %d", payload, cols, rows, at)
		}
		if ft != proto.PTYFrameControl {
			t.Fatalf("frame %d %q, want outputSize", ft, payload)
		}
		var size proto.PTYOutputSizePayload
		if json.Unmarshal(payload, &size) != nil || size.Type != proto.PTYControlOutputSize {
			continue
		}
		if size.Cols != cols || size.Rows != rows || size.AtOffset != at {
			t.Fatalf("outputSize = %+v, want %dx%d at %d", size, cols, rows, at)
		}
		return
	}
}

func TestObserverReceivesOutputSizeBeforeFirstData(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "obs-size", CreateOptions{Cols: 94, Rows: 37})
	obs := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "only",
		AttachMode:       proto.PTYAttachObserve,
		Cols:             94,
		Rows:             37,
	}, false)
	defer obs.conn.Close()

	if !s.bufferPTYOutputGen([]byte("hi"), 1) {
		t.Fatal("session closed before output")
	}
	readNextOutputSize(t, obs, 94, 37, 0)
	readOutputGenFrame(t, obs, 1, 0)
	readDataExactFrame(t, obs, "hi")
}

func TestControllerResizeReachesEveryAttachmentAndSkipsUnchanged(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "size-order", CreateOptions{Cols: 80, Rows: 24})
	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "mac", Cols: 80, Rows: 24}, false)
	defer ctrl.conn.Close()
	obs := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "phone", AttachMode: proto.PTYAttachObserve, Cols: 40, Rows: 12,
	}, true)
	defer obs.conn.Close()

	if !s.bufferPTYOutputGen([]byte("AAAA"), 1) {
		t.Fatal("buffer")
	}
	readNextOutputSize(t, ctrl, 80, 24, 0)
	readNextOutputSize(t, obs, 80, 24, 0)
	readOutputGenFrame(t, ctrl, 1, 0)
	readDataExactFrame(t, ctrl, "AAAA")
	readOutputGenFrame(t, obs, 1, 0)
	readDataExactFrame(t, obs, "AAAA")

	if err := ctrl.fw.WriteResize(94, 37); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, ctrl, 94, 37, 4)
	readNextOutputSize(t, obs, 94, 37, 4)
	if err := ctrl.fw.WriteResize(100, 30); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, ctrl, 100, 30, 4)
	readNextOutputSize(t, obs, 100, 30, 4)

	if err := ctrl.fw.WriteResize(100, 30); err != nil {
		t.Fatal(err)
	}
	if err := ctrl.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	ft, payload := ctrl.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFramePong {
		t.Fatalf("unchanged resize produced %d %q", ft, payload)
	}

	replay := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "late", AttachMode: proto.PTYAttachObserve, ResumeOffset: 0,
	}, true)
	defer replay.conn.Close()
	readNextOutputSize(t, replay, 80, 24, 0)
	readOutputGenFrame(t, replay, 1, 0)
	readDataExactFrame(t, replay, "AAAA")
	readNextOutputSize(t, replay, 100, 30, 4)
}

func TestSizeAndGenerationAtSameOffsetAnnounceSizeFirst(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true}
	s := createSession(t, m, caller, "size-gen", CreateOptions{Cols: 80, Rows: 24})
	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c"}, false)
	defer c.conn.Close()
	if !s.bufferPTYOutputGen([]byte("OLD"), 1) {
		t.Fatal("buffer")
	}
	readNextOutputSize(t, c, 80, 24, 0)
	readOutputGenFrame(t, c, 1, 0)
	readDataExactFrame(t, c, "OLD")

	s.mu.Lock()
	before := append([]outputSizeBound(nil), s.activeSizeBoundsLocked()...)
	s.mu.Unlock()
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore}
	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d %v", gen, err)
	}
	s.mu.Lock()
	after := append([]outputSizeBound(nil), s.activeSizeBoundsLocked()...)
	s.mu.Unlock()
	if len(before) != len(after) || before[0] != after[0] {
		t.Fatalf("shell replacement changed size bounds %v -> %v", before, after)
	}
	if err := s.CommitSize(100, 30, false); err != nil {
		t.Fatal(err)
	}
	if !s.bufferPTYOutputGen([]byte("NEW"), 2) {
		t.Fatal("buffer gen 2")
	}
	if replaced := readControlType(t, c, proto.PTYControlShellReplaced); replaced.ShellGeneration != 2 {
		t.Fatalf("shellReplaced = %+v", replaced)
	}
	readControlType(t, c, "route")
	readNextOutputSize(t, c, 100, 30, 3)
	readOutputGenFrame(t, c, 2, 3)
	readDataExactFrame(t, c, "NEW")
}

func TestSizeCommitFailureDoesNotPublish(t *testing.T) {
	handle := &denyResizeHandle{FakePTYHandle: testkit.NewFakePTYHandle()}
	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	caller := Caller{Local: true}
	s := createSession(t, m, caller, "size-fail", CreateOptions{Cols: 80, Rows: 24})
	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c", Cols: 80, Rows: 24}, false)
	defer c.conn.Close()
	readNextOutputSize(t, c, 80, 24, 0)

	handle.deny = true
	err := s.CommitSize(100, 30, false)
	if err == nil || !strings.Contains(err.Error(), "ioctl failed") {
		t.Fatalf("CommitSize error = %v", err)
	}
	s.mu.Lock()
	cols, rows := s.cols, s.rows
	s.mu.Unlock()
	if cols != 80 || rows != 24 {
		t.Fatalf("authoritative size changed to %dx%d", cols, rows)
	}
	if err := c.fw.WriteResize(110, 28); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	ft, payload := c.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFramePong {
		t.Fatalf("failed resize published %d %q", ft, payload)
	}
	if c.resp.OK && s.isClosed() {
		t.Fatal("resize failure closed the session")
	}
}

type denyResizeHandle struct {
	*testkit.FakePTYHandle
	deny bool
}

func (h *denyResizeHandle) Resize(cols, rows uint16) error {
	if h.deny {
		return errors.New("ioctl failed")
	}
	return h.FakePTYHandle.Resize(cols, rows)
}

func (h *denyResizeHandle) RefreshSize(cols, rows uint16) error {
	if h.deny {
		return errors.New("ioctl failed")
	}
	return h.FakePTYHandle.RefreshSize(cols, rows)
}

func TestSharedWritersSeeOneSizeSequenceAndReadOnlyObserverDoesNot(t *testing.T) {
	m, mu, handles, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "shared-size", CreateOptions{Cols: 80, Rows: 24, WriteMode: proto.PTYWriteModeShared})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	a := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "a", Cols: 80, Rows: 24}, false)
	defer a.conn.Close()
	readNextOutputSize(t, a, 80, 24, 0)
	b := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "b", AttachMode: proto.PTYAttachObserve, Cols: 40, Rows: 12,
	}, true)
	defer b.conn.Close()
	readNextOutputSize(t, b, 80, 24, 0)

	if err := a.fw.WriteResize(90, 20); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, a, 90, 20, 0)
	readNextOutputSize(t, b, 90, 20, 0)
	if err := b.fw.WriteResize(110, 28); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, a, 110, 28, 0)
	readNextOutputSize(t, b, 110, 28, 0)

	exclusive, emu, ehandles, _ := newStubPTYManager(4096)
	defer exclusive.CloseAll()
	es := createSession(t, exclusive, caller, "ro-size", CreateOptions{Cols: 180, Rows: 50})
	emu.Lock()
	efake := (*ehandles)[0]
	emu.Unlock()
	ctrl := attachTestClient(t, t.Context(), es, caller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", Cols: 180, Rows: 50}, false)
	defer ctrl.conn.Close()
	readNextOutputSize(t, ctrl, 180, 50, 0)
	ro := attachTestClient(t, t.Context(), es, caller, proto.StreamOpenRequest{
		ClientInstanceID: "ro", AttachMode: proto.PTYAttachObserve, Cols: 40, Rows: 12,
	}, true)
	defer ro.conn.Close()
	// Idle read-only observer receives host size immediately without waiting for output.
	readNextOutputSize(t, ro, 180, 50, 0)
	if err := ro.fw.WriteResize(50, 20); err != nil {
		t.Fatal(err)
	}
	if err := ro.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		ft, payload := ro.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft != proto.PTYFrameControl {
			t.Fatalf("read-only resize published %d %q", ft, payload)
		}
		var header struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(payload, &header) != nil || header.Type != proto.PTYControlPresenceUpdate {
			t.Fatalf("read-only resize published %d %q", ft, payload)
		}
	}
	efake.Mu.Lock()
	n := len(efake.ResizeCalls)
	efake.Mu.Unlock()
	if n != 1 {
		t.Fatalf("read-only observer resized the PTY (%d calls)", n)
	}
	info, ok := es.SnapshotInfo()
	if !ok || info.Cols != 180 || info.Rows != 50 {
		t.Fatalf("session size = %+v", info)
	}
	var observerCols uint16
	for _, att := range info.Attachments {
		if att.Role == proto.PTYRoleObserver {
			observerCols = att.Cols
		}
	}
	if observerCols != 50 {
		t.Fatalf("observer viewport = %d, want 50", observerCols)
	}
	fake.Mu.Lock()
	sharedResizes := len(fake.ResizeCalls)
	fake.Mu.Unlock()
	if sharedResizes < 3 {
		t.Fatalf("shared writers did not resize, calls=%d", sharedResizes)
	}
}

func TestOverflowResetAnnouncesSizeBeforeRecoveryAndBoundsEvict(t *testing.T) {
	s := &Session{}
	if !s.recordSizeLocked(0, 80, 24) || s.recordSizeLocked(0, 80, 24) {
		t.Fatal("same size must not append")
	}
	if !s.recordSizeLocked(0, 94, 37) || !s.recordSizeLocked(0, 100, 30) {
		t.Fatal("same offset must replace")
	}
	if got := s.activeSizeBoundsLocked(); len(got) != 1 || got[0] != (outputSizeBound{offset: 0, cols: 100, rows: 30}) {
		t.Fatalf("last size at offset = %+v", got)
	}
	for i := 1; i <= 100; i++ {
		s.recordSizeLocked(uint64(i), uint16(2+(i%50)), uint16(1+(i%20)))
	}
	s.trimSizeBoundsLocked(90)
	active := s.activeSizeBoundsLocked()
	if len(active) == 0 || active[0].offset > 90 {
		t.Fatalf("covering bound dropped: %+v", active)
	}
	for _, bound := range active[1:] {
		if bound.offset <= 90 {
			t.Fatalf("bound at %d survived base 90", bound.offset)
		}
	}
	if len(s.sizeBounds) > 20 || s.sizeBoundHead != 0 {
		t.Fatalf("bounds not released: len=%d head=%d", len(s.sizeBounds), s.sizeBoundHead)
	}

	// A stalled controller never overflows: unread controller bytes apply
	// backpressure. Stall the observer and let the controller drain.
	m, mu, handles, _ := newStubPTYManager(64)
	defer m.CloseAll()
	ctrlCaller := Caller{Local: true, DeviceName: "Mac"}
	obsCaller := Caller{Local: true, DeviceName: "Phone"}
	live := createSession(t, m, ctrlCaller, "overflow-size", CreateOptions{Cols: 80, Rows: 24})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	ctrl := attachTestClient(t, t.Context(), live, ctrlCaller, proto.StreamOpenRequest{ClientInstanceID: "c", Cols: 80, Rows: 24}, false)
	defer ctrl.conn.Close()
	obs := attachTestClient(t, t.Context(), live, obsCaller, proto.StreamOpenRequest{
		ClientInstanceID: "o", AttachMode: proto.PTYAttachObserve,
	}, true)
	defer obs.conn.Close()

	const burst = 200
	writeErr := make(chan error, 1)
	go func() {
		_, err := fake.OutW.Write(bytes.Repeat([]byte("A"), burst))
		writeErr <- err
	}()
	var got bytes.Buffer
	for got.Len() < burst {
		ft, payload := ctrl.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameData {
			got.Write(payload)
		}
	}
	if err := <-writeErr; err != nil {
		t.Fatalf("producer: %v", err)
	}
	if got.Len() != burst {
		t.Fatalf("controller drained %d bytes, want %d", got.Len(), burst)
	}

	sawOverflow := false
	sawSize := false
	var aligned uint64
	for {
		ft, payload := obs.readFrameBounded(t, defaultTestTimeout)
		if ft != proto.PTYFrameControl && ft != proto.PTYFrameData {
			t.Fatalf("frame %d %q", ft, payload)
		}
		if ft == proto.PTYFrameData {
			if !sawOverflow || !sawSize {
				t.Fatalf("data before reset size, overflow=%v size=%v data=%q", sawOverflow, sawSize, payload)
			}
			if string(payload) != OverflowRecoverySequence {
				t.Fatalf("first data after size = %q, want recovery", payload)
			}
			return
		}
		var header struct {
			Type       string `json:"type"`
			BaseOffset uint64 `json:"baseOffset"`
		}
		if json.Unmarshal(payload, &header) != nil {
			t.Fatalf("control %q", payload)
		}
		if header.Type == proto.PTYControlOverflowReset {
			sawOverflow = true
			aligned = header.BaseOffset
			continue
		}
		if header.Type == proto.PTYControlOutputSize && sawOverflow {
			var size proto.PTYOutputSizePayload
			if json.Unmarshal(payload, &size) != nil || size.AtOffset != aligned || size.Cols != 80 || size.Rows != 24 {
				t.Fatalf("reset outputSize = %s, want 80x24 at %d", payload, aligned)
			}
			sawSize = true
		}
	}
}

func TestClampConPTYSizeAndCommitPublishesAppliedValue(t *testing.T) {
	if c, r := clampConPTYSize(40000, 10); c != 32767 || r != 10 {
		t.Fatalf("cols clamp = %dx%d", c, r)
	}
	if c, r := clampConPTYSize(80, 40000); c != 80 || r != 32767 {
		t.Fatalf("rows clamp = %dx%d", c, r)
	}
	if c, r := clampConPTYSize(80, 24); c != 80 || r != 24 {
		t.Fatalf("in range = %dx%d", c, r)
	}
	if c, r := clampConPTYSize(32767, 32767); c != 32767 || r != 32767 {
		t.Fatalf("limit = %dx%d", c, r)
	}

	handle := &clampedApplyHandle{FakePTYHandle: testkit.NewFakePTYHandle()}
	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	caller := Caller{Local: true}
	s := createSession(t, m, caller, "clamp", CreateOptions{Cols: 80, Rows: 24})
	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c", Cols: 80, Rows: 24}, false)
	defer c.conn.Close()
	readNextOutputSize(t, c, 80, 24, 0)
	if err := s.CommitSize(40000, 40000, false); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, c, 32767, 32767, 0)
	s.mu.Lock()
	cols, rows := s.cols, s.rows
	s.mu.Unlock()
	if cols != 32767 || rows != 32767 {
		t.Fatalf("authoritative = %dx%d", cols, rows)
	}
}

type clampedApplyHandle struct {
	*testkit.FakePTYHandle
}

func (h *clampedApplyHandle) AppliedPTYSize() (uint16, uint16) {
	h.Mu.Lock()
	defer h.Mu.Unlock()
	if n := len(h.ResizeCalls); n > 0 {
		return clampConPTYSize(h.ResizeCalls[n-1][0], h.ResizeCalls[n-1][1])
	}
	return 80, 24
}

func TestSilentColdResumeAndIdleObserverReceiveOutputSize(t *testing.T) {
	m, mu, handles, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "silent-resume", CreateOptions{Cols: 80, Rows: 24})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "mac", Cols: 80, Rows: 24}, false)
	lease := ctrl.resp.ControlLease
	readNextOutputSize(t, ctrl, 80, 24, 0)
	if !s.bufferPTYOutputGen([]byte("hello"), 1) {
		t.Fatal("buffer")
	}
	readOutputGenFrame(t, ctrl, 1, 0)
	readDataExactFrame(t, ctrl, "hello")

	// Resize at offset 5 with zero subsequent output, then detach.
	if err := ctrl.fw.WriteResize(110, 32); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, ctrl, 110, 32, 5)
	if err := ctrl.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, ctrl.done, "ctrl detach")

	// (a) Cold-resume observer at cursor == totalBytes (5) with zero new bytes:
	// MUST receive outputSize(110, 32, 5) immediately before pong.
	obs := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "cold-obs",
		AttachMode:       proto.PTYAttachObserve,
		ResumeOffset:     5,
	}, true)
	defer obs.conn.Close()
	if err := obs.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, obs, 110, 32, 5)
	if ft, payload := obs.readFrameBounded(t, defaultTestTimeout); ft != proto.PTYFramePong {
		t.Fatalf("after silent observer outputSize got ft=%d %q, want pong", ft, payload)
	}

	// (b) Cold-resume controller at cursor == totalBytes (5) with unchanged size 110x32:
	// MUST invoke RefreshSize AND still announce outputSize(110, 32, 5) immediately.
	ctrl2 := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "mac",
		Cols:             110,
		Rows:             32,
		ResumeOffset:     5,
		ControlLease:     lease,
	}, true)
	defer ctrl2.conn.Close()
	readNextOutputSize(t, ctrl2, 110, 32, 5)
	fake.Mu.Lock()
	refreshes := append([][2]uint16(nil), fake.RefreshCalls...)
	fake.Mu.Unlock()
	if len(refreshes) != 1 || refreshes[0] != [2]uint16{110, 32} {
		t.Fatalf("silent controller refresh = %+v, want [110 32]", refreshes)
	}

	// (c) Same-offset back-and-forth (110x32 -> 130x40 -> 110x32) wakes attached
	// clients that observed 130x40 while keeping sizeBounds compact.
	if err := ctrl2.fw.WriteResize(130, 40); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, obs, 130, 40, 5)
	if err := ctrl2.fw.WriteResize(110, 32); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, obs, 110, 32, 5)
	s.mu.Lock()
	bounds := append([]outputSizeBound(nil), s.activeSizeBoundsLocked()...)
	s.mu.Unlock()
	if len(bounds) != 2 || bounds[1] != (outputSizeBound{offset: 5, cols: 110, rows: 32}) {
		t.Fatalf("unexpected bounds after round-trip: %+v", bounds)
	}
}

func TestOverflowResetAnnouncesNonInitialSizeAtAlignedOffset(t *testing.T) {
	m, mu, handles, _ := newStubPTYManager(64)
	defer m.CloseAll()
	ctrlCaller := Caller{Local: true, DeviceName: "Mac"}
	obsCaller := Caller{Local: true, DeviceName: "Phone"}
	live := createSession(t, m, ctrlCaller, "overflow-non-init", CreateOptions{Cols: 80, Rows: 24})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctrl := attachTestClient(t, t.Context(), live, ctrlCaller, proto.StreamOpenRequest{ClientInstanceID: "c", Cols: 80, Rows: 24}, false)
	defer ctrl.conn.Close()
	readNextOutputSize(t, ctrl, 80, 24, 0)

	obs := attachTestClient(t, t.Context(), live, obsCaller, proto.StreamOpenRequest{
		ClientInstanceID: "o", AttachMode: proto.PTYAttachObserve,
	}, true)
	defer obs.conn.Close()
	readNextOutputSize(t, obs, 80, 24, 0)

	// Write 40 bytes at 80x24, resize to 120x36 at offset 40, then burst 200 bytes
	// to overflow the 64-byte ring so aligned falls in [176, 240) (covering size 120x36).
	writeAll := func(b []byte) {
		errCh := make(chan error, 1)
		go func() {
			_, err := fake.OutW.Write(b)
			errCh <- err
		}()
		var got int
		for got < len(b) {
			ft, payload := ctrl.readFrameBounded(t, defaultTestTimeout)
			if ft == proto.PTYFrameData {
				got += len(payload)
			}
		}
		if err := <-errCh; err != nil {
			t.Fatal(err)
		}
	}

	writeAll(bytes.Repeat([]byte("A"), 40))
	if err := live.CommitSize(120, 36, false); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, ctrl, 120, 36, 40)
	writeAll(bytes.Repeat([]byte("B"), 200))

	// Now commit a THIRD distinct size 140x42 at offset 240 so aligned (< 240)
	// must announce 120x36 (neither initial 80x24 nor latest 140x42), then 140x42 at 240.
	if err := live.CommitSize(140, 42, false); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, ctrl, 140, 42, 240)

	var aligned uint64
	sawOverflow := false
	sawResetSize := false
	sawRecovery := false
	var afterRecovery bytes.Buffer
	for {
		ft, payload := obs.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameControl {
			var header struct {
				Type       string `json:"type"`
				BaseOffset uint64 `json:"baseOffset"`
			}
			if err := json.Unmarshal(payload, &header); err != nil {
				t.Fatal(err)
			}
			switch header.Type {
			case proto.PTYControlPresenceUpdate, proto.PTYControlOutputGeneration:
				continue
			case proto.PTYControlOverflowReset:
				sawOverflow = true
				aligned = header.BaseOffset
				if aligned <= 40 || aligned >= 240 {
					t.Fatalf("aligned = %d, want in (40, 240)", aligned)
				}
			case proto.PTYControlOutputSize:
				var size proto.PTYOutputSizePayload
				if err := json.Unmarshal(payload, &size); err != nil {
					t.Fatal(err)
				}
				if !sawResetSize {
					if !sawOverflow || size.Cols != 120 || size.Rows != 36 || size.AtOffset != aligned {
						t.Fatalf("reset outputSize = %+v, want 120x36 at %d (sawOverflow=%v)", size, aligned, sawOverflow)
					}
					sawResetSize = true
				} else {
					if !sawRecovery || aligned+uint64(afterRecovery.Len()) != 240 {
						t.Fatalf("post-reset size arrived at %d before offset 240 (recovery=%v)", aligned+uint64(afterRecovery.Len()), sawRecovery)
					}
					if size.Cols != 140 || size.Rows != 42 || size.AtOffset != 240 {
						t.Fatalf("post-reset outputSize = %+v, want 140x42 at 240", size)
					}
					return
				}
			}
		} else if ft == proto.PTYFrameData {
			if !sawOverflow || !sawResetSize {
				t.Fatalf("data %q arrived before overflow+size", payload)
			}
			if !sawRecovery {
				if string(payload) != OverflowRecoverySequence {
					t.Fatalf("first data = %q, want recovery", payload)
				}
				sawRecovery = true
			} else {
				afterRecovery.Write(payload)
			}
		}
	}
}

type blockingResizeHandle struct {
	*testkit.FakePTYHandle
	mu           sync.Mutex
	blockOnCols  uint16
	entered      chan struct{}
	release      chan struct{}
	enteredOnce  sync.Once
	notifyOnCols uint16
	notified     chan struct{}
	notifiedOnce sync.Once
}

func (h *blockingResizeHandle) Resize(cols, rows uint16) error {
	h.mu.Lock()
	block := h.blockOnCols != 0 && cols == h.blockOnCols
	entered := h.entered
	release := h.release
	notify := h.notifyOnCols != 0 && cols == h.notifyOnCols
	notified := h.notified
	h.mu.Unlock()
	if block {
		h.enteredOnce.Do(func() { close(entered) })
		<-release
	}
	err := h.FakePTYHandle.Resize(cols, rows)
	if notify {
		h.notifiedOnce.Do(func() { close(notified) })
	}
	return err
}

func TestConcurrentTakeoverAndRefreshCannotOverwriteNewerSize(t *testing.T) {
	handle := &blockingResizeHandle{
		FakePTYHandle: testkit.NewFakePTYHandle(),
		blockOnCols:   120,
		entered:       make(chan struct{}),
		release:       make(chan struct{}),
		notifyOnCols:  140,
		notified:      make(chan struct{}),
	}
	releaseOnce := sync.OnceFunc(func() { close(handle.release) })
	defer releaseOnce()

	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "auth-race", CreateOptions{Cols: 80, Rows: 24})

	ctrlA := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "a", Cols: 80, Rows: 24}, false)
	defer ctrlA.conn.Close()
	readNextOutputSize(t, ctrlA, 80, 24, 0)

	obsB := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "b", AttachMode: proto.PTYAttachObserve, Cols: 120, Rows: 40,
	}, true)
	defer obsB.conn.Close()
	readNextOutputSize(t, obsB, 80, 24, 0)

	// (a) obsB claims control with 120x40: demotes ctrlA under s.mu while holding
	// s.sizeMu, then blocks inside Resize(120, 40). While obsB is in flight,
	// demoted ctrlA sends WriteResize(90, 20) + WritePing(). Once released,
	// ctrlA's stale 90x20 MUST NOT reach PTY Resize and authoritative size MUST be 120x40.
	if err := obsB.fw.WriteControlJSON(proto.PTYControlPayload{
		Type: proto.PTYControlClaimControl, Cols: 120, Rows: 40,
	}); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, handle.entered, "obsB claim_control entered Resize(120, 40)")

	if err := ctrlA.fw.WriteResize(90, 20); err != nil {
		t.Fatal(err)
	}
	if err := ctrlA.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	// Release obsB's Resize(120, 40), then wait for both ctrlA and obsB pongs.
	releaseOnce()
	if err := obsB.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	var leaseB string
	for {
		ft, payload := obsB.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft == proto.PTYFrameControl {
			var size proto.PTYOutputSizePayload
			if json.Unmarshal(payload, &size) == nil && size.Cols == 90 && size.Rows == 20 {
				t.Fatalf("demoted controller applied stale resize 90x20: %s", payload)
			}
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && ctrl.Type == proto.PTYControlPresenceUpdate &&
				ctrl.YourRole == proto.PTYRoleController && ctrl.ControlLease != "" {
				leaseB = ctrl.ControlLease
			}
		}
	}
	for {
		ft, payload := ctrlA.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft == proto.PTYFrameControl {
			var size proto.PTYOutputSizePayload
			if json.Unmarshal(payload, &size) == nil && size.Cols == 90 && size.Rows == 20 {
				t.Fatalf("demoted controller received own stale resize 90x20: %s", payload)
			}
		}
	}
	handle.Mu.Lock()
	for _, call := range handle.ResizeCalls {
		if call == [2]uint16{90, 20} {
			handle.Mu.Unlock()
			t.Fatalf("demoted controller reached PTY Resize(90, 20): %+v", handle.ResizeCalls)
		}
	}
	handle.Mu.Unlock()
	s.mu.Lock()
	finalCols, finalRows := s.cols, s.rows
	s.mu.Unlock()
	if finalCols != 120 || finalRows != 40 {
		t.Fatalf("final authoritative size = %dx%d, want 120x40", finalCols, finalRows)
	}

	// (b) Delayed refreshPending must re-read authoritative size (not overwrite
	// a newer WriteResize that arrived before replay finished).
	if leaseB == "" {
		leaseB = obsB.readControlMatching(t, defaultTestTimeout, func(p proto.PTYControlPayload) bool {
			return p.Type == proto.PTYControlPresenceUpdate && p.YourRole == proto.PTYRoleController && p.ControlLease != ""
		}).ControlLease
	}
	if err := obsB.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, obsB.done, "obsB detach")
	if !s.bufferPTYOutputGen([]byte("abc"), 1) {
		t.Fatal("buffer")
	}

	resumedB := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "b",
		Cols:             120,
		Rows:             40,
		ResumeOffset:     0,
		ControlLease:     leaseB,
	}, true)
	defer resumedB.conn.Close()
	// Before draining "abc" (which triggers refreshPending at offset 3), send a
	// newer resize 140x44 and wait until it enters Resize under s.sizeMu. Any
	// subsequent refreshPending serializes behind s.sizeMu and sees 140x44.
	if err := resumedB.fw.WriteResize(140, 44); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, handle.notified, "WriteResize(140, 44) applied")
	// Drain replay up through "abc" (offset 3), which triggers refreshPending.
	for {
		ft, payload := resumedB.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameData && string(payload) == "abc" {
			break
		}
	}
	// Now ping so we synchronize after the post-replay refreshPending completes.
	if err := resumedB.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		ft, _ := resumedB.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
	}
	handle.Mu.Lock()
	refreshes := append([][2]uint16(nil), handle.RefreshCalls...)
	handle.Mu.Unlock()
	if len(refreshes) != 1 || refreshes[0] != [2]uint16{140, 44} {
		t.Fatalf("delayed refresh used stale size: %+v, want [140 44]", refreshes)
	}
}

func TestSharedWriterResizeDuringControllerReplayNotOverwrittenByRefresh(t *testing.T) {
	m, mu, handles, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "shared-refresh", CreateOptions{Cols: 80, Rows: 24, WriteMode: proto.PTYWriteModeShared})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", Cols: 80, Rows: 24}, false)
	lease := ctrl.resp.ControlLease
	readNextOutputSize(t, ctrl, 80, 24, 0)
	if !s.bufferPTYOutputGen([]byte("backlog"), 1) {
		t.Fatal("buffer")
	}
	readOutputGenFrame(t, ctrl, 1, 0)
	readDataExactFrame(t, ctrl, "backlog")
	if err := ctrl.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, ctrl.done, "ctrl detach")

	// Shared writer B stays attached while controller A resumes from offset 0 with 80x24.
	sharedB := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "shared-b", AttachMode: proto.PTYAttachObserve, Cols: 120, Rows: 35,
	}, true)
	defer sharedB.conn.Close()
	readNextOutputSize(t, sharedB, 80, 24, 0)
	readOutputGenFrame(t, sharedB, 1, 0)
	readDataExactFrame(t, sharedB, "backlog")

	resumedA := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "ctrl", Cols: 80, Rows: 24, ResumeOffset: 0, ControlLease: lease,
	}, true)
	defer resumedA.conn.Close()

	// While resumedA still has not drained "backlog" (refreshPending waiting for offset 7),
	// shared writer B commits 120x35.
	if err := sharedB.fw.WriteResize(120, 35); err != nil {
		t.Fatal(err)
	}
	readNextOutputSize(t, sharedB, 120, 35, 7)

	// Now resumedA drains "backlog", triggering refreshPending at offset 7.
	for {
		ft, payload := resumedA.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameData && string(payload) == "backlog" {
			break
		}
	}
	if err := resumedA.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		ft, payload := resumedA.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft == proto.PTYFrameControl {
			var size proto.PTYOutputSizePayload
			if json.Unmarshal(payload, &size) == nil && size.AtOffset == 7 && (size.Cols != 120 || size.Rows != 35) {
				t.Fatalf("refresh reverted shared writer size at offset 7: %+v", size)
			}
		}
	}
	fake.Mu.Lock()
	refreshes := append([][2]uint16(nil), fake.RefreshCalls...)
	fake.Mu.Unlock()
	if len(refreshes) != 1 || refreshes[0] != [2]uint16{120, 35} {
		t.Fatalf("delayed refresh = %+v, want [120 35]", refreshes)
	}
	s.mu.Lock()
	cols, rows := s.cols, s.rows
	s.mu.Unlock()
	if cols != 120 || rows != 35 {
		t.Fatalf("authoritative size = %dx%d, want 120x35", cols, rows)
	}
}

func TestAttachStreamSerializesFreshControllerResizeAgainstResumedController(t *testing.T) {
	handle := &blockingResizeHandle{
		FakePTYHandle: testkit.NewFakePTYHandle(),
		blockOnCols:   100,
		entered:       make(chan struct{}),
		release:       make(chan struct{}),
	}
	releaseOnce := sync.OnceFunc(func() { close(handle.release) })
	defer releaseOnce()

	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	// Install hook on Host.now before any goroutines start so concurrent
	// openAttachmentWithSize calls never race on the m.now function field.
	var watchResumed atomic.Bool
	resumedAtLock := make(chan struct{})
	resumedAtLockOnce := sync.OnceFunc(func() { close(resumedAtLock) })
	origNow := m.now
	m.now = func() time.Time {
		if watchResumed.Load() {
			resumedAtLockOnce()
		}
		return origNow()
	}
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "attach-serialize", CreateOptions{Cols: 80, Rows: 24})

	// Initial controller gets a valid lease and detaches, leaving controllerID == 0.
	orig := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "orig", Cols: 80, Rows: 24}, false)
	lease := orig.resp.ControlLease
	readNextOutputSize(t, orig, 80, 24, 0)
	if err := orig.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, orig.done, "orig detach")

	// Fresh (!resumed) attach requests 100x30 while controllerID == 0 and blocks
	// inside Resize(100, 30) while holding s.sizeMu.
	freshCh := make(chan *ptyTestClient, 1)
	go func() {
		freshCh <- attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
			ClientInstanceID: "fresh", Cols: 100, Rows: 30,
		}, false)
	}()
	waitSignal(t, handle.entered, "fresh attach entered Resize(100, 30)")

	// Concurrently, orig tries to resume with its previously valid lease.
	// Host.now is called inside openAttachmentWithSize right before s.sizeMu.Lock,
	// giving a deterministic barrier proving orig entered the contention window
	// before fresh releases s.sizeMu.
	watchResumed.Store(true)
	resumedCh := make(chan *ptyTestClient, 1)
	go func() {
		resumedCh <- attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
			ClientInstanceID: "orig", Cols: 80, Rows: 24, ControlLease: lease,
		}, true)
	}()
	waitSignal(t, resumedAtLock, "resumed attach entered openAttachmentWithSize")
	select {
	case got := <-resumedCh:
		t.Fatalf("resumed attach bypassed s.sizeMu while fresh resize was in flight: %+v", got.resp)
	default:
	}

	releaseOnce()
	fresh := <-freshCh
	defer fresh.conn.Close()
	resumed := <-resumedCh
	defer resumed.conn.Close()

	if fresh.resp.Role != proto.PTYRoleController {
		t.Fatalf("fresh attach that committed 100x30 became %q, want controller", fresh.resp.Role)
	}
	if resumed.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("resumed attach stole controller during fresh resize: %+v", resumed.resp)
	}
	readNextOutputSize(t, fresh, 100, 30, 0)
	readNextOutputSize(t, resumed, 100, 30, 0)
}

type deferredResizeHandle struct {
	*testkit.FakePTYHandle
	mu           sync.Mutex
	disconnected bool
	desired      [2]uint16
}

func (h *deferredResizeHandle) Resize(cols, rows uint16) error {
	h.mu.Lock()
	h.desired = [2]uint16{cols, rows}
	disconnected := h.disconnected
	h.mu.Unlock()
	if disconnected {
		return ErrPTYSizeDeferred
	}
	return h.FakePTYHandle.Resize(cols, rows)
}

func (h *deferredResizeHandle) RefreshSize(cols, rows uint16) error {
	h.mu.Lock()
	h.desired = [2]uint16{cols, rows}
	disconnected := h.disconnected
	h.mu.Unlock()
	if disconnected {
		return ErrPTYSizeDeferred
	}
	return h.FakePTYHandle.RefreshSize(cols, rows)
}

func TestSharedWriterDeferredResizeDuringControllerReplayPreserved(t *testing.T) {
	handle := &deferredResizeHandle{FakePTYHandle: testkit.NewFakePTYHandle()}
	m := NewHost(WithStarter(func(cols, rows uint16, _ LaunchSpec) (Handle, error) {
		handle.mu.Lock()
		handle.desired = [2]uint16{cols, rows}
		handle.mu.Unlock()
		return handle, nil
	}))
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "shared-deferred", CreateOptions{Cols: 80, Rows: 24, WriteMode: proto.PTYWriteModeShared})

	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", Cols: 80, Rows: 24}, false)
	lease := ctrl.resp.ControlLease
	readNextOutputSize(t, ctrl, 80, 24, 0)
	if !s.bufferPTYOutputGen([]byte("backlog"), 1) {
		t.Fatal("buffer")
	}
	readOutputGenFrame(t, ctrl, 1, 0)
	readDataExactFrame(t, ctrl, "backlog")
	if err := ctrl.fw.WriteDetach(); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, ctrl.done, "ctrl detach")

	sharedB := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "shared-b", AttachMode: proto.PTYAttachObserve, Cols: 120, Rows: 35,
	}, true)
	defer sharedB.conn.Close()
	readNextOutputSize(t, sharedB, 80, 24, 0)
	readOutputGenFrame(t, sharedB, 1, 0)
	readDataExactFrame(t, sharedB, "backlog")

	// Disconnect the underlying PTY (simulating SSH transport drop).
	handle.mu.Lock()
	handle.disconnected = true
	handle.mu.Unlock()

	resumedA := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "ctrl", Cols: 80, Rows: 24, ResumeOffset: 0, ControlLease: lease,
	}, true)
	defer resumedA.conn.Close()

	// While resumedA still has refreshPending waiting on offset 7, shared writer B
	// submits 120x35 (stored as deferred intent on handle, returning ErrPTYSizeDeferred).
	if err := sharedB.fw.WriteResize(120, 35); err != nil {
		t.Fatal(err)
	}
	if err := sharedB.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	for {
		ft, payload := sharedB.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			break
		}
		if ft != proto.PTYFrameControl {
			t.Fatalf("unexpected frame on sharedB before pong: ft=%d %q", ft, payload)
		}
		var header struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(payload, &header) != nil || header.Type != proto.PTYControlPresenceUpdate {
			t.Fatalf("deferred resize published unexpected control: %s", payload)
		}
	}

	// Drain "backlog" on resumedA so refreshPending runs at offset 7, then sync via ping.
	for {
		ft, payload := resumedA.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFrameData && string(payload) == "backlog" {
			break
		}
	}
	if err := resumedA.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, resumedA)

	// Deferred desired size 120x35 MUST NOT be overwritten back to 80x24.
	handle.mu.Lock()
	gotDesired := handle.desired
	handle.mu.Unlock()
	if gotDesired != [2]uint16{120, 35} {
		t.Fatalf("delayed refresh overwrote deferred shared desired size: got %v, want [120 35]", gotDesired)
	}
	handle.Mu.Lock()
	refreshes := len(handle.RefreshCalls)
	handle.Mu.Unlock()
	if refreshes != 0 {
		t.Fatalf("expected 0 live RefreshSize calls while deferred, got %d", refreshes)
	}
}

func TestAttachStreamCommitSizeFailureRejectsCleanlyWithoutSideEffects(t *testing.T) {
	handle := &denyResizeHandle{FakePTYHandle: testkit.NewFakePTYHandle()}
	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "attach-fail", CreateOptions{Cols: 80, Rows: 24})

	ctrl := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "ctrl", Cols: 80, Rows: 24}, false)
	defer ctrl.conn.Close()
	readNextOutputSize(t, ctrl, 80, 24, 0)

	handle.deny = true

	// Attempt !resumed takeover via AttachWithCaller (PEER_PTY framing): must return
	// structured StreamOpenResponse{OK:false, Error:"ioctl failed"} without demoting
	// ctrl or emitting stale presence_update.
	cli, srv := net.Pipe()
	defer cli.Close()
	done := make(chan struct{})
	go func() {
		defer close(done)
		s.AttachWithCaller(context.Background(), srv, caller, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "challenger",
			AttachMode:       proto.PTYAttachTakeover,
			Cols:             100,
			Rows:             30,
		}, proto.RouteMeshDirect, false)
	}()
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(cli), frame.MaxHeaderLine, &resp); err != nil {
		t.Fatalf("expected structured StreamOpenResponse on CommitSize failure, got %v", err)
	}
	if resp.OK || !strings.Contains(resp.Error, "ioctl failed") || resp.ErrorCode != "" {
		t.Fatalf("unexpected reject response = %+v", resp)
	}
	waitSignal(t, done, "rejected attach exited")

	// Existing controller must remain controller, size unchanged, and no stale presence.
	if err := ctrl.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	if ft, payload := ctrl.readFrameBounded(t, defaultTestTimeout); ft != proto.PTYFramePong {
		t.Fatalf("failed challenger attach emitted frame on existing controller: ft=%d %q", ft, payload)
	}
	info, ok := s.SnapshotInfo()
	if !ok || info.Cols != 80 || info.Rows != 24 || info.AttachmentCount != 1 || info.ControllerID == 0 {
		t.Fatalf("session state corrupted by failed attach: %+v", info)
	}
}

type closeAwareBlockingResizeHandle struct {
	*testkit.FakePTYHandle
	blockOnCols uint16
	entered     chan struct{}
	enteredOnce sync.Once
	closedCh    chan struct{}
	closedOnce  sync.Once
}

func (h *closeAwareBlockingResizeHandle) Resize(cols, rows uint16) error {
	if h.blockOnCols != 0 && cols == h.blockOnCols {
		h.enteredOnce.Do(func() { close(h.entered) })
		<-h.closedCh
		return os.ErrClosed
	}
	return h.FakePTYHandle.Resize(cols, rows)
}

func (h *closeAwareBlockingResizeHandle) Close() error {
	err := h.FakePTYHandle.Close()
	h.closedOnce.Do(func() { close(h.closedCh) })
	return err
}

func TestAttachStreamNaturalExitDuringResizeDeliversOutputAndExit(t *testing.T) {
	handle := &closeAwareBlockingResizeHandle{
		FakePTYHandle: testkit.NewFakePTYHandle(),
		blockOnCols:   100,
		entered:       make(chan struct{}),
		closedCh:      make(chan struct{}),
	}
	m := NewHost(WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) { return handle, nil }))
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "natural-exit-attach", CreateOptions{Cols: 80, Rows: 24})

	if _, err := handle.OutW.Write([]byte("hello-before-exit")); err != nil {
		t.Fatalf("emit output: %v", err)
	}

	cli, srv := testkit.NewDuplexPipePair()
	defer cli.Close()
	type attachResult struct {
		code *int
		err  error
	}
	resCh := make(chan attachResult, 1)
	go func() {
		code, err := s.AttachStream(t.Context(), srv, caller, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "fresh",
			Cols:             100,
			Rows:             30,
		}, false, AttachmentHooks{
			Open: func(resp proto.StreamOpenResponse) error {
				resp.RouteKind = proto.RouteMeshDirect
				return frame.WriteJSONLine(srv, resp)
			},
		})
		resCh <- attachResult{code: code, err: err}
	}()

	waitSignal(t, handle.entered, "fresh attach entered Resize(100, 30)")
	// Child exits naturally with status 255 while openAttachmentWithSize is in
	// Resize. readPTYLoop marks s.exited = true before calling handle.Close(),
	// unblocking Resize with os.ErrClosed. Attach must still succeed and deliver
	// outputSize(80x24), outputGeneration(1), buffered output, and exit(255).
	handle.Finish(255)
	waitSignal(t, s.Done(), "session readPTYLoop finished natural exit")

	br := bufio.NewReader(cli)
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &resp); err != nil {
		t.Fatalf("read open response: %v", err)
	}
	if !resp.OK {
		t.Fatalf("natural exit during attach resize rejected attach: %+v", resp)
	}
	client := &ptyTestClient{conn: cli, br: br, fw: frame.NewWriter(cli), resp: resp}
	readNextOutputSize(t, client, 80, 24, 0)
	readOutputGenFrame(t, client, 1, 0)
	readDataExactFrame(t, client, "hello-before-exit")
	ft, payload := client.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFrameExit {
		t.Fatalf("expected PTYFrameExit after buffered output, got ft=%d payload=%q", ft, payload)
	}
	var exitPayload frame.ExitPayload
	if err := json.Unmarshal(payload, &exitPayload); err != nil || exitPayload.ExitCode != 255 {
		t.Fatalf("exit payload = %q err=%v, want exitCode=255", payload, err)
	}

	timer := time.NewTimer(defaultTestTimeout)
	defer timer.Stop()
	select {
	case res := <-resCh:
		if res.err != nil || res.code == nil || *res.code != 255 {
			t.Fatalf("AttachStream = (%v, %v), want (255, nil)", res.code, res.err)
		}
	case <-timer.C:
		t.Fatal("timed out waiting for AttachStream to return")
	}
}
