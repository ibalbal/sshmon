package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/quic-go/quic-go"
	"sshmon/mesh/proto"
)

func shortSocketTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp(shortTestBaseDir(), "sm-pty-*")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func enableHostPTYOnDaemon(t *testing.T, sockPath string) {
	t.Helper()
	client := unixHTTPClient(sockPath)
	polBody, _ := json.Marshal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	})
	reqPut, _ := http.NewRequest(http.MethodPut, "http://unix/v1/self-policy", bytes.NewReader(polBody))
	reqPut.Header.Set("Content-Type", "application/json")
	putResp, err := client.Do(reqPut)
	if err != nil || putResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT /v1/self-policy failed: err=%v resp=%v", err, putResp)
	}
	_ = putResp.Body.Close()
}

func TestResumablePeerPTYReplaysMissedOutputAndSurvivesQUICDrop(t *testing.T) {
	tmp := shortSocketTempDir(t)
	sockA := filepath.Join(tmp, "sock-a", "control.sock")
	sockB := filepath.Join(tmp, "sock-b", "control.sock")

	peerA, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: sockA})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: sockB})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	connectSameAccountPair(t, peerA, peerB)
	enableHostPTYOnDaemon(t, sockB)

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	sessionID := "pty-resume-test-001"
	s1, resp1, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:      proto.StreamPeerPTY,
		Cols:      100,
		Rows:      30,
		Term:      "xterm-256color",
		SessionID: sessionID,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream #1: %v", err)
	}
	if resp1.Resumed {
		t.Fatalf("expected initial stream Resumed=false, got true")
	}

	fw1 := NewPTYFrameWriter(s1)
	// Verify application-level PTYFramePing -> PTYFramePong roundtrip
	if err := fw1.WritePing(); err != nil {
		t.Fatalf("WritePing: %v", err)
	}
	// Run a command whose executed output differs from its typed input (so PTY echo cannot prematurely match),
	// then emit a second marker while the stream is detached!
	if err := fw1.WriteData([]byte(testBeforeDetachCmd())); err != nil {
		t.Fatalf("WriteData: %v", err)
	}

	var received1 bytes.Buffer
	gotPong := false
	for !strings.Contains(received1.String(), "BEFORE_OK_DROP") || !gotPong {
		ft, payload, err := ReadPTYFrame(s1)
		if err != nil {
			t.Fatalf("ReadPTYFrame #1: %v (received=%q)", err, received1.String())
		}
		if ft == proto.PTYFramePong {
			gotPong = true
		} else if ft == proto.PTYFrameData {
			received1.Write(payload)
		}
	}

	// Abruptly drop QUIC stream #1 WITHOUT sending PTYFrameClose!
	s1.CancelRead(0)
	_ = s1.Close()

	// Wait long enough for the detached background subshell to emit WHILE_OK_DETACHED into the ring buffer.
	time.Sleep(700 * time.Millisecond)

	if peerB.ptyManager.ActiveCount() != 1 {
		t.Fatalf("expected persistent PTY session to remain alive while detached, activeCount=%d", peerB.ptyManager.ActiveCount())
	}

	// Reattach using the exact received byte offset!
	offset := uint64(received1.Len())
	s2, resp2, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:         proto.StreamPeerPTY,
		Cols:         120,
		Rows:         40,
		Term:         "xterm-256color",
		SessionID:    sessionID,
		ResumeOffset: offset,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream #2 (resume): %v", err)
	}
	defer s2.Close()
	if !resp2.Resumed {
		t.Fatalf("expected reattached stream Resumed=true, got false")
	}

	fw2 := NewPTYFrameWriter(s2)
	if err := fw2.WriteData([]byte(testAfterResumeCmd())); err != nil {
		t.Fatalf("WriteData #2: %v", err)
	}

	var received2 bytes.Buffer
	gotExit := false
	exitCode := -1
	for {
		ft, payload, err := ReadPTYFrame(s2)
		if err != nil {
			t.Fatalf("ReadPTYFrame #2: %v (replayed=%q)", err, received2.String())
		}
		if ft == proto.PTYFrameData {
			received2.Write(payload)
		} else if ft == proto.PTYFrameExit {
			var ep PTYExitPayload
			_ = json.Unmarshal(payload, &ep)
			gotExit = true
			exitCode = ep.ExitCode
			break
		}
	}
	if !gotExit || exitCode != 0 {
		t.Fatalf("expected clean exitCode=0 after resume, got gotExit=%v exitCode=%d", gotExit, exitCode)
	}
	replayed := received2.String()
	if !strings.Contains(replayed, "WHILE_OK_DETACHED") {
		t.Fatalf("expected missed detached output to replay cleanly, got %q", replayed)
	}
	if !strings.Contains(replayed, "AFTER_OK_RESUME") {
		t.Fatalf("expected post-resume command output, got %q", replayed)
	}
}

