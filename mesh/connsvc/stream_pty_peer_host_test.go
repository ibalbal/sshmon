package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type peerTestGenHandle struct {
	chunks    chan []byte
	done      chan struct{}
	closeOnce sync.Once

	mu        sync.Mutex
	activeGen uint64
	written   map[uint64]*bytes.Buffer
}

func newPeerTestGenHandle() *peerTestGenHandle {
	return &peerTestGenHandle{
		chunks:    make(chan []byte, 4),
		done:      make(chan struct{}),
		activeGen: 1,
		written:   make(map[uint64]*bytes.Buffer),
	}
}

func (h *peerTestGenHandle) setActiveGen(gen uint64) {
	h.mu.Lock()
	h.activeGen = gen
	h.mu.Unlock()
}

func (h *peerTestGenHandle) writtenFor(gen uint64) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	if b := h.written[gen]; b != nil {
		return b.String()
	}
	return ""
}

func (h *peerTestGenHandle) pushOutput(s string) {
	select {
	case h.chunks <- []byte(s):
	case <-h.done:
	}
}

func (h *peerTestGenHandle) ReadGeneration(p []byte) (int, uint64, error) {
	select {
	case <-h.done:
		return 0, 0, io.EOF
	case b := <-h.chunks:
		h.mu.Lock()
		gen := h.activeGen
		h.mu.Unlock()
		return copy(p, b), gen, nil
	}
}

func (h *peerTestGenHandle) Read(p []byte) (int, error) {
	n, _, err := h.ReadGeneration(p)
	return n, err
}

func (h *peerTestGenHandle) Write(p []byte) (int, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.writeLocked(h.activeGen, p)
}

func (h *peerTestGenHandle) WriteGeneration(p []byte, gen uint64) (int, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.activeGen != gen {
		return 0, io.ErrClosedPipe
	}
	return h.writeLocked(gen, p)
}

func (h *peerTestGenHandle) writeLocked(gen uint64, p []byte) (int, error) {
	b := h.written[gen]
	if b == nil {
		b = new(bytes.Buffer)
		h.written[gen] = b
	}
	return b.Write(p)
}

func (*peerTestGenHandle) Resize(uint16, uint16) error      { return nil }
func (*peerTestGenHandle) RefreshSize(uint16, uint16) error { return nil }
func (h *peerTestGenHandle) Wait() int                      { <-h.done; return 0 }
func (h *peerTestGenHandle) Terminate()                     { h.closeOnce.Do(func() { close(h.done) }) }
func (h *peerTestGenHandle) Close() error                   { h.Terminate(); return nil }

func attachRealHostPeerLeg(
	t *testing.T,
	sess *ptyhost.Session,
	caller ptyhost.Caller,
	req proto.StreamOpenRequest,
	resumed bool,
	route proto.RouteKind,
) (io.ReadWriteCloser, proto.StreamOpenResponse, context.CancelFunc, <-chan struct{}, error) {
	t.Helper()
	cli, srv := peerPTYPipe(t)
	legCtx, cancelLeg := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		sess.AttachWithCaller(legCtx, srv, caller, req, route, resumed)
	}()
	t.Cleanup(func() {
		cancelLeg()
		_ = cli.Close()
		_ = srv.Close()
		waitPeerMigrationSignal(t, done, "real host attach goroutine cleanup")
	})
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(bufio.NewReader(cli), frame.MaxHeaderLine, &resp); err != nil {
		cancelLeg()
		_ = cli.Close()
		return nil, proto.StreamOpenResponse{}, cancelLeg, done, err
	}
	if !resp.OK {
		cancelLeg()
		_ = cli.Close()
		return nil, resp, cancelLeg, done, sessionNotFound()
	}
	return cli, resp, cancelLeg, done, nil
}

