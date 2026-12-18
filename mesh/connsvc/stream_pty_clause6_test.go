package connsvc

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type blockingPeerServerConn struct {
	io.ReadWriteCloser
	mu             sync.Mutex
	armed          bool
	closed         bool
	sawClose       bool
	blocked        chan struct{}
	release        chan struct{}
	afterClosePing chan struct{}
	blockOnce      sync.Once
	relOnce        sync.Once
	pingOnce       sync.Once
}

func newBlockingPeerServerConn(base io.ReadWriteCloser) *blockingPeerServerConn {
	return &blockingPeerServerConn{
		ReadWriteCloser: base,
		blocked:         make(chan struct{}),
		release:         make(chan struct{}),
		afterClosePing:  make(chan struct{}),
	}
}

func (b *blockingPeerServerConn) Read(p []byte) (int, error) {
	n, err := b.ReadWriteCloser.Read(p)
	if n == 5 {
		b.mu.Lock()
		switch p[0] {
		case proto.PTYFrameClose:
			b.sawClose = true
		case proto.PTYFramePing:
			if b.sawClose {
				b.pingOnce.Do(func() { close(b.afterClosePing) })
			}
		}
		b.mu.Unlock()
	}
	return n, err
}

func (b *blockingPeerServerConn) arm() {
	b.mu.Lock()
	b.armed = true
	b.mu.Unlock()
}

func (b *blockingPeerServerConn) unblock() {
	b.relOnce.Do(func() { close(b.release) })
}

func (b *blockingPeerServerConn) Write(p []byte) (int, error) {
	b.mu.Lock()
	armed := b.armed
	closed := b.closed
	b.mu.Unlock()
	if closed {
		return 0, io.ErrClosedPipe
	}
	if armed {
		b.blockOnce.Do(func() { close(b.blocked) })
		<-b.release
		b.mu.Lock()
		closed = b.closed
		b.mu.Unlock()
		if closed {
			return 0, io.ErrClosedPipe
		}
	}
	return b.ReadWriteCloser.Write(p)
}

func (b *blockingPeerServerConn) Close() error {
	b.mu.Lock()
	b.closed = true
	b.mu.Unlock()
	err := b.ReadWriteCloser.Close()
	b.unblock()
	return err
}

func readCloseDeniedOnWire(t *testing.T, wire io.Reader) proto.PTYCloseDeniedPayload {
	t.Helper()
	for {
		kind, payload, err := frame.Read(wire)
		if err != nil {
			t.Fatalf("read waiting for closeDenied: %v", err)
		}
		if kind != proto.PTYFrameControl {
			continue
		}
		var header struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(payload, &header) == nil && header.Type == proto.PTYControlCloseDenied {
			return decodeHTTPContract[proto.PTYCloseDeniedPayload](t, payload)
		}
	}
}