func TestRunAttachPTYWithSessionTransparentReconnectOnConnDrop(t *testing.T) {
	tmp := shortSocketTempDir(t)
	sockA := filepath.Join(tmp, "sock-a", "control.sock")
	sockB := filepath.Join(tmp, "sock-b", "control.sock")

	peerA, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: sockA})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: sockB})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	connectSameAccountPair(t, peerA, peerB)
	enableHostPTYOnDaemon(t, sockB)

	ptyMaster, ptySlave, cleanupLocalPTY := openTestLocalPTY(t, 100, 30)
	defer cleanupLocalPTY()

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	var outMu sync.Mutex
	var outBuf bytes.Buffer
	syncWriter := &lockedBufferWriter{mu: &outMu, buf: &outBuf}

	cliDone := make(chan struct{})
	var cliCode int
	var cliErr error
	go func() {
		cliCode, cliErr = RunAttachPTYWithSession(ctx, sockA, peerB.SelfNodeID(), "pty-cli-reconnect-01", ptySlave, syncWriter)
		close(cliDone)
	}()

	_, _ = ptyMaster.Write([]byte(testStepOneCmd()))
	waitForBufferSubstring(t, &outMu, &outBuf, "STEP_OK_ONE", 10*time.Second)

	// Simulate an abrupt underlying QUIC connection drop on peerA (like Wi-Fi switch or NAT timeout)!
	peerA.connMu.Lock()
	if entry := peerA.activeConns[peerB.SelfNodeID()]; entry != nil {
		delete(peerA.activeConns, peerB.SelfNodeID())
		entry.closeGracefully()
	}
	peerA.connMu.Unlock()

	// Wait briefly for transparent reattach and issue a second command on the SAME shell!
	time.Sleep(900 * time.Millisecond)
	_, _ = ptyMaster.Write([]byte(testStepTwoExitCmd(5)))

	select {
	case <-cliDone:
	case <-ctx.Done():
		outMu.Lock()
		snap := outBuf.String()
		outMu.Unlock()
		t.Fatalf("RunAttachPTYWithSession timed out after simulated QUIC drop; output=%q", snap)
	}
	if cliErr != nil {
		t.Fatalf("RunAttachPTYWithSession failed after QUIC drop: %v", cliErr)
	}
	if cliCode != 5 {
		t.Fatalf("expected exit code 5 after seamless reconnect, got %d", cliCode)
	}
	outMu.Lock()
	finalOut := outBuf.String()
	outMu.Unlock()
	if !strings.Contains(finalOut, "STEP_AFTER_DROP_TWO") {
		t.Fatalf("expected post-drop command output, got %q", finalOut)
	}
}