// End-to-end B1 test wiring connsvc's peerPTYBridge directly to a real ptyhost.Session across G1 -> G2.
func TestPeerPTYRealHostG1ToG2MigrationBlocksStaleInputUntilAck(t *testing.T) {
	handle := newPeerTestGenHandle()
	host := ptyhost.NewHost(ptyhost.WithRingCapacity(4096), ptyhost.WithStarter(func(uint16, uint16, ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return handle, nil
	}))
	t.Cleanup(func() {
		handle.Terminate()
		host.CloseAll()
	})
	peerCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-b1", NodeID: "iphone", DeviceName: "iPhone"}

	allowLeg2 := make(chan struct{})
	allowLeg2Once := sync.OnceFunc(func() { close(allowLeg2) })
	t.Cleanup(allowLeg2Once)
	var mu sync.Mutex
	var sess *ptyhost.Session
	var leg1Cancel context.CancelFunc
	var leg1Done <-chan struct{}
	opens := make(chan proto.StreamOpenRequest, 3)

	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			select {
			case opens <- req:
			case <-ctx.Done():
				return nil, proto.StreamOpenResponse{}, ctx.Err()
			}
			mu.Lock()
			isFirst := leg1Cancel == nil
			curSess := sess
			mu.Unlock()
			if isFirst {
				created, _, err := host.GetOrCreate(req.SessionID, peerCaller, ptyhost.CreateOptions{Cols: 80, Rows: 24})
				if err != nil {
					return nil, proto.StreamOpenResponse{}, err
				}
				mu.Lock()
				sess = created
				curSess = created
				mu.Unlock()
			} else {
				select {
				case <-allowLeg2:
				case <-ctx.Done():
					return nil, proto.StreamOpenResponse{}, ctx.Err()
				}
			}
			connStream, resp, cancelLeg, done, err := attachRealHostPeerLeg(t, curSess, peerCaller, req, !isFirst, proto.RouteMeshDirect)
			if err != nil {
				return nil, resp, err
			}
			if isFirst {
				mu.Lock()
				leg1Cancel = cancelLeg
				leg1Done = done
				mu.Unlock()
			}
			return connStream, resp, nil
		},
	})
	waitingLeg := make(chan struct{})
	var waitingOnce sync.Once
	var waitAckedGen uint64
	var waitOpened bool
	s.onPeerInputWaitingLeg = func(ackedGen uint64, opened bool) {
		waitingOnce.Do(func() {
			waitAckedGen = ackedGen
			waitOpened = opened
			close(waitingLeg)
		})
	}

	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if start.ShellGeneration != 1 || start.Control.Role != proto.PTYRoleController || start.Control.ControlLease == "" {
		t.Fatalf("initial start = %+v", start)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	_ = nextPeerOpen(t, opens)
	checkPTYOutputSize(t, wire, 80, 24, 0)

	// G1 write succeeds on real host.
	wireFW := frame.NewWriter(wire)
	if err := wireFW.WriteData([]byte("g1-ok")); err != nil {
		t.Fatal(err)
	}
	if err := wireFW.WritePing(); err != nil {
		t.Fatal(err)
	}
	_ = readStreamFrame(t, wire, proto.PTYFramePong)
	if got := handle.writtenFor(1); got != "g1-ok" {
		t.Fatalf("G1 written = %q, want g1-ok", got)
	}

	// Drop leg 1 on the host side so prevLeg is completely removed and bridge observes EOF.
	mu.Lock()
	cancel1 := leg1Cancel
	done1 := leg1Done
	mu.Unlock()
	cancel1()
	waitPeerMigrationSignal(t, done1, "leg 1 host removal")

	// Wait until bridge initiates leg 2 open (blocked on allowLeg2), then send stale G1 input,
	// wait deterministically until bridge sendData has completed snapshotInputGen() AND entered
	// acquireLeg(), and ONLY THEN replace the shell to G2 and release leg 2.
	req2 := nextPeerOpen(t, opens)
	if req2.AckedShellGeneration != 1 || req2.AttachMode != proto.PTYAttachAttach || req2.ControlLease != start.Control.ControlLease {
		t.Fatalf("leg 2 open req = %+v, want ackedShellGeneration=1 attachMode=attach lease=%q", req2, start.Control.ControlLease)
	}
	const stale = "stale-during-g1-to-g2"
	if err := wireFW.WriteData([]byte(stale)); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, waitingLeg, "bridge sendData snapshotted G1 and blocked in acquireLeg")
	if waitAckedGen != 1 || !waitOpened {
		t.Fatalf("bridge wait snapshot = (ackedGen=%d opened=%v), want (1, true)", waitAckedGen, waitOpened)
	}
	route := proto.RouteInfo{Kind: proto.RouteMeshDirect, Engine: proto.EngineNetd, ObservedAt: time.Now().UTC()}
	if gen, err := sess.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	handle.setActiveGen(2)
	allowLeg2Once()

	boundary := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if boundary.ShellGeneration != 2 || boundary.Control.Role != proto.PTYRoleController {
		t.Fatalf("replayBoundary = %+v", boundary)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	// Leg 2 emits initial outputSize(80x24 at 0) while bridge sendData emits
	// inputDropped; read both before acking G2 so neither is left on the wire.
	sawDrop, sawSize := false, false
	for !sawDrop || !sawSize {
		raw := readStreamFrame(t, wire, proto.PTYFrameControl)
		switch controlType(raw) {
		case proto.PTYControlOutputSize:
			size := decodeHTTPContract[conn.PTYOutputSizeControlMessage](t, raw)
			if size.Cols != 80 || size.Rows != 24 || size.AtOffset != 0 {
				t.Fatalf("leg2 outputSize = %+v", size)
			}
			sawSize = true
		case proto.PTYControlInputDropped:
			drop := decodeHTTPContract[proto.PTYControlPayload](t, raw)
			if drop.Bytes != len(stale) {
				t.Fatalf("expected inputDropped(%d), got %+v", len(stale), drop)
			}
			sawDrop = true
		default:
			t.Fatalf("unexpected control on leg2: %s", raw)
		}
	}
	if got := handle.writtenFor(2); got != "" {
		t.Fatalf("stale G1 input leaked to real host G2: %q", got)
	}

	// Ack G2, write to G2, and verify close terminates real host session cleanly.
	if err := wireFW.WriteControlJSON(conn.PTYAckShellGenerationControlMessage{
		Type: conn.PTYControlTypeAckShellGeneration, ShellGeneration: 2,
	}); err != nil {
		t.Fatal(err)
	}
	if err := wireFW.WriteData([]byte("real-g2-ok")); err != nil {
		t.Fatal(err)
	}
	if err := wireFW.WritePing(); err != nil {
		t.Fatal(err)
	}
	_ = readStreamFrame(t, wire, proto.PTYFramePong)
	if got := handle.writtenFor(2); got != "real-g2-ok" {
		t.Fatalf("G2 written = %q, want real-g2-ok", got)
	}
	if err := wireFW.WriteCloseRequest("req-real-b1-close"); err != nil {
		t.Fatal(err)
	}
	readStreamFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
	if host.ActiveCount() != 0 {
		t.Fatalf("expected real host session terminated on controller close, active=%d", host.ActiveCount())
	}
}

