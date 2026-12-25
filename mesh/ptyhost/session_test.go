package ptyhost

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

func newTestManagedSession(ringCap int, fake *testkit.FakePTYHandle) *Session {
	mgr := NewHost()
	mgr.ringCap = ringCap
	sess := &Session{
		id:           "test-session",
		manager:      mgr,
		pty:          fake,
		ringCap:      ringCap,
		ring:         make([]byte, ringCap),
		attachments:  make(map[uint64]*ptyAttachment),
		writeMode:    proto.PTYWriteModeExclusive,
		readLoopDone: make(chan struct{}),
	}
	mgr.mu.Lock()
	mgr.sessions[sess.id] = sess
	mgr.mu.Unlock()
	go sess.readPTYLoop()
	return sess
}

func TestAlignPTYReplayPrefixEdgeCases(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want string
	}{
		{name: "mid-utf8-continuation", in: "\xbd\xa0你好世界", want: "你好世界"},
		{name: "mid-csi", in: "38;2;255;0;0mhello\x1b[0mworld", want: "\x1b[0mworld"},
		{name: "mid-decset-sync-end", in: "[?2026l\x1b[?25hPROMPT> ", want: "\x1b[?25hPROMPT> "},
		{name: "mid-osc-bel", in: "window title\x07PROMPT> ", want: "PROMPT> "},
		{name: "mid-osc-st", in: "window title\x1b\\\x1b[1;1HFrame", want: "\x1b[1;1HFrame"},
		{name: "mid-line", in: "partial line\nClean line 2\n", want: "Clean line 2\n"},
		{name: "already-clean-esc", in: "\x1b[?25hHello", want: "\x1b[?25hHello"},
		{name: "leading-st", in: "\x1b\\AfterST", want: "AfterST"},
		{name: "plain-ascii", in: "HelloWorld", want: "HelloWorld"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			skip := alignPTYReplayPrefix([]byte(tc.in), len(tc.in))
			got := tc.in[skip:]
			if got != tc.want {
				t.Fatalf("alignPTYReplayPrefix(%q) skipped %d -> %q, want %q", tc.in, skip, got, tc.want)
			}
		})
	}
}