func TestResumablePeerPTYRejectsOtherPeerIdentityAndExplicitCloseTerminates(t *testing.T) {
	tmp := shortSocketTempDir(t)
	sockA := filepath.Join(tmp, "sock-a", "control.sock")
	sockB := filepath.Join(tmp, "sock-b", "control.sock")
	sockC := filepath.Join(tmp, "sock-c", "control.sock")

	peerA, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: sockA})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: sockB})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	peerC, err := NewDaemon(Config{StateDir: filepath.Join(tmp, "c"), ControlSocket: sockC})
	if err != nil {
		t.Fatalf("NewDaemon C: %v", err)
	}
	defer peerC.Close()
	if err := peerC.Start(); err != nil {
		t.Fatalf("Start C: %v", err)
	}

	connectSameAccountPair(t, peerA, peerB)
	connectSameAccountPair(t, peerC, peerB)
	enableHostPTYOnDaemon(t, sockB)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	sessionID := "pty-owner-bound-01"
	s1, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:      proto.StreamPeerPTY,
		Cols:      80,
		Rows:      24,
		Term:      "xterm-256color",
		SessionID: sessionID,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream A: %v", err)
	}

	// Peer C (same account, different Ed25519 key) may now multi-attach concurrently as observer
	// without hijacking peer A's controller write-lock or terminating the session.
	sC, respC, attachCErr := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:      proto.StreamPeerPTY,
		Cols:      80,
		Rows:      24,
		Term:      "xterm-256color",
		SessionID: sessionID,
	})
	if attachCErr != nil {
		t.Fatalf("expected same-account peerC to multi-attach as observer, got err=%v", attachCErr)
	}
	defer sC.Close()
	if respC.Role != proto.PTYRoleObserver {
		t.Fatalf("expected peerC role=%q without takeover, got %q", proto.PTYRoleObserver, respC.Role)
	}
	if err := NewPTYFrameWriter(sC).WriteClose(); err != nil {
		t.Fatalf("observer WriteClose: %v", err)
	}
	time.Sleep(80 * time.Millisecond)
	if peerB.ptyManager.ActiveCount() != 1 {
		t.Fatalf("expected observer PTYFrameClose to be denied, activeCount=%d", peerB.ptyManager.ActiveCount())
	}

	// Explicit PTYFrameClose from owner A MUST terminate and remove the remote session!
	fw := NewPTYFrameWriter(s1)
	if err := fw.WriteClose(); err != nil {
		t.Fatalf("WriteClose: %v", err)
	}
	_ = s1.Close()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if peerB.ptyManager.ActiveCount() == 0 {
			return
		}
		time.Sleep(30 * time.Millisecond)
	}
	t.Fatalf("expected explicit PTYFrameClose to remove remote session, activeCount=%d", peerB.ptyManager.ActiveCount())
}

type lockedBufferWriter struct {
	mu  *sync.Mutex
	buf *bytes.Buffer
}

func (w *lockedBufferWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.buf.Write(p)
}