func TestClause6PeerLegSwitchCloseVerdictRedeliveryDupAndReclose(t *testing.T) {
	handle := newPeerTestGenHandle()
	host := ptyhost.NewHost(ptyhost.WithRingCapacity(4096), ptyhost.WithStarter(func(uint16, uint16, ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return handle, nil
	}))
	t.Cleanup(func() {
		handle.Terminate()
		host.CloseAll()
	})
	ctrlCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-c6-peer", NodeID: "mac", DeviceName: "Mac"}
	obsCaller := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-c6-peer", NodeID: "iphone", DeviceName: "iPhone"}
	sess, _, err := host.GetOrCreate("peer-c6-leg", ctrlCaller, ptyhost.CreateOptions{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	ctrlConn, ctrlResp, _, _, err := attachRealHostPeerLeg(t, sess, ctrlCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "peer-c6-leg", ClientInstanceID: "mac-ctrl", AttachMode: proto.PTYAttachCreate,
	}, false, proto.RouteLocal)
	if err != nil || ctrlResp.Role != proto.PTYRoleController {
		t.Fatalf("ctrl attach = %+v err=%v", ctrlResp, err)
	}
	defer ctrlConn.Close()

	var mu sync.Mutex
	var leg1Stream *blockingPeerServerConn
	var leg1Cancel context.CancelFunc
	var leg1Done <-chan struct{}
	allowLeg2 := make(chan struct{})
	allowLeg2Once := sync.OnceFunc(func() { close(allowLeg2) })
	t.Cleanup(allowLeg2Once)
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
			mu.Unlock()
			if !isFirst {
				select {
				case <-allowLeg2:
				case <-ctx.Done():
					return nil, proto.StreamOpenResponse{}, ctx.Err()
				}
			}
			cli, srv := peerPTYPipe(t)
			var serverConn io.ReadWriteCloser = srv
			if isFirst {
				bc := newBlockingPeerServerConn(srv)
				t.Cleanup(bc.unblock)
				serverConn = bc
				mu.Lock()
				leg1Stream = bc
				mu.Unlock()
			}
			legCtx, cancelLeg := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				sess.AttachWithCaller(legCtx, serverConn, obsCaller, req, proto.RouteMeshDirect, true)
			}()
			t.Cleanup(func() {
				cancelLeg()
				_ = cli.Close()
				_ = serverConn.Close()
				waitPeerMigrationSignal(t, done, "peer c6 leg cleanup")
			})
			var resp proto.StreamOpenResponse
			if err := frame.ReadJSONLine(bufio.NewReader(cli), frame.MaxHeaderLine, &resp); err != nil || !resp.OK {
				cancelLeg()
				_ = cli.Close()
				return nil, resp, sessionNotFound()
			}
			if isFirst {
				mu.Lock()
				leg1Cancel = cancelLeg
				leg1Done = done
				mu.Unlock()
			}
			return cli, resp, nil
		},
	})

	ticket := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: conn.ConnectionTarget{PeerNodeID: "peer", PeerService: proto.PeerServicePeer},
		PTY: &conn.PTYTicketOptions{Resume: &conn.PTYResumeOptions{
			PTYSessionID: "peer-c6-leg", ResumeOffset: 0, AttachIntent: conn.PTYAttachIntentObserve,
		}},
	})
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	start := nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	if start.Control.Role != proto.PTYRoleObserver {
		t.Fatalf("observer start = %+v", start)
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	_ = nextPeerOpen(t, opens)
	if pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire); pres.Type != proto.PTYControlPresenceUpdate {
		t.Fatalf("expected initial presence_update, got %+v", pres)
	}

	// Stall leg 1 host->bridge outbound so closeDenied is recorded on host BEFORE leg 1 delivers it.
	mu.Lock()
	bc := leg1Stream
	cancel1 := leg1Cancel
	done1 := leg1Done
	mu.Unlock()
	bc.arm()
	if err := sess.SetRoute(proto.RouteInfo{Kind: proto.RouteMeshDirect, Engine: proto.EngineNetd, ObservedAt: time.Now().UTC()}); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, bc.blocked, "leg 1 host outbound stalled")

	// Send observer close request + flood write denials + deterministic ping barrier.
	wireFW := frame.NewWriter(wire)
	for i := 0; i < 16; i++ {
		if err := wireFW.WriteData([]byte("denied-write")); err != nil {
			t.Fatal(err)
		}
	}
	if err := wireFW.WriteCloseRequest("req-peer-redeliver"); err != nil {
		t.Fatal(err)
	}
	if err := wireFW.WritePing(); err != nil {
		t.Fatal(err)
	}
	waitPeerMigrationSignal(t, bc.afterClosePing, "host completed inputClose before leg switch")

	// Tear down leg 1 before closeDenied is delivered; allow leg 2 on the SAME bridge.
	_ = bc.Close()
	cancel1()
	waitPeerMigrationSignal(t, done1, "leg 1 closed before verdict delivery")
	_ = nextPeerOpen(t, opens)
	allowLeg2Once()

	// Drain any stalled leg 1 route frame, asserting closeDenied never arrived before leg 2 replayBoundary.
	for {
		raw := readStreamFrame(t, wire, proto.PTYFrameControl)
		var header struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(raw, &header); err != nil {
			t.Fatalf("decode control %q: %v", raw, err)
		}
		if header.Type == proto.PTYControlCloseDenied {
			t.Fatalf("closeDenied arrived before leg 2 replayBoundary: %s", raw)
		}
		if header.Type == conn.PTYControlTypeReplayBoundary {
			_ = decodeHTTPContract[conn.PTYReplayBoundaryControlMessage](t, raw)
			break
		}
	}
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)
	redelivered := readCloseDeniedOnWire(t, wire)
	if redelivered.RequestID != "req-peer-redeliver" || redelivered.Reason == "" {
		t.Fatalf("redelivered closeDenied = %+v, want req-peer-redeliver", redelivered)
	}

	// Claim control on leg 2, replay duplicate req-peer-redeliver -> original denial, NO close.
	if err := wireFW.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlClaimControl}); err != nil {
		t.Fatal(err)
	}
	for {
		pres := nextPeerPTYControl[proto.PTYControlPayload](t, wire)
		if pres.Type == proto.PTYControlPresenceUpdate && pres.YourRole == proto.PTYRoleController {
			break
		}
	}
	if err := wireFW.WriteCloseRequest("req-peer-redeliver"); err != nil {
		t.Fatal(err)
	}
	dup := readCloseDeniedOnWire(t, wire)
	if dup.RequestID != "req-peer-redeliver" || dup.Reason != redelivered.Reason {
		t.Fatalf("duplicate requestID after promotion = %+v, want %+v", dup, redelivered)
	}
	if host.ActiveCount() != 1 {
		t.Fatal("duplicate requestID closed session")
	}

	// Fresh close requestID as controller succeeds with PTYFrameExit before EOF.
	if err := wireFW.WriteCloseRequest("req-peer-final-close"); err != nil {
		t.Fatal(err)
	}
	readStreamFrame(t, wire, proto.PTYFrameExit)
	assertHostedEOF(t, wire)
	if host.ActiveCount() != 0 {
		t.Fatalf("controller close retained host session: active=%d", host.ActiveCount())
	}
}