func TestManagedPTYSessionLiveBackpressureNoByteDropOrOffsetDesync(t *testing.T) {
	fake := testkit.NewFakePTYHandle()
	// Deliberately tiny 4 KB ring vs ~80 KB burst + intentionally slow attached reader.
	sess := newTestManagedSession(4096, fake)
	defer sess.Terminate()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	clientConn, serverConn := net.Pipe()
	defer clientConn.Close()

	attachDone := make(chan struct{})
	go func() {
		defer close(attachDone)
		sess.Attach(ctx, serverConn, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "fixture-client",
			Cols:             100,
			Rows:             30,
			SessionID:        sess.id,
		}, proto.RouteMeshDirect, false)
	}()

	br := bufio.NewReader(clientConn)
	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("frame.ReadJSONLine openResp: err=%v resp=%+v", err, openResp)
	}

	// Produce 20x the ring capacity of AI-TUI-like frames containing DEC 2026 sync-output,
	// DECTCEM cursor hide/show, and multi-byte UTF-8 box-drawing + CJK text.
	var expected bytes.Buffer
	const frameCount = 600
	writeDone := make(chan error, 1)
	go func() {
		for i := 0; i < frameCount; i++ {
			frame := "\x1b[?2026h\x1b[?25l╭─ AI 思考中 frame " + strings.Repeat("你", 12) + " ─╮\r\n\x1b[?25h\x1b[?2026l"
			expected.WriteString(frame)
			if _, err := fake.OutW.Write([]byte(frame)); err != nil {
				writeDone <- err
				return
			}
		}
		writeDone <- nil
	}()

	// Intentionally read slowly to trigger heavy backpressure on readPTYLoop.
	var got bytes.Buffer
	for got.Len() < frameCount*len("\x1b[?2026h\x1b[?25l╭─ AI 思考中 frame "+strings.Repeat("你", 12)+" ─╮\r\n\x1b[?25h\x1b[?2026l") {
		ft, payload, err := frame.Read(br)
		if err != nil {
			t.Fatalf("frame.Read: %v (got=%d bytes)", err, got.Len())
		}
		if ft == proto.PTYFrameData {
			got.Write(payload)
			time.Sleep(150 * time.Microsecond)
		}
	}

	if werr := <-writeDone; werr != nil {
		t.Fatalf("producer write error: %v", werr)
	}
	if !bytes.Equal(got.Bytes(), expected.Bytes()) {
		t.Fatalf("live stream corrupted/dropped bytes under backpressure: got %d bytes, want %d bytes", got.Len(), expected.Len())
	}

	sess.mu.Lock()
	totalBytes := sess.totalBytes
	sess.mu.Unlock()
	if uint64(got.Len()) != totalBytes {
		t.Fatalf("client receivedBytes (%d) desynced from server totalBytes (%d)", got.Len(), totalBytes)
	}

	// Disconnect stream #1 and reattach with exact receivedBytes -> zero stale replay!
	_ = clientConn.Close()
	<-attachDone

	clientConn2, serverConn2 := net.Pipe()
	defer clientConn2.Close()
	attachDone2 := make(chan struct{})
	go func() {
		defer close(attachDone2)
		sess.Attach(ctx, serverConn2, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "fixture-client",
			Cols:             100,
			Rows:             30,
			SessionID:        sess.id,
			ResumeOffset:     uint64(got.Len()),
		}, proto.RouteMeshDirect, true)
	}()

	br2 := bufio.NewReader(clientConn2)
	var openResp2 proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br2, frame.MaxHeaderLine, &openResp2); err != nil || !openResp2.OK || !openResp2.Resumed {
		t.Fatalf("reattach openResp2: err=%v resp=%+v", err, openResp2)
	}
	if openResp2.CurrentOffset != uint64(got.Len()) {
		t.Fatalf("expected CurrentOffset=%d, got %d", got.Len(), openResp2.CurrentOffset)
	}

	// Emit fresh post-reattach marker and finish shell: client must receive ONLY the new marker.
	go func() {
		_, _ = fake.OutW.Write([]byte("POST_REATTACH_EXACT"))
		fake.Finish(0)
	}()

	var post bytes.Buffer
	for {
		ft, payload, err := frame.Read(br2)
		if err != nil {
			t.Fatalf("frame.Read #2: %v", err)
		}
		if ft == proto.PTYFrameData {
			post.Write(payload)
		} else if ft == proto.PTYFrameExit {
			break
		}
	}
	if post.String() != "POST_REATTACH_EXACT" {
		t.Fatalf("expected exact post-reattach output with zero stale replay, got %q", post.String())
	}
	_ = clientConn2.Close()
	<-attachDone2
}