// End-to-end B6.1 test: controller leaves AND old observer leg is completely removed on real host;
// peer bridge reattaches with explicit observe intent and NEVER auto-becomes controller (both for
// an initial observer and a controller demoted via presence_update).
func TestPeerPTYRealHostObserverPreservedAfterControllerLeavesAndLegRemoved(t *testing.T) {
	for _, tc := range []struct {
		name           string
		startAsControl bool
	}{
		{"initial_observer", false},
		{"demoted_via_presence_update", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			handle := newPeerTestGenHandle()
			host := ptyhost.NewHost(ptyhost.WithRingCapacity(4096), ptyhost.WithStarter(func(uint16, uint16, ptyhost.LaunchSpec) (ptyhost.Handle, error) {
				return handle, nil
			}))
			t.Cleanup(func() {
				handle.Terminate()
				host.CloseAll()
			})
			ctrlCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-b6", NodeID: "mac", DeviceName: "Mac"}
			obsCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-b6", NodeID: "iphone", DeviceName: "iPhone"}
			sessID := "peer-b6-" + tc.name
			var sess *ptyhost.Session
			var ctrlConn io.ReadWriteCloser
			var ctrlDone <-chan struct{}
			if !tc.startAsControl {
				var err error
				sess, _, err = host.GetOrCreate(sessID, ctrlCaller, ptyhost.CreateOptions{Cols: 120, Rows: 40})
				if err != nil {
					t.Fatal(err)
				}
				var ctrlResp proto.StreamOpenResponse
				ctrlConn, ctrlResp, _, ctrlDone, err = attachRealHostPeerLeg(t, sess, ctrlCaller, proto.StreamOpenRequest{
					Kind: proto.StreamPeerPTY, SessionID: sessID, ClientInstanceID: "ctrl-inst", AttachMode: proto.PTYAttachCreate,
				}, false, proto.RouteLocal)
				if err != nil || ctrlResp.Role != proto.PTYRoleController {
					t.Fatalf("ctrl attach = %+v err=%v", ctrlResp, err)
				}
			}

			allowLeg2 := make(chan struct{})
			allowLeg2Once := sync.OnceFunc(func() { close(allowLeg2) })
			t.Cleanup(allowLeg2Once)
			var mu sync.Mutex
			var leg1Cancel context.CancelFunc
			var leg1Done <-chan struct{}
			opens := make(chan proto.StreamOpenRequest, 3)

			s := newPeerPTYService(t, Hooks{
				OpenPeerStream: func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
					select {
					case opens <- req:
					case <-ctx.Done():
						return nil, proto.StreamOpenResponse{}, ctx.Err()
					}
					mu.Lock()
					isFirst := leg1Cancel == nil
					curSess := sess
					mu.Unlock()
					if isFirst && tc.startAsControl {
						created, _, err := host.GetOrCreate(req.SessionID, obsCaller, ptyhost.CreateOptions{Cols: 120, Rows: 40})
						if err != nil {
							return nil, proto.StreamOpenResponse{}, err
						}
						mu.Lock()
						sess = created
						curSess = created
						mu.Unlock()
					}
					if !isFirst {
						select {
						case <-allowLeg2:
						case <-ctx.Done():
							return nil, proto.StreamOpenResponse{}, ctx.Err()
						}
					}
					resumed := !isFirst || !tc.startAsControl
					connStream, resp, cancelLeg, done, err := attachRealHostPeerLeg(t, curSess, obsCaller, req, resumed, proto.RouteMeshDirect)
					if err != nil {
						return nil, resp, err
					}
					if isFirst {
						mu.Lock()
						leg1Cancel = cancelLeg
						leg1Done = done
						mu.Unlock()
					}
					return connStream, resp, nil
				},
			})

			var ticket conn.TicketResponse
			if tc.startAsControl {
				ticket = issuePeerPTYTicket(t, s)
			} else {
				ticket = requestAuxiliaryTicket(t, s, conn.TicketRequest{
					Kind:   conn.StreamKindPTY,
					Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
					PTY: &conn.PTYTicketOptions{Resume: &conn.PTYResumeOptions{
						PTYSessionID: sessID, ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentObserve,
					}},
				})
			}
			wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
			start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
			checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
			_ = nextPeerOpen(t, opens)

			if tc.startAsControl {
				if start.Control.Role != proto.PTYRoleController || start.Control.ControlLease == "" {
					t.Fatalf("initial start = %+v, want controller with controlLease", start)
				}
				var ctrlResp proto.StreamOpenResponse
				var err error
				ctrlConn, ctrlResp, _, ctrlDone, err = attachRealHostPeerLeg(t, sess, ctrlCaller, proto.StreamOpenRequest{
					Kind: proto.StreamPeerPTY, SessionID: start.PTYSessionID, ClientInstanceID: "ctrl-inst", AttachMode: proto.PTYAttachTakeover,
				}, true, proto.RouteLocal)
				if err != nil || ctrlResp.Role != proto.PTYRoleController {
					t.Fatalf("takeover ctrl attach = %+v err=%v", ctrlResp, err)
				}
				// Demoted bridge observes presence_update with YourRole=observer.
				if pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire); pres.Type != proto.PTYControlPresenceUpdate || pres.YourRole != proto.PTYRoleObserver || pres.ControllerDeviceName != "Mac" {
					t.Fatalf("demotion presence = %+v", pres)
				}
			} else {
				if start.Control.Role != proto.PTYRoleObserver || start.Control.ControllerDeviceName != "Mac" {
					t.Fatalf("initial observer start = %+v", start)
				}
				if pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire); pres.Type != proto.PTYControlPresenceUpdate || pres.YourRole != proto.PTYRoleObserver {
					t.Fatalf("initial presence = %+v", pres)
				}
			}

			// Controller leaves (drain presence_update on leg 1), then old observer leg is completely removed on host.
			if err := frame.NewWriter(ctrlConn).WriteDetach(); err != nil {
				t.Fatal(err)
			}
			waitPeerMigrationSignal(t, ctrlDone, "controller detach")
			if pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire); pres.Type != proto.PTYControlPresenceUpdate || pres.ControllerID != 0 || pres.YourRole != proto.PTYRoleObserver {
				t.Fatalf("controller-left presence = %+v", pres)
			}
			mu.Lock()
			cancel1 := leg1Cancel
			done1 := leg1Done
			mu.Unlock()
			cancel1()
			waitPeerMigrationSignal(t, done1, "old observer leg removal")

			info, ok := sess.SnapshotInfo()
			if !ok || info.ControllerID != 0 || info.AttachmentCount != 0 {
				t.Fatalf("expected empty uncontrolled host session, got ok=%v %+v", ok, info)
			}

			// Reattach MUST send explicit PTYAttachObserve and stay observer even with controllerID==0 and prevLeg==nil.
			req2 := nextPeerOpen(t, opens)
			if req2.AttachMode != proto.PTYAttachObserve || req2.AckedShellGeneration != 1 {
				t.Fatalf("observer reattach req = %+v, want attachMode=observe ackedShellGeneration=1", req2)
			}
			allowLeg2Once()

			boundary := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
			if boundary.Control.Role != proto.PTYRoleObserver || boundary.Control.ControllerDeviceName != "" {
				t.Fatalf("observer reattach replayBoundary = %+v", boundary)
			}
			checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
			if info, ok := sess.SnapshotInfo(); !ok || info.ControllerID != 0 {
				t.Fatalf("observer auto-promoted on host: ok=%v %+v", ok, info)
			}

			// Observer close MUST be denied by host via closeDenied and keep attachment alive.
			if err := frame.NewWriter(wire).WriteCloseRequest("req-real-obs-close"); err != nil {
				t.Fatal(err)
			}
			denied := nextPeerPTYControl[proto.PTYCloseDeniedPayload](t, wire)
			if denied.Type != proto.PTYControlCloseDenied || denied.RequestID != "req-real-obs-close" || denied.Reason == "" {
				t.Fatalf("observer closeDenied = %+v", denied)
			}
			if host.ActiveCount() != 1 {
				t.Fatal("observer close terminated host session")
			}
			handle.pushOutput("obs-alive")
			checkPTYOutputGen(t, wire, 1, 0)
			if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "obs-alive" {
				t.Fatalf("post-denial observer output = %q, want obs-alive", got)
			}
		})
	}
}

