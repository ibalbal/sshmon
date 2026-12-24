package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestResumablePeerPTYReplaysMissedOutputAndSurvivesQUICDrop(t *testing.T) {
	tmp := testkit.ShortSocketTempDir(t)
	sockA := filepath.Join(tmp, "sock-a", "control.sock")
	sockB := filepath.Join(tmp, "sock-b", "control.sock")

	peerA, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: sockA})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: sockB})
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
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		ClientInstanceID: "peer-a",
		AttachMode:       proto.PTYAttachCreate,
		Cols:             100,
		Rows:             30,
		Term:             "xterm-256color",
		SessionID:        sessionID,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream #1: %v", err)
	}
	if resp1.Resumed {
		t.Fatalf("expected initial stream Resumed=false, got true")
	}

	fw1 := frame.NewWriter(s1)
	// Verify application-level PTYFramePing -> PTYFramePong roundtrip
	if err := fw1.WritePing(); err != nil {
		t.Fatalf("WritePing: %v", err)
	}
	// Run a command whose executed output differs from its typed input (so PTY echo cannot prematurely match),
	// then emit a second marker while the stream is detached!
	if err := fw1.WriteData([]byte(testkit.BeforeDetachCmd())); err != nil {
		t.Fatalf("WriteData: %v", err)
	}

	var received1 bytes.Buffer
	gotPong := false
	for !strings.Contains(received1.String(), "BEFORE_OK_DROP") || !gotPong {
		ft, payload, err := frame.Read(s1)
		if err != nil {
			t.Fatalf("frame.Read #1: %v (received=%q)", err, received1.String())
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

	// Reattach using the exact received byte offset and controller lease!
	offset := uint64(received1.Len())
	s2, resp2, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		ClientInstanceID: "peer-a",
		AttachMode:       proto.PTYAttachAttach,
		ControlLease:     resp1.ControlLease,
		Cols:             120,
		Rows:             40,
		Term:             "xterm-256color",
		SessionID:        sessionID,
		ResumeOffset:     offset,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream #2 (resume): %v", err)
	}
	defer s2.Close()
	if !resp2.Resumed {
		t.Fatalf("expected reattached stream Resumed=true, got false")
	}

	fw2 := frame.NewWriter(s2)
	if err := fw2.WriteData([]byte(testkit.AfterResumeCmd())); err != nil {
		t.Fatalf("WriteData #2: %v", err)
	}

	var received2 bytes.Buffer
	gotExit := false
	exitCode := -1
	for {
		ft, payload, err := frame.Read(s2)
		if err != nil {
			t.Fatalf("frame.Read #2: %v (replayed=%q)", err, received2.String())
		}
		if ft == proto.PTYFrameData {
			received2.Write(payload)
		} else if ft == proto.PTYFrameExit {
			var ep frame.ExitPayload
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

func TestConnPeerPTYRecoversFromQUICDrop(t *testing.T) {
	peerA, peerB, _, sockB := newTestPeerPair(t, time.Second)
	connectSameAccountPair(t, peerA, peerB)
	enableHostPTYOnDaemon(t, sockB)

	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	peerID := peerB.SelfNodeID()
	stream := openNetdPeerPTY(t, ctx, peerA, peerID)
	if got := nextConnPeerPTYRoute(t, stream, peerID); got.Kind != proto.RouteLAN {
		t.Fatalf("initial PTY route = %+v, want LAN", got)
	}
	fw := frame.NewWriter(stream)
	if err := fw.WriteData([]byte(testkit.StepOneCmd())); err != nil {
		t.Fatalf("write PTY input before disconnect: %v", err)
	}
	waitConnPeerPTYOutput(t, stream, "STEP_OK_ONE")

	peerA.connMu.Lock()
	dropped := peerA.activeConns[peerID]
	delete(peerA.activeConns, peerID)
	peerA.connMu.Unlock()
	if dropped == nil {
		t.Fatal("no active QUIC connection to drop")
	}
	dropped.closeGracefully()
	testkit.WaitForCondition(t, 10*time.Second, "replacement QUIC connection", func() bool {
		peerA.connMu.Lock()
		defer peerA.connMu.Unlock()
		active := peerA.activeConns[peerID]
		return active != dropped && isPeerConnLive(active)
	})

	if err := fw.WriteData([]byte(testkit.StepTwoExitCmd(5))); err != nil {
		t.Fatalf("write PTY input after reconnect: %v", err)
	}
	waitConnPeerPTYOutput(t, stream, "STEP_AFTER_DROP_TWO")
	assertConnPeerPTYExit(t, stream, 5)
}

func TestResumablePeerPTYRejectsOtherPeerIdentityAndExplicitCloseTerminates(t *testing.T) {
	tmp := testkit.ShortSocketTempDir(t)
	sockA := filepath.Join(tmp, "sock-a", "control.sock")
	sockB := filepath.Join(tmp, "sock-b", "control.sock")
	sockC := filepath.Join(tmp, "sock-c", "control.sock")

	peerA, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "a"), ControlSocket: sockA})
	if err != nil {
		t.Fatalf("NewDaemon A: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start A: %v", err)
	}

	peerB, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "b"), ControlSocket: sockB})
	if err != nil {
		t.Fatalf("NewDaemon B: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start B: %v", err)
	}

	peerC, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(tmp, "c"), ControlSocket: sockC})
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
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		ClientInstanceID: "peer-a",
		AttachMode:       proto.PTYAttachCreate,
		Cols:             80,
		Rows:             24,
		Term:             "xterm-256color",
		SessionID:        sessionID,
	})
	if err != nil {
		t.Fatalf("OpenPeerStream A: %v", err)
	}

	// Peer C (same account, different Ed25519 key) may now multi-attach concurrently as observer
	// without hijacking peer A's controller write-lock or terminating the session.
	sC, respC, attachCErr := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion,
		ClientInstanceID: "peer-c",
		AttachMode:       proto.PTYAttachAttach,
		Cols:             80,
		Rows:             24,
		Term:             "xterm-256color",
		SessionID:        sessionID,
	})
	if attachCErr != nil {
		t.Fatalf("expected same-account peerC to multi-attach as observer, got err=%v", attachCErr)
	}
	defer sC.Close()
	if respC.Role != proto.PTYRoleObserver {
		t.Fatalf("expected peerC role=%q without takeover, got %q", proto.PTYRoleObserver, respC.Role)
	}
	if err := frame.NewWriter(sC).WriteCloseRequest("req-obs-c"); err != nil {
		t.Fatalf("observer WriteCloseRequest: %v", err)
	}
	for {
		ft, payload, rerr := frame.Read(sC)
		if rerr != nil {
			t.Fatalf("read observer closeDenied: %v", rerr)
		}
		if ft != proto.PTYFrameControl {
			continue
		}
		var cd proto.PTYCloseDeniedPayload
		if json.Unmarshal(payload, &cd) == nil && cd.Type == proto.PTYControlCloseDenied {
			if cd.RequestID != "req-obs-c" {
				t.Fatalf("observer closeDenied = %+v, want req-obs-c", cd)
			}
			break
		}
	}
	if peerB.ptyManager.ActiveCount() != 1 {
		t.Fatalf("expected observer PTYFrameClose to be denied, activeCount=%d", peerB.ptyManager.ActiveCount())
	}

	// Explicit PTYFrameClose from owner A MUST send PTYFrameExit and remove the remote session!
	fw := frame.NewWriter(s1)
	if err := fw.WriteCloseRequest("req-ctrl-a"); err != nil {
		t.Fatalf("WriteCloseRequest: %v", err)
	}
	for {
		ft, _, rerr := frame.Read(s1)
		if rerr != nil {
			t.Fatalf("expected PTYFrameExit on s1 before close, got err=%v", rerr)
		}
		if ft == proto.PTYFrameExit {
			break
		}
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

func openNetdPeerPTY(t *testing.T, ctx context.Context, daemon *Daemon, peerID string) io.ReadWriteCloser {
	t.Helper()
	server := httptest.NewServer(daemon.ControlHandler())
	t.Cleanup(server.Close)
	stream := openConnIntegrationStream(t, ctx, server, conn.TicketRequest{
		Target: conn.ConnectionTarget{PeerNodeID: peerID, PeerService: proto.PeerServicePeer},
		Kind:   conn.StreamKindPTY,
		PTY:    &conn.PTYTicketOptions{Cols: 100, Rows: 30, Term: "xterm-256color"},
	})
	stop := context.AfterFunc(ctx, func() { _ = stream.Close() })
	t.Cleanup(func() {
		stop()
		_ = stream.Close()
	})
	return stream
}

func nextConnPeerPTYRoute(t *testing.T, stream io.Reader, peerID string) proto.RouteInfo {
	t.Helper()
	for {
		kind, payload, err := frame.Read(stream)
		if err != nil || kind == proto.PTYFrameExit {
			t.Fatalf("PTY stream ended before route update: frame=%d payload=%q err=%v", kind, payload, err)
		}
		if kind != proto.PTYFrameControl {
			continue
		}
		var msg conn.PTYRouteControlMessage
		if err := json.Unmarshal(payload, &msg); err != nil {
			t.Fatalf("invalid PTY control frame %q: %v", payload, err)
		}
		if msg.Type == conn.PTYControlTypeRoute {
			route := msg.Route
			if route.PeerService != proto.PeerServicePeer || route.Engine != proto.EngineNetd ||
				len(route.Via) == 0 || route.Via[len(route.Via)-1] != peerID {
				t.Fatalf("unexpected PTY route: %+v", route)
			}
			return route
		}
	}
}

func waitConnPeerPTYOutput(t *testing.T, stream io.Reader, marker string) {
	t.Helper()
	var output bytes.Buffer
	for {
		kind, payload, err := frame.Read(stream)
		if err != nil || kind == proto.PTYFrameExit {
			t.Fatalf("PTY stream ended before %q: output=%q frame=%d err=%v", marker, output.String(), kind, err)
		}
		if kind == proto.PTYFrameData {
			output.Write(payload)
			if strings.Contains(output.String(), marker) {
				return
			}
		}
	}
}

func assertConnPeerPTYExit(t *testing.T, stream io.Reader, want int) {
	t.Helper()
	for {
		kind, payload, err := frame.Read(stream)
		if err != nil {
			t.Fatalf("read PTY exit frame: %v", err)
		}
		if kind == proto.PTYFrameExit {
			var exit frame.ExitPayload
			if err := json.Unmarshal(payload, &exit); err != nil || exit.ExitCode != want {
				t.Fatalf("PTY exit = %q (%v), want status %d", payload, err, want)
			}
			return
		}
	}
}
