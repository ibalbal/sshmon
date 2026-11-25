package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/creack/pty"
	"sshmon/mesh/proto"
)

func shortSocketTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "sm-pty-*")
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

	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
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
	// then emit a second marker from a background subshell while the stream is detached!
	if err := fw1.WriteData([]byte("printf 'BEFORE_%s_DROP\\n' 'OK'; (sleep 0.35; printf 'WHILE_%s_DETACHED\\n' 'OK') &\n")); err != nil {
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
	if err := fw2.WriteData([]byte("wait; printf 'AFTER_%s_RESUME\\n' 'OK' && exit 0\n")); err != nil {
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

	ptyMaster, ptySlave, err := pty.Open()
	if err != nil {
		t.Fatalf("pty.Open: %v", err)
	}
	defer ptyMaster.Close()
	defer ptySlave.Close()
	_ = pty.Setsize(ptyMaster, &pty.Winsize{Cols: 100, Rows: 30})

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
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

	_, _ = ptyMaster.Write([]byte("printf 'STEP_%s_ONE\\n' 'OK'\n"))
	waitForBufferSubstring(t, &outMu, &outBuf, "STEP_OK_ONE", 5*time.Second)

	// Simulate an abrupt underlying QUIC connection drop on peerA (like Wi-Fi switch or NAT timeout)!
	peerA.connMu.Lock()
	if entry := peerA.activeConns[peerB.SelfNodeID()]; entry != nil {
		delete(peerA.activeConns, peerB.SelfNodeID())
		entry.closeGracefully()
	}
	peerA.connMu.Unlock()

	// Wait briefly for transparent reattach and issue a second command on the SAME shell!
	time.Sleep(900 * time.Millisecond)
	_, _ = ptyMaster.Write([]byte("printf 'STEP_%s_TWO\\n' 'AFTER_DROP' && exit 5\n"))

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

	// Peer C (same account, different Ed25519 key) MUST NOT hijack peer A's persistent PTY session!
	_, _, hijackErr := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:      proto.StreamPeerPTY,
		Cols:      80,
		Rows:      24,
		Term:      "xterm-256color",
		SessionID: sessionID,
	})
	if hijackErr == nil || !strings.Contains(strings.ToLower(hijackErr.Error()), "different peer identity") {
		t.Fatalf("expected hijack attempt from peerC to be rejected, got err=%v", hijackErr)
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