func TestPeerPTYCrossLegReattachPublishesSizeChangedWhileDisconnected(t *testing.T) {
	handle := newPeerTestGenHandle()
	host := ptyhost.NewHost(ptyhost.WithRingCapacity(4096), ptyhost.WithStarter(func(uint16, uint16, ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return handle, nil
	}))
	t.Cleanup(func() {
		handle.Terminate()
		host.CloseAll()
	})
	peerCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-size", NodeID: "iphone", DeviceName: "iPhone"}

	allowLeg2 := make(chan struct{})
	allowLeg2Once := sync.OnceFunc(func() { close(allowLeg2) })
	t.Cleanup(allowLeg2Once)
	var mu sync.Mutex
	var sess *ptyhost.Session
	var leg1Cancel context.CancelFunc
	var leg1Done <-chan struct{}
	opens := make(chan proto.StreamOpenRequest, 2)
	attempt := 0
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(ctx context.Context, _ string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			opens <- req
			attempt++
			if attempt == 1 {
				created, _, err := host.GetOrCreate(req.SessionID, peerCaller, ptyhost.CreateOptions{
					Cols: req.Cols, Rows: req.Rows, AttachMode: proto.PTYAttachCreate,
				})
				if err != nil {
					return nil, proto.StreamOpenResponse{}, err
				}
				cli, resp, cancel, done, err := attachRealHostPeerLeg(t, created, peerCaller, req, false, proto.RouteMeshRelay)
				if err != nil {
					return nil, resp, err
				}
				mu.Lock()
				sess = created
				leg1Cancel = cancel
				leg1Done = done
				mu.Unlock()
				return cli, resp, nil
			}
			select {
			case <-allowLeg2:
			case <-ctx.Done():
				return nil, proto.StreamOpenResponse{}, ctx.Err()
			}
			mu.Lock()
			target := sess
			mu.Unlock()
			// Simulate an observer reattach (or silent peer reattach) where the host
			// was resized while the peer leg was down and zero new bytes were emitted.
			req.AttachMode = proto.PTYAttachObserve
			req.ControlLease = ""
			cli, resp, _, _, err := attachRealHostPeerLeg(t, target, peerCaller, req, true, proto.RouteMeshDirect)
			return cli, resp, err
		},
	})

	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshRelay)
	_ = nextPeerOpen(t, opens)

	checkPTYOutputSize(t, wire, 80, 24, 0)
	handle.pushOutput("hello")
	checkPTYOutputGenExact(t, wire, 1, 0)
	if got := string(readStreamFrame(t, wire, proto.PTYFrameData)); got != "hello" {
		t.Fatalf("leg1 output = %q", got)
	}

	// Drop leg 1, then resize host to 132x43 while disconnected with zero new output.
	mu.Lock()
	cancel1 := leg1Cancel
	done1 := leg1Done
	hostSess := sess
	mu.Unlock()
	cancel1()
	waitPeerMigrationSignal(t, done1, "leg1 detach")

	req2 := nextPeerOpen(t, opens)
	if req2.ResumeOffset != 5 {
		t.Fatalf("leg2 resumeOffset = %d, want 5", req2.ResumeOffset)
	}
	if err := hostSess.CommitSize(132, 43, false); err != nil {
		t.Fatal(err)
	}
	allowLeg2Once()

	boundary := nextPeerPTYControl[conn.PTYReplayBoundaryControlMessage](t, wire)
	if boundary.CurrentOffset != 5 || boundary.ShellGeneration != 1 {
		t.Fatalf("replayBoundary = %+v", boundary)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	// Must receive the silent 132x43 outputSize at offset 5 immediately without new output.
	checkPTYOutputSize(t, wire, 132, 43, 5)
}