func TestClause6CloseBareEOFSurfacesExplicitErrorAndInvalidCloseRejected(t *testing.T) {
	// 1. Bare EOF after PTYFrameClose + sessionNotFound on reattach surfaces ErrCodeSessionNotFound.
	leg1, peer1 := peerPTYPipe(t)
	var opened atomic.Int32
	s := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(_ context.Context, _ string, _ proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			if opened.Add(1) == 1 {
				return leg1, proto.StreamOpenResponse{
					OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect,
					Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-eof",
				}, nil
			}
			return nil, proto.StreamOpenResponse{}, sessionNotFound()
		},
	})
	ticket := issuePeerPTYTicket(t, s)
	wire := openTestStream(t, s, conn.StreamKindPTY, ticket.Ticket)
	_ = wire.SetDeadline(time.Now().Add(10 * time.Second))
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, wire)
	checkPeerPTYRoute(t, wire, proto.RouteMeshDirect)

	if err := frame.NewWriter(wire).WriteCloseRequest("req-bare-eof"); err != nil {
		t.Fatal(err)
	}
	_ = readStreamFrame(t, peer1, proto.PTYFrameClose)
	_ = peer1.Close()

	readPTYError(t, wire, conn.ErrCodeSessionNotFound)
	assertHostedEOF(t, wire)

	// 2. Invalid PTYFrameClose payloads rejected as ErrCodeInvalidRequest on local hosted and peer paths.
	sLocal, localHost, _ := newHostedTestService(t)
	lt := requestHostedTicket(t, sLocal, nil)
	lw := openTestStream(t, sLocal, conn.StreamKindPTY, lt.Ticket)
	_ = lw.SetDeadline(time.Now().Add(10 * time.Second))
	checkHostedPTYStart(t, lw, false)
	if err := frame.NewWriter(lw).WriteFrame(proto.PTYFrameClose, nil); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, lw, conn.ErrCodeInvalidRequest)
	assertHostedEOF(t, lw)
	if localHost.ActiveCount() != 1 {
		t.Fatal("invalid local close killed hosted session")
	}

	legBad, _ := peerPTYPipe(t)
	sPeerBad := newPeerPTYService(t, Hooks{
		OpenPeerStream: func(context.Context, string, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			return legBad, proto.StreamOpenResponse{
				OK: true, ShellGeneration: 1, RouteKind: proto.RouteMeshDirect,
				Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControlLease: "lease-bad",
			}, nil
		},
	})
	pt := issuePeerPTYTicket(t, sPeerBad)
	pw := openTestStream(t, sPeerBad, conn.StreamKindPTY, pt.Ticket)
	_ = pw.SetDeadline(time.Now().Add(10 * time.Second))
	nextPeerPTYControl[conn.PTYSessionControlMessage](t, pw)
	checkPeerPTYRoute(t, pw, proto.RouteMeshDirect)
	tooLong := `{"requestID":"` + strings.Repeat("x", proto.MaxPTYCloseRequestIDBytes+1) + `"}`
	if err := frame.NewWriter(pw).WriteFrame(proto.PTYFrameClose, []byte(tooLong)); err != nil {
		t.Fatal(err)
	}
	readPTYError(t, pw, conn.ErrCodeInvalidRequest)
	assertHostedEOF(t, pw)

	// 3. Clause 10: missing pty.resumeIntent or pty.closeRequest blocks peer stream open before side effects.
	for _, omit := range []string{"pty.resumeIntent", "pty.closeRequest"} {
		caps := slices.DeleteFunc(proto.ControlCapabilities(), func(c string) bool { return c == omit })
		sCap := newPeerPTYService(t, Hooks{BindPeerControl: func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error) {
			return PeerControlLink{Lifetime: t.Context(), Release: func() {}, Open: func(_ context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
				if r.Kind == proto.StreamPeerHello {
					return testHelloLine("peer-no-"+omit, caps...)
				}
				t.Errorf("opened business stream %s without %s", r.Kind, omit)
				return nil, proto.StreamOpenResponse{}, io.EOF
			}}, nil
		}})
		tCap := issuePeerPTYTicket(t, sCap)
		wCap := openTestStream(t, sCap, conn.StreamKindPTY, tCap.Ticket)
		_ = wCap.SetDeadline(time.Now().Add(10 * time.Second))
		api := readPTYError(t, wCap, conn.ErrCodeUpgradeRequired)
		assertUpgradePeer(t, api)
		if !slices.Equal(api.Upgrade.MissingCapabilities, []string{omit}) {
			t.Fatalf("missing caps = %v, want [%s]", api.Upgrade.MissingCapabilities, omit)
		}
		assertHostedEOF(t, wCap)
	}
}