func TestManagedPTYSessionDetachedOverflowAlignsBoundaryAndForcesRefreshSize(t *testing.T) {
	fake := testkit.NewFakePTYHandle()
	// 96-byte ring capacity so detached writes reliably overflow mid-UTF-8 rune.
	sess := newTestManagedSession(96, fake)
	defer sess.Terminate()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Initial attach at 100x30.
	c1, s1 := net.Pipe()
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		sess.Attach(ctx, s1, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "fixture-client",
			Cols:             100,
			Rows:             30,
			SessionID:        sess.id,
		}, proto.RouteMeshDirect, false)
	}()
	br1 := bufio.NewReader(c1)
	var resp1 proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br1, frame.MaxHeaderLine, &resp1); err != nil || !resp1.OK {
		t.Fatalf("initial attach failed: err=%v resp=%+v", err, resp1)
	}
	go func() {
		_, _ = fake.OutW.Write([]byte("INIT"))
	}()
	ft, payload, err := frame.Read(br1)
	if err != nil || ft != proto.PTYFrameControl {
		t.Fatalf("expected initial outputSize control: ft=%d payload=%q err=%v", ft, string(payload), err)
	}
	var initSize proto.PTYOutputSizePayload
	if err := json.Unmarshal(payload, &initSize); err != nil || initSize.Cols != 100 || initSize.Rows != 30 || initSize.AtOffset != 0 {
		t.Fatalf("unexpected initial outputSize: %q err=%v", string(payload), err)
	}
	ft, payload, err = frame.Read(br1)
	if err != nil || ft != proto.PTYFrameControl {
		t.Fatalf("expected initial outputGeneration control: ft=%d payload=%q err=%v", ft, string(payload), err)
	}
	var initGen proto.PTYOutputGenerationPayload
	if err := json.Unmarshal(payload, &initGen); err != nil || initGen.ShellGeneration != 1 || initGen.AtOffset != 0 {
		t.Fatalf("unexpected initial outputGeneration: %q err=%v", string(payload), err)
	}
	ft, payload, err = frame.Read(br1)
	if err != nil || ft != proto.PTYFrameData || string(payload) != "INIT" {
		t.Fatalf("unexpected initial frame: ft=%d payload=%q err=%v", ft, string(payload), err)
	}
	received := uint64(len(payload))
	_ = c1.Close()
	<-done1

	// 2. While detached, overflow the 96-byte ring with 1 byte + repeating 3-byte UTF-8 runes ("你" = 3 bytes)
	// so rawBase lands on a UTF-8 continuation byte (0xBD or 0xA0)!
	overflowPayload := strings.Repeat("你", 80) + "Z"
	if !sess.bufferPTYOutputGen([]byte(overflowPayload), 1) {
		t.Fatal("session closed during detached output")
	}
	wantTotal := received + uint64(len(overflowPayload))

	// 3. Reattach with UNCHANGED (100, 30), valid ControlLease, and stale ResumeOffset (= 4 < rawBase = 149).
	c2, s2 := net.Pipe()
	defer c2.Close()
	done2 := make(chan struct{})
	go func() {
		defer close(done2)
		sess.Attach(ctx, s2, proto.StreamOpenRequest{
			Kind:             proto.StreamPeerPTY,
			ClientInstanceID: "fixture-client",
			Cols:             100,
			Rows:             30,
			SessionID:        sess.id,
			ResumeOffset:     received,
			ControlLease:     resp1.ControlLease,
		}, proto.RouteMeshDirect, true)
	}()

	br2 := bufio.NewReader(c2)
	var resp2 proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br2, frame.MaxHeaderLine, &resp2); err != nil || !resp2.OK || !resp2.Resumed {
		t.Fatalf("reattach failed: err=%v resp=%+v", err, resp2)
	}
	rawBase := wantTotal - 96
	if resp2.BaseOffset <= rawBase {
		t.Fatalf("expected aligned BaseOffset > rawBase (%d), got %d", rawBase, resp2.BaseOffset)
	}

	var replayed bytes.Buffer
	for {
		ft, payload, err := frame.Read(br2)
		if err != nil {
			t.Fatalf("frame.Read replay: %v", err)
		}
		if ft == proto.PTYFrameData {
			replayed.Write(payload)
			if resp2.BaseOffset+uint64(replayed.Len()) == wantTotal {
				if err := frame.NewWriter(c2).WritePing(); err != nil {
					t.Fatal(err)
				}
			}
		} else if ft == proto.PTYFramePong {
			fake.Finish(0)
		} else if ft == proto.PTYFrameExit {
			break
		}
	}
	_ = c2.Close()
	<-done2

	if !utf8.Valid(replayed.Bytes()) {
		t.Fatalf("expected valid UTF-8 replay after detached overflow, got invalid bytes %x", replayed.Bytes())
	}
	if !strings.HasPrefix(replayed.String(), "你") || !strings.HasSuffix(replayed.String(), "Z") {
		t.Fatalf("unexpected aligned replay content: %q", replayed.String())
	}
	if resp2.BaseOffset+uint64(replayed.Len()) != wantTotal {
		t.Fatalf("offset accounting mismatch after overflow: BaseOffset(%d) + replayed(%d) != totalBytes(%d)",
			resp2.BaseOffset, replayed.Len(), wantTotal)
	}

	// Verify reattach with unchanged (100, 30) invoked RefreshSize (SIGWINCH path) rather than only no-op Resize!
	fake.Mu.Lock()
	refreshes := append([][2]uint16(nil), fake.RefreshCalls...)
	fake.Mu.Unlock()
	if len(refreshes) != 1 || refreshes[0] != [2]uint16{100, 30} {
		t.Fatalf("expected exactly one RefreshSize(100, 30) on reattach, got %+v", refreshes)
	}
}