func waitForBufferSubstring(t *testing.T, mu *sync.Mutex, buf *bytes.Buffer, substr string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		mu.Lock()
		ok := strings.Contains(buf.String(), substr)
		mu.Unlock()
		if ok {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	mu.Lock()
	snap := buf.String()
	mu.Unlock()
	t.Fatalf("timed out waiting for %q in output; got %q", substr, snap)
}

type fakePTYHandle struct {
	outR *io.PipeReader
	outW *io.PipeWriter

	mu           sync.Mutex
	written      bytes.Buffer
	resizeCalls  [][2]uint16
	refreshCalls [][2]uint16
	exitCode     int
	waitDone     chan struct{}
	closeOnce    sync.Once
}

func newFakePTYHandle() *fakePTYHandle {
	r, w := io.Pipe()
	return &fakePTYHandle{
		outR:     r,
		outW:     w,
		waitDone: make(chan struct{}),
	}
}

func (f *fakePTYHandle) Read(p []byte) (int, error) {
	return f.outR.Read(p)
}

func (f *fakePTYHandle) Write(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.written.Write(p)
}

func (f *fakePTYHandle) Resize(cols, rows uint16) error {
	f.mu.Lock()
	f.resizeCalls = append(f.resizeCalls, [2]uint16{cols, rows})
	f.mu.Unlock()
	return nil
}

func (f *fakePTYHandle) RefreshSize(cols, rows uint16) error {
	f.mu.Lock()
	f.refreshCalls = append(f.refreshCalls, [2]uint16{cols, rows})
	f.mu.Unlock()
	return nil
}

func (f *fakePTYHandle) Wait() int {
	<-f.waitDone
	return f.exitCode
}

func (f *fakePTYHandle) Terminate() {
	f.finish(0)
}

func (f *fakePTYHandle) Close() error {
	_ = f.outR.Close()
	return nil
}

func (f *fakePTYHandle) finish(code int) {
	f.closeOnce.Do(func() {
		f.exitCode = code
		_ = f.outW.Close()
		close(f.waitDone)
	})
}

type fakeMigratePeerStream struct {
	r          *io.PipeReader
	w          *io.PipeWriter
	cancelOnce sync.Once
	closeOnce  sync.Once
}

func (f *fakeMigratePeerStream) Read(p []byte) (int, error)          { return f.r.Read(p) }
func (f *fakeMigratePeerStream) Write(p []byte) (int, error)         { return f.w.Write(p) }
func (f *fakeMigratePeerStream) SetWriteDeadline(_ time.Time) error  { return nil }
func (f *fakeMigratePeerStream) CancelRead(_ quic.StreamErrorCode) {
	f.cancelOnce.Do(func() {
		_ = f.r.CloseWithError(io.ErrClosedPipe)
	})
}
func (f *fakeMigratePeerStream) Close() error {
	f.closeOnce.Do(func() {
		_ = f.w.Close()
		_ = f.r.Close()
	})
	return nil
}

func newTestManagedSession(ringCap int, fake *fakePTYHandle) *managedPTYSession {
	mgr := newPTYSessionManager()
	mgr.ringCap = ringCap
	sess := &managedPTYSession{
		id:           "test-session",
		manager:      mgr,
		pty:          fake,
		ringCap:      ringCap,
		ring:         make([]byte, ringCap),
		changed:      make(chan struct{}),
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
	fake := newFakePTYHandle()
	// Deliberately tiny 4 KB ring vs ~80 KB burst + intentionally slow attached reader.
	sess := newTestManagedSession(4096, fake)
	defer sess.terminate()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	clientConn, serverConn := net.Pipe()
	defer clientConn.Close()

	attachDone := make(chan struct{})
	go func() {
		defer close(attachDone)
		sess.attach(ctx, serverConn, proto.StreamOpenRequest{
			Kind:      proto.StreamPeerPTY,
			Cols:      100,
			Rows:      30,
			SessionID: sess.id,
		}, proto.LinkDirect, false)
	}()

	br := bufio.NewReader(clientConn)
	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("ReadJSONLine openResp: err=%v resp=%+v", err, openResp)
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
			if _, err := fake.outW.Write([]byte(frame)); err != nil {
				writeDone <- err
				return
			}
		}
		writeDone <- nil
	}()

	// Intentionally read slowly to trigger heavy backpressure on readPTYLoop.
	var got bytes.Buffer
	for got.Len() < frameCount*len("\x1b[?2026h\x1b[?25l╭─ AI 思考中 frame "+strings.Repeat("你", 12)+" ─╮\r\n\x1b[?25h\x1b[?2026l") {
		ft, payload, err := ReadPTYFrame(br)
		if err != nil {
			t.Fatalf("ReadPTYFrame: %v (got=%d bytes)", err, got.Len())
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
		sess.attach(ctx, serverConn2, proto.StreamOpenRequest{
			Kind:         proto.StreamPeerPTY,
			Cols:         100,
			Rows:         30,
			SessionID:    sess.id,
			ResumeOffset: uint64(got.Len()),
		}, proto.LinkDirect, true)
	}()

	br2 := bufio.NewReader(clientConn2)
	var openResp2 proto.StreamOpenResponse
	if err := ReadJSONLine(br2, maxControlHeaderBytes, &openResp2); err != nil || !openResp2.OK || !openResp2.Resumed {
		t.Fatalf("reattach openResp2: err=%v resp=%+v", err, openResp2)
	}
	if openResp2.CurrentOffset != uint64(got.Len()) {
		t.Fatalf("expected CurrentOffset=%d, got %d", got.Len(), openResp2.CurrentOffset)
	}

	// Emit fresh post-reattach marker and finish shell: client must receive ONLY the new marker.
	go func() {
		_, _ = fake.outW.Write([]byte("POST_REATTACH_EXACT"))
		fake.finish(0)
	}()

	var post bytes.Buffer
	for {
		ft, payload, err := ReadPTYFrame(br2)
		if err != nil {
			t.Fatalf("ReadPTYFrame #2: %v", err)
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
	fake := newFakePTYHandle()
	// 96-byte ring capacity so detached writes reliably overflow mid-UTF-8 rune.
	sess := newTestManagedSession(96, fake)
	defer sess.terminate()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Initial attach at 100x30.
	c1, s1 := net.Pipe()
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		sess.attach(ctx, s1, proto.StreamOpenRequest{
			Kind:      proto.StreamPeerPTY,
			Cols:      100,
			Rows:      30,
			SessionID: sess.id,
		}, proto.LinkDirect, false)
	}()
	br1 := bufio.NewReader(c1)
	var resp1 proto.StreamOpenResponse
	if err := ReadJSONLine(br1, maxControlHeaderBytes, &resp1); err != nil || !resp1.OK {
		t.Fatalf("initial attach failed: err=%v resp=%+v", err, resp1)
	}
	go func() {
		_, _ = fake.outW.Write([]byte("INIT"))
	}()
	ft, payload, err := ReadPTYFrame(br1)
	if err != nil || ft != proto.PTYFrameData || string(payload) != "INIT" {
		t.Fatalf("unexpected initial frame: ft=%d payload=%q err=%v", ft, string(payload), err)
	}
	received := uint64(len(payload))
	_ = c1.Close()
	<-done1

	// 2. While detached, overflow the 96-byte ring with 1 byte + repeating 3-byte UTF-8 runes ("你" = 3 bytes)
	// so rawBase lands on a UTF-8 continuation byte (0xBD or 0xA0)!
	overflowPayload := "X" + strings.Repeat("你", 80) // 1 + 240 = 241 bytes; total = 245; rawBase = 149 -> (149-5)%3 = 0? Let's force offset mod 3 != 0:
	// "INIT" (4) + "X" (1) = 5; 5 + 240 = 245; rawBase = 245 - 96 = 149; (149-5) = 144 % 3 == 0.
	// Use "XY" (2 bytes): 4 + 2 = 6; 6 + 240 = 246; rawBase = 246 - 96 = 150 (144%3==0).
	// Wait: ringLen=96 is divisible by 3, so totalBytes - 96 has same mod 3 as totalBytes!
	// End with 1 extra ASCII byte after runes -> totalBytes = 4 + 240 + 1 = 245, rawBase = 149,
	// where index 4..243 are "你" (starts at 4,7,10,...,148,151) -> byte 149 is continuation byte 0xBD!
	overflowPayload = strings.Repeat("你", 80) + "Z"
	if _, err := fake.outW.Write([]byte(overflowPayload)); err != nil {
		t.Fatalf("detached write: %v", err)
	}
	wantTotal := received + uint64(len(overflowPayload))
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		sess.mu.Lock()
		cur := sess.totalBytes
		sess.mu.Unlock()
		if cur >= wantTotal {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}

	// 3. Reattach with UNCHANGED (100, 30) and stale ResumeOffset (= 4 < rawBase = 149).
	c2, s2 := net.Pipe()
	defer c2.Close()
	done2 := make(chan struct{})
	go func() {
		defer close(done2)
		sess.attach(ctx, s2, proto.StreamOpenRequest{
			Kind:         proto.StreamPeerPTY,
			Cols:         100,
			Rows:         30,
			SessionID:    sess.id,
			ResumeOffset: received,
		}, proto.LinkDirect, true)
	}()

	br2 := bufio.NewReader(c2)
	var resp2 proto.StreamOpenResponse
	if err := ReadJSONLine(br2, maxControlHeaderBytes, &resp2); err != nil || !resp2.OK || !resp2.Resumed {
		t.Fatalf("reattach failed: err=%v resp=%+v", err, resp2)
	}
	rawBase := wantTotal - 96
	if resp2.BaseOffset <= rawBase {
		t.Fatalf("expected aligned BaseOffset > rawBase (%d), got %d", rawBase, resp2.BaseOffset)
	}

	fake.finish(0)
	var replayed bytes.Buffer
	for {
		ft, payload, err := ReadPTYFrame(br2)
		if err != nil {
			t.Fatalf("ReadPTYFrame replay: %v", err)
		}
		if ft == proto.PTYFrameData {
			replayed.Write(payload)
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
	fake.mu.Lock()
	refreshes := append([][2]uint16(nil), fake.refreshCalls...)
	fake.mu.Unlock()
	if len(refreshes) != 1 || refreshes[0] != [2]uint16{100, 30} {
		t.Fatalf("expected exactly one RefreshSize(100, 30) on reattach, got %+v", refreshes)
	}
}

func TestBridgeRelayPTYHotMigrationPreservesInFlightStdin(t *testing.T) {
	uClient, uServer := net.Pipe()
	defer uClient.Close()

	// Peer QUIC stream split into server->client (peerOut) and client->server (peerIn).
	peerOutR, peerOutW := io.Pipe()
	peerInR, peerInW := io.Pipe()
	defer peerOutW.Close()
	defer peerInR.Close()

	qstream := &fakeMigratePeerStream{r: peerOutR, w: peerInW}
	upgradeCh := make(chan struct{})

	bridgeDone := make(chan struct{})
	go func() {
		defer close(bridgeDone)
		bridgeRelayPTYStreamWithHotMigration(uServer, qstream, upgradeCh)
	}()

	// Collect all frames forwarded to the remote peer stream (client -> peer).
	var forwardedMu sync.Mutex
	var forwardedData bytes.Buffer
	peerInDone := make(chan struct{})
	go func() {
		defer close(peerInDone)
		for {
			ft, payload, err := ReadPTYFrame(peerInR)
			if err != nil {
				return
			}
			if ft == proto.PTYFrameData {
				forwardedMu.Lock()
				forwardedData.Write(payload)
				forwardedMu.Unlock()
			}
		}
	}()

	// Send an initial frame from peer -> client so the bridge is actively running.
	peerOutFW := NewPTYFrameWriter(peerOutW)
	if err := peerOutFW.WriteData([]byte("PROMPT$ ")); err != nil {
		t.Fatalf("peer write: %v", err)
	}
	ft, payload, err := ReadPTYFrame(uClient)
	if err != nil || ft != proto.PTYFrameData || string(payload) != "PROMPT$ " {
		t.Fatalf("initial client read failed: ft=%d payload=%q err=%v", ft, string(payload), err)
	}

	// Trigger hot-migration AND immediately send an in-flight keystroke from the CLI client
	// before the CLI has processed PTYFrameMigrate and closed uClient!
	clientFW := NewPTYFrameWriter(uClient)
	close(upgradeCh)

	// Wait for PTYFrameMigrate from the bridge, while concurrently writing in-flight stdin.
	stdinErrCh := make(chan error, 1)
	go func() {
		stdinErrCh <- clientFW.WriteData([]byte("echo KEEP_INFLIGHT\n"))
	}()

	gotMigrate := false
	for {
		ft, _, rerr := ReadPTYFrame(uClient)
		if rerr != nil {
			t.Fatalf("expected PTYFrameMigrate before close, got err=%v", rerr)
		}
		if ft == proto.PTYFrameMigrate {
			gotMigrate = true
			break
		}
	}
	if !gotMigrate {
		t.Fatal("did not receive PTYFrameMigrate")
	}

	if serr := <-stdinErrCh; serr != nil {
		t.Fatalf("client in-flight WriteData failed: %v", serr)
	}
	// Close client side just like RunAttachPTYWithSession does after seeing PTYFrameMigrate.
	_ = uClient.Close()

	select {
	case <-bridgeDone:
	case <-time.After(3 * time.Second):
		t.Fatal("bridgeRelayPTYStreamWithHotMigration did not finish promptly")
	}
	<-peerInDone

	forwardedMu.Lock()
	gotForwarded := forwardedData.String()
	forwardedMu.Unlock()
	if gotForwarded != "echo KEEP_INFLIGHT\n" {
		t.Fatalf("expected in-flight stdin preserved across hot migration, got %q", gotForwarded)
	}
}
