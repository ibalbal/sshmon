package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

type fakePeerPTYStream struct {
	serverToClientR *io.PipeReader
	serverToClientW *io.PipeWriter
	clientToServerR *io.PipeReader
	clientToServerW *io.PipeWriter

	cancelOnce sync.Once
	closeOnce  sync.Once
}

func newFakePeerPTYStream() *fakePeerPTYStream {
	sr, sw := io.Pipe()
	cr, cw := io.Pipe()
	return &fakePeerPTYStream{
		serverToClientR: sr,
		serverToClientW: sw,
		clientToServerR: cr,
		clientToServerW: cw,
	}
}

func (f *fakePeerPTYStream) Read(p []byte) (int, error) {
	return f.serverToClientR.Read(p)
}

func (f *fakePeerPTYStream) Write(p []byte) (int, error) {
	return f.clientToServerW.Write(p)
}

func (f *fakePeerPTYStream) CancelRead(_ quic.StreamErrorCode) {
	f.cancelOnce.Do(func() {
		_ = f.serverToClientR.CloseWithError(io.ErrClosedPipe)
	})
}

func (f *fakePeerPTYStream) Close() error {
	f.closeOnce.Do(func() {
		_ = f.clientToServerW.Close()
		_ = f.serverToClientR.Close()
	})
	return nil
}

func (f *fakePeerPTYStream) SetWriteDeadline(_ time.Time) error {
	return nil
}

func TestInProcessPeerPTYRelayToDirectHotMigrationZeroLoss(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	engine := &MeshMobileEngine{}
	sessionID := newInProcessPTYSessionID()
	if !strings.HasPrefix(sessionID, "mpty-") || len(sessionID) < 20 {
		t.Fatalf("unexpected generated sessionID %q", sessionID)
	}

	relayStream := newFakePeerPTYStream()
	directStream := newFakePeerPTYStream()

	var currentLink atomic.Value
	currentLink.Store(proto.LinkRelay)

	reattachGate := make(chan struct{})
	var reattachMu sync.Mutex
	var gotReattachReq proto.StreamOpenRequest
	var reattachCalls atomic.Int32

	coord := newInProcessPeerPTYCoordinator(
		ctx,
		engine,
		"node-peer-01",
		sessionID,
		100,
		30,
		"xterm-256color",
		relayStream,
		proto.LinkRelay,
		func(_ context.Context, req proto.StreamOpenRequest) (peerPTYStream, proto.StreamOpenResponse, error) {
			reattachMu.Lock()
			gotReattachReq = req
			reattachMu.Unlock()
			reattachCalls.Add(1)
			<-reattachGate
			return directStream, proto.StreamOpenResponse{
				OK:            true,
				LinkType:      proto.LinkDirect,
				Resumed:       true,
				BaseOffset:    0,
				CurrentOffset: req.ResumeOffset,
			}, nil
		},
		func() proto.LinkType {
			return currentLink.Load().(proto.LinkType)
		},
	)
	ts := NewTerminalSession(coord.Write, coord.Resize, coord.Close)
	coord.start(ts)

	// Drain client->server frames on relayStream so writes don't block.
	go func() {
		for {
			if _, _, err := netd.ReadPTYFrame(relayStream.clientToServerR); err != nil {
				return
			}
		}
	}()

	// Capture frames arriving on directStream (keystrokes, resize, explicit close).
	var directDataMu sync.Mutex
	var directInput bytes.Buffer
	var directResizes []proto.PTYResizePayload
	closedExplicitly := make(chan struct{})
	go func() {
		for {
			ft, payload, err := netd.ReadPTYFrame(directStream.clientToServerR)
			if err != nil {
				return
			}
			switch ft {
			case proto.PTYFrameData:
				directDataMu.Lock()
				directInput.Write(payload)
				directDataMu.Unlock()
			case proto.PTYFrameResize:
				var rz proto.PTYResizePayload
				if json.Unmarshal(payload, &rz) == nil {
					directDataMu.Lock()
					directResizes = append(directResizes, rz)
					directDataMu.Unlock()
				}
			case proto.PTYFrameClose:
				close(closedExplicitly)
				return
			}
		}
	}()

	// 1. Emit initial output over Relay and verify exact byte count before upgrade.
	const initialGreeting = "RELAY_PROMPT$ "
	relayOutFW := netd.NewPTYFrameWriter(relayStream.serverToClientW)
	if err := relayOutFW.WriteData([]byte(initialGreeting)); err != nil {
		t.Fatalf("write relay greeting: %v", err)
	}

	chunk1, exited1, _, err1 := ts.ReadChunk(4096, 2*time.Second)
	if err1 != nil || exited1 || string(chunk1) != initialGreeting {
		t.Fatalf("unexpected relay chunk=%q exited=%v err=%v", string(chunk1), exited1, err1)
	}

	// 2. Simulate P2P upgrade completion -> ActivePeerLink flips to LinkDirect + engine notifies at 0ms.
	currentLink.Store(proto.LinkDirect)
	engine.notifyUpgradeSignal()

	// Wait until coordinator enters reattach (blocked on reattachGate) to test concurrent Write & Resize!
	deadline := time.Now().Add(2 * time.Second)
	for reattachCalls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if reattachCalls.Load() != 1 {
		t.Fatalf("expected immediate 0ms reattach attempt, got %d", reattachCalls.Load())
	}
	reattachMu.Lock()
	capturedReq := gotReattachReq
	reattachMu.Unlock()
	if capturedReq.SessionID != sessionID {
		t.Fatalf("expected SessionID=%q, got %q", sessionID, capturedReq.SessionID)
	}
	if capturedReq.ResumeOffset != uint64(len(initialGreeting)) {
		t.Fatalf("expected ResumeOffset=%d, got %d", len(initialGreeting), capturedReq.ResumeOffset)
	}
	if capturedReq.ClientInstanceID == "" || capturedReq.ClientInstanceID != coord.clientInstanceID {
		t.Fatalf("expected stable non-empty ClientInstanceID=%q on hot-migration reattach, got %q", coord.clientInstanceID, capturedReq.ClientInstanceID)
	}

	// Resize & Write concurrently while migration is mid-flight: neither may fail or drop!
	if err := ts.Resize(132, 42); err != nil {
		t.Fatalf("Resize during migration failed: %v", err)
	}
	writeDone := make(chan error, 1)
	go func() {
		_, werr := ts.Write([]byte("echo DIRECT_OK\n"))
		writeDone <- werr
	}()

	// Release reattach onto directStream!
	close(reattachGate)

	if werr := <-writeDone; werr != nil {
		t.Fatalf("Write during migration failed: %v", werr)
	}

	// 3. Emit post-migration output over Direct stream and verify seamless continuity.
	directOutFW := netd.NewPTYFrameWriter(directStream.serverToClientW)
	if err := directOutFW.WriteData([]byte("DIRECT_OK\r\n")); err != nil {
		t.Fatalf("write direct output: %v", err)
	}

	chunk2, exited2, _, err2 := ts.ReadChunk(4096, 2*time.Second)
	if err2 != nil || exited2 || string(chunk2) != "DIRECT_OK\r\n" {
		t.Fatalf("unexpected direct chunk=%q exited=%v err=%v", string(chunk2), exited2, err2)
	}

	// Verify keystroke & resize landed on directStream.
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		directDataMu.Lock()
		gotIn := directInput.String()
		gotRz := len(directResizes)
		directDataMu.Unlock()
		if gotIn == "echo DIRECT_OK\n" && gotRz > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	directDataMu.Lock()
	gotIn := directInput.String()
	var lastResize proto.PTYResizePayload
	if len(directResizes) > 0 {
		lastResize = directResizes[len(directResizes)-1]
	}
	directDataMu.Unlock()
	if gotIn != "echo DIRECT_OK\n" {
		t.Fatalf("expected keystroke forwarded to direct stream, got %q", gotIn)
	}
	if lastResize.Cols != 132 || lastResize.Rows != 42 {
		t.Fatalf("expected resize 132x42 forwarded to direct stream, got %+v", lastResize)
	}

	// 4. Closing the TerminalSession must send explicit PTYFrameClose so remote managedPTYSession terminates.
	if err := ts.Close(); err != nil {
		t.Fatalf("ts.Close failed: %v", err)
	}
	select {
	case <-closedExplicitly:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for explicit PTYFrameClose on direct stream")
	}
}

func TestBridgeManagerTerminalMetaLinkTypeAndLinkChanged(t *testing.T) {
	// 1. Verify streamNetConn reports its exact Mesh LinkType for sshcore.PooledClient inspection.
	snc := &streamNetConn{linkType: proto.LinkRelay}
	if snc.LinkType() != proto.LinkRelay || snc.MeshLinkType() != string(proto.LinkRelay) {
		t.Fatalf("unexpected streamNetConn linkType=%q meshLinkType=%q", snc.LinkType(), snc.MeshLinkType())
	}

	// 2. Verify BridgeManager.ReadTerminal emits "connected" with initial linkType and wakes at 0ms
	// to emit "link_changed" when TerminalSession hot-migrates from relay -> direct.
	bm := &BridgeManager{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)
	ts.SetLinkType(proto.LinkRelay)

	th := &terminalHandle{
		ctx:      ctx,
		cancel:   cancel,
		termSess: ts,
	}
	th.cond = sync.NewCond(&th.mu)
	initialLink := ts.SetOnLinkChange(func(nextLink proto.LinkType) {
		th.pushMeta(TerminalMetaEvent{State: "link_changed", LinkType: nextLink})
		ts.Wake()
	})
	th.pushMeta(TerminalMetaEvent{State: "connected", LinkType: initialLink})

	handle := bm.nextID.Add(1)
	bm.terminals.Store(handle, th)
	defer bm.CloseTerminal(handle)

	kind1, _, metaJSON1 := bm.ReadTerminal(handle, 500)
	if kind1 != 2 {
		t.Fatalf("expected connected meta event (kind=2), got kind=%d", kind1)
	}
	var ev1 TerminalMetaEvent
	if err := json.Unmarshal([]byte(metaJSON1), &ev1); err != nil {
		t.Fatalf("unmarshal ev1: %v", err)
	}
	if ev1.State != "connected" || ev1.LinkType != proto.LinkRelay {
		t.Fatalf("expected connected/relay event, got %+v", ev1)
	}

	// Start a long blocking ReadTerminal (2000ms) and trigger live hot-migration link change after 30ms:
	// ReadTerminal must wake immediately (<< 500ms) and deliver link_changed/direct!
	type readResult struct {
		kind int
		meta string
		dur  time.Duration
	}
	resCh := make(chan readResult, 1)
	go func() {
		t0 := time.Now()
		k, _, m := bm.ReadTerminal(handle, 2000)
		resCh <- readResult{kind: k, meta: m, dur: time.Since(t0)}
	}()

	time.Sleep(30 * time.Millisecond)
	ts.SetLinkType(proto.LinkDirect)

	res := <-resCh
	if res.kind != 2 {
		t.Fatalf("expected link_changed meta event (kind=2), got kind=%d", res.kind)
	}
	if res.dur > 500*time.Millisecond {
		t.Fatalf("ReadTerminal did not wake promptly on link_changed: took %v", res.dur)
	}
	var ev2 TerminalMetaEvent
	if err := json.Unmarshal([]byte(res.meta), &ev2); err != nil {
		t.Fatalf("unmarshal ev2: %v", err)
	}
	if ev2.State != "link_changed" || ev2.LinkType != proto.LinkDirect {
		t.Fatalf("expected link_changed/direct event, got %+v", ev2)
	}
}

func TestInProcessPeerPTYDetachedOverflowEmitsVTRecoveryWithoutSkewingOffset(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	engine := &MeshMobileEngine{}
	s1 := newFakePeerPTYStream()
	s2 := newFakePeerPTYStream()
	s3 := newFakePeerPTYStream()

	var mu sync.Mutex
	var openReqs []proto.StreamOpenRequest
	callNum := 0

	coord := newInProcessPeerPTYCoordinator(
		ctx,
		engine,
		"node-peer-overflow",
		"mpty-overflow-test-001",
		100,
		30,
		"xterm-256color",
		s1,
		proto.LinkDirect,
		func(_ context.Context, req proto.StreamOpenRequest) (peerPTYStream, proto.StreamOpenResponse, error) {
			mu.Lock()
			callNum++
			n := callNum
			openReqs = append(openReqs, req)
			mu.Unlock()
			if n == 1 {
				// Simulate detached ring-buffer overflow: client had 7 bytes, server aligned BaseOffset to 5000.
				return s2, proto.StreamOpenResponse{
					OK:            true,
					LinkType:      proto.LinkDirect,
					Resumed:       true,
					BaseOffset:    5000,
					CurrentOffset: 5020,
				}, nil
			}
			return s3, proto.StreamOpenResponse{
				OK:            true,
				LinkType:      proto.LinkDirect,
				Resumed:       true,
				BaseOffset:    5000,
				CurrentOffset: req.ResumeOffset,
			}, nil
		},
		func() proto.LinkType { return proto.LinkDirect },
	)
	ts := NewTerminalSession(coord.Write, coord.Resize, coord.Close)
	coord.start(ts)
	defer ts.Close()

	// Drain client->server frames on all fake streams so writes never block.
	for _, st := range []*fakePeerPTYStream{s1, s2, s3} {
		go func(f *fakePeerPTYStream) {
			for {
				if _, _, err := netd.ReadPTYFrame(f.clientToServerR); err != nil {
					return
				}
			}
		}(st)
	}

	// 1. Receive initial 7 bytes on s1, then abruptly close s1 to force reattach.
	if err := netd.NewPTYFrameWriter(s1.serverToClientW).WriteData([]byte("INITIAL")); err != nil {
		t.Fatalf("write s1: %v", err)
	}
	chunk1, _, _, err := ts.ReadChunk(4096, 2*time.Second)
	if err != nil || string(chunk1) != "INITIAL" {
		t.Fatalf("unexpected chunk1=%q err=%v", string(chunk1), err)
	}
	_ = s1.serverToClientW.Close()

	// 2. Write aligned replay bytes (20 bytes) on s2, then trigger a second reattach via PTYFrameMigrate
	// to verify receivedBytes == 5000 + 20 == 5020 (NOT skewed by len(PTYOverflowRecoverySequence)!).
	const replayPayload = "ALIGNED_REPLAY_20B!!"
	go func() {
		fw2 := netd.NewPTYFrameWriter(s2.serverToClientW)
		_ = fw2.WriteData([]byte(replayPayload))
		_ = fw2.WriteFrame(proto.PTYFrameMigrate, nil)
	}()

	var got bytes.Buffer
	wantCombined := netd.PTYOverflowRecoverySequence + replayPayload
	deadline := time.Now().Add(3 * time.Second)
	for got.Len() < len(wantCombined) && time.Now().Before(deadline) {
		ch, exited, _, rerr := ts.ReadChunk(4096, 500*time.Millisecond)
		if rerr != nil || exited {
			t.Fatalf("ReadChunk failed during overflow recovery: exited=%v err=%v got=%q", exited, rerr, got.String())
		}
		got.Write(ch)
	}
	if got.String() != wantCombined {
		t.Fatalf("overflow output mismatch:\ngot:  %q\nwant: %q", got.String(), wantCombined)
	}

	// Wait for the second reattach request and check its exact ResumeOffset!
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(openReqs)
		mu.Unlock()
		if n >= 2 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	mu.Lock()
	reqs := append([]proto.StreamOpenRequest(nil), openReqs...)
	mu.Unlock()
	if len(reqs) < 2 {
		t.Fatalf("expected 2 reattach requests, got %d", len(reqs))
	}
	if reqs[0].ResumeOffset != uint64(len("INITIAL")) {
		t.Fatalf("reattach #1 ResumeOffset=%d, want %d", reqs[0].ResumeOffset, len("INITIAL"))
	}
	wantOffset2 := uint64(5000 + len(replayPayload))
	if reqs[1].ResumeOffset != wantOffset2 {
		t.Fatalf("reattach #2 ResumeOffset=%d, want %d (recovery sequence must NOT skew receivedBytes)", reqs[1].ResumeOffset, wantOffset2)
	}
	if reqs[0].ClientInstanceID == "" || reqs[0].ClientInstanceID != reqs[1].ClientInstanceID {
		t.Fatalf("expected consistent non-empty ClientInstanceID across reattaches, got %q vs %q", reqs[0].ClientInstanceID, reqs[1].ClientInstanceID)
	}
}

func TestCondTimeoutNoLostWakeupUnderRace(t *testing.T) {
	// Stress-test all three sync.Cond timeout paths (TerminalSession.ReadChunk,
	// BridgeManager.PollCollector, BridgeManager.ReadTerminal) with 1ms deadlines under -race
	// to guarantee holding mu around cond.Broadcast() prevents lost-wakeup hangs.
	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)
	defer ts.Close()

	done := make(chan struct{})
	go func() {
		defer close(done)
		for i := 0; i < 60; i++ {
			chunk, exited, _, err := ts.ReadChunk(1024, time.Millisecond)
			if err != nil || exited || len(chunk) != 0 {
				t.Errorf("unexpected ReadChunk result: len=%d exited=%v err=%v", len(chunk), exited, err)
				return
			}
		}
	}()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("TerminalSession.ReadChunk hung on lost wakeup during 1ms timeout stress")
	}

	bm := &BridgeManager{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cs := &collectorSession{ctx: ctx, cancel: cancel, state: "running"}
	cs.cond = sync.NewCond(&cs.mu)
	colID := bm.nextID.Add(1)
	bm.collectors.Store(colID, cs)
	defer bm.StopCollector(colID)

	th := &terminalHandle{ctx: ctx, cancel: cancel}
	th.cond = sync.NewCond(&th.mu)
	termID := bm.nextID.Add(1)
	bm.terminals.Store(termID, th)
	defer bm.CloseTerminal(termID)

	mgrDone := make(chan struct{})
	go func() {
		defer close(mgrDone)
		for i := 0; i < 40; i++ {
			_ = bm.PollCollector(colID, 1)
			kind, _, _ := bm.ReadTerminal(termID, 1)
			if kind != 0 {
				t.Errorf("expected timeout kind=0 from ReadTerminal, got %d", kind)
				return
			}
		}
	}()
	select {
	case <-mgrDone:
	case <-time.After(3 * time.Second):
		t.Fatal("BridgeManager PollCollector/ReadTerminal hung on lost wakeup during 1ms timeout stress")
	}
}

func TestMobilePeerPTYDetachPreservesRemoteSessionWithoutCloseFrame(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	engine := &MeshMobileEngine{}
	const callerSessionID = "mpty-ios-persistent-12h-001"
	stream1 := newFakePeerPTYStream()

	var gotCloseFrame atomic.Bool
	var gotDetachFrame atomic.Bool
	go func() {
		for {
			ft, _, err := netd.ReadPTYFrame(stream1.clientToServerR)
			if err != nil {
				return
			}
			if ft == proto.PTYFrameClose {
				gotCloseFrame.Store(true)
			}
			if ft == proto.PTYFrameDetach {
				gotDetachFrame.Store(true)
			}
		}
	}()

	coord := newInProcessPeerPTYCoordinator(
		ctx,
		engine,
		"node-peer-12h",
		callerSessionID,
		100,
		30,
		"xterm-256color",
		stream1,
		proto.LinkDirect,
		nil,
		func() proto.LinkType { return proto.LinkDirect },
	)
	coord.initialOffset = 1024
	ts := NewTerminalSession(coord.Write, coord.Resize, coord.Close)
	ts.SetDetachFunc(coord.Detach)
	ts.SetPTYSessionMetadata(callerSessionID, true, 1024)
	ts.SetLinkType(proto.LinkDirect)
	coord.start(ts)

	bm := &BridgeManager{}
	thCtx, thCancel := context.WithCancel(ctx)
	th := &terminalHandle{
		ctx:      thCtx,
		cancel:   thCancel,
		termSess: ts,
	}
	th.cond = sync.NewCond(&th.mu)
	th.pushMeta(TerminalMetaEvent{
		State:         "connected",
		LinkType:      proto.LinkDirect,
		PTYSessionID:  ts.PTYSessionID(),
		Resumed:       ts.Resumed(),
		ReceivedBytes: ts.ReceivedBytes(),
	})
	handle := bm.nextID.Add(1)
	bm.terminals.Store(handle, th)

	// 1. Verify connected metadata carries exact ptySessionId, resumed, and receivedBytes.
	kind, _, metaJSON := bm.ReadTerminal(handle, 500)
	if kind != 2 {
		t.Fatalf("expected connected meta event, got kind=%d", kind)
	}
	var connected TerminalMetaEvent
	if err := json.Unmarshal([]byte(metaJSON), &connected); err != nil {
		t.Fatalf("unmarshal connected: %v", err)
	}
	if connected.PTYSessionID != callerSessionID || !connected.Resumed || connected.ReceivedBytes != 1024 {
		t.Fatalf("unexpected connected metadata: %+v", connected)
	}

	// 2. Deliver 10 bytes of output and verify receivedBytes advances to 1034.
	if err := netd.NewPTYFrameWriter(stream1.serverToClientW).WriteData([]byte("HELLO_10B!")); err != nil {
		t.Fatalf("write PTY data: %v", err)
	}
	k2, data, _ := bm.ReadTerminal(handle, 1000)
	if k2 != 1 || string(data) != "HELLO_10B!" {
		t.Fatalf("expected HELLO_10B!, got kind=%d data=%q", k2, string(data))
	}

	// 3. Call MeshCall({"action": "detachTerminal", "handle": handle}) and verify:
	//    - returns exact ptySessionId & receivedBytes (1034)
	//    - does NOT send PTYFrameClose to the remote peer!
	rawResp := bm.MeshCall(`{"action":"detachTerminal","handle":` + string(mustMarshalInt64(handle)) + `}`)
	var detachResp struct {
		OK            bool   `json:"ok"`
		PTYSessionID  string `json:"ptySessionId"`
		ReceivedBytes uint64 `json:"receivedBytes"`
		Error         string `json:"error"`
	}
	if err := json.Unmarshal([]byte(rawResp), &detachResp); err != nil {
		t.Fatalf("unmarshal detachResp: %v (raw=%s)", err, rawResp)
	}
	if !detachResp.OK || detachResp.PTYSessionID != callerSessionID || detachResp.ReceivedBytes != 1034 {
		t.Fatalf("unexpected detachTerminal response: %+v", detachResp)
	}
	time.Sleep(50 * time.Millisecond)
	if gotCloseFrame.Load() {
		t.Fatal("DetachTerminal must NOT send PTYFrameClose to remote 12h managedPTYSession")
	}
	if !gotDetachFrame.Load() {
		t.Fatal("expected DetachTerminal to send explicit PTYFrameDetach(9)")
	}
}

func mustMarshalInt64(v int64) []byte {
	b, _ := json.Marshal(v)
	return b
}

func TestMobileHibernateWakeNetworkChangedAndLazyRelayDial(t *testing.T) {
	bm := &BridgeManager{}
	if err := bm.Init(t.TempDir()); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}
	eng, err := bm.getEngine()
	if err != nil {
		t.Fatalf("getEngine: %v", err)
	}
	defer eng.Close()

	d, err := eng.EnsureDaemon()
	if err != nil {
		t.Fatalf("EnsureDaemon: %v", err)
	}
	d.SetLazyRelayDial(true)
	if d.IsWSSRelayConnected() {
		t.Fatal("lazy relay dial must keep WSS /relay disconnected while idle")
	}

	// 1. Hibernate via MeshCall.
	hibRaw := bm.MeshCall(`{"action":"hibernate"}`)
	var hibEnv struct {
		OK         bool               `json:"ok"`
		Hibernated bool               `json:"hibernated"`
		Status     proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(hibRaw), &hibEnv); err != nil || !hibEnv.OK || !hibEnv.Hibernated || !hibEnv.Status.Hibernated {
		t.Fatalf("hibernate failed: err=%v resp=%s", err, hibRaw)
	}

	// 2. status & networkChanged MUST NOT wake a hibernated mobile engine.
	stRaw := bm.MeshCall(`{"action":"status"}`)
	var stEnv struct {
		OK     bool               `json:"ok"`
		Status proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(stRaw), &stEnv); err != nil || !stEnv.OK || !stEnv.Status.Hibernated {
		t.Fatalf("status unexpectedly woke hibernated engine: err=%v resp=%s", err, stRaw)
	}
	ncRaw := bm.MeshCall(`{"action":"networkChanged"}`)
	var ncEnv struct {
		OK         bool `json:"ok"`
		Hibernated bool `json:"hibernated"`
	}
	if err := json.Unmarshal([]byte(ncRaw), &ncEnv); err != nil || !ncEnv.OK || !ncEnv.Hibernated {
		t.Fatalf("networkChanged unexpectedly woke hibernated engine: err=%v resp=%s", err, ncRaw)
	}

	// 3. Wake via MeshCall({"action":"wakeOnDemand"}).
	wakeRaw := bm.MeshCall(`{"action":"wakeOnDemand"}`)
	var wakeEnv struct {
		OK         bool               `json:"ok"`
		Hibernated bool               `json:"hibernated"`
		Status     proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(wakeRaw), &wakeEnv); err != nil || !wakeEnv.OK || wakeEnv.Hibernated || wakeEnv.Status.Hibernated {
		t.Fatalf("wakeOnDemand failed: err=%v resp=%s", err, wakeRaw)
	}

	// 4. listMeshForwards returns empty list cleanly when no forwards are active.
	listRaw := bm.MeshCall(`{"action":"listMeshForwards"}`)
	var listEnv struct {
		OK       bool                       `json:"ok"`
		Forwards []proto.LocalForwardStatus `json:"forwards"`
	}
	if err := json.Unmarshal([]byte(listRaw), &listEnv); err != nil || !listEnv.OK || len(listEnv.Forwards) != 0 {
		t.Fatalf("listMeshForwards failed: err=%v resp=%s", err, listRaw)
	}
}

type deadlineFakePeerPTYStream struct {
	mu            sync.Mutex
	writeDeadline time.Time
	deadlineCh    chan struct{}
	stallWrites   bool
	partialBytes  int
	closed        bool
	canceled      bool
	written       bytes.Buffer
	readDone      chan struct{}
}

func newDeadlineFakePeerPTYStream(stall bool) *deadlineFakePeerPTYStream {
	return &deadlineFakePeerPTYStream{
		deadlineCh:  make(chan struct{}),
		stallWrites: stall,
		readDone:    make(chan struct{}),
	}
}

func (s *deadlineFakePeerPTYStream) Read(_ []byte) (int, error) {
	<-s.readDone
	return 0, io.EOF
}

func (s *deadlineFakePeerPTYStream) Write(p []byte) (int, error) {
	for {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return 0, io.ErrClosedPipe
		}
		if !s.stallWrites {
			s.written.Write(p)
			s.mu.Unlock()
			return len(p), nil
		}
		dl := s.writeDeadline
		ch := s.deadlineCh
		partial := s.partialBytes
		s.mu.Unlock()

		var timerC <-chan time.Time
		var timer *time.Timer
		if !dl.IsZero() {
			rem := time.Until(dl)
			if rem <= 0 {
				if partial > 0 && partial < len(p) {
					return partial, os.ErrDeadlineExceeded
				}
				return 0, os.ErrDeadlineExceeded
			}
			timer = time.NewTimer(rem)
			timerC = timer.C
		}
		select {
		case <-ch:
			if timer != nil {
				timer.Stop()
			}
		case <-timerC:
			if partial > 0 && partial < len(p) {
				return partial, os.ErrDeadlineExceeded
			}
			return 0, os.ErrDeadlineExceeded
		}
	}
}

func (s *deadlineFakePeerPTYStream) wakeLocked() {
	close(s.deadlineCh)
	s.deadlineCh = make(chan struct{})
}

func (s *deadlineFakePeerPTYStream) SetWriteDeadline(t time.Time) error {
	s.mu.Lock()
	s.writeDeadline = t
	s.wakeLocked()
	s.mu.Unlock()
	return nil
}

func (s *deadlineFakePeerPTYStream) setStall(stall bool) {
	s.mu.Lock()
	s.stallWrites = stall
	s.wakeLocked()
	s.mu.Unlock()
}

func (s *deadlineFakePeerPTYStream) CancelRead(_ quic.StreamErrorCode) {
	s.mu.Lock()
	if !s.canceled {
		s.canceled = true
		close(s.readDone)
	}
	s.mu.Unlock()
}

func (s *deadlineFakePeerPTYStream) Close() error {
	s.mu.Lock()
	if !s.closed {
		s.closed = true
		s.wakeLocked()
	}
	if !s.canceled {
		s.canceled = true
		close(s.readDone)
	}
	s.mu.Unlock()
	return nil
}

func TestInProcessPeerPTYWriteBoundedReattachTimeoutAndConcurrentClose(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	st := newDeadlineFakePeerPTYStream(false)
	coord := newInProcessPeerPTYCoordinator(
		ctx,
		&MeshMobileEngine{},
		"node-peer-timeout",
		"mpty-timeout-001",
		80,
		24,
		"xterm-256color",
		st,
		proto.LinkDirect,
		nil,
		nil,
	)
	coord.reattachWaitNs.Store(int64(60 * time.Millisecond))

	// Enter reattach (calling twice verifies idempotency of reattachDone channel).
	coord.beginReattach()
	coord.beginReattach()

	t0 := time.Now()
	n, err := coord.Write([]byte("ls\n"))
	elapsed := time.Since(t0)
	if n != 0 || !errors.Is(err, ErrPeerPTYReattachTimeout) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected ErrPeerPTYReattachTimeout, got n=%d err=%v", n, err)
	}
	var netErr net.Error
	if !errors.As(err, &netErr) || !netErr.Timeout() {
		t.Fatalf("expected net.Error with Timeout()=true, got %T (%v)", err, err)
	}
	if elapsed > 600*time.Millisecond {
		t.Fatalf("Write waited far beyond bounded reattach deadline: %v", elapsed)
	}

	// Concurrent writers waiting on reattach must unblock immediately on Close() with zero panic/race.
	coord.reattachWaitNs.Store(int64(5 * time.Second))
	const numWriters = 4
	errCh := make(chan error, numWriters)
	for i := 0; i < numWriters; i++ {
		go func() {
			_, werr := coord.Write([]byte("a"))
			errCh <- werr
		}()
	}
	time.Sleep(20 * time.Millisecond)
	closeStart := time.Now()
	_ = coord.Close()
	for i := 0; i < numWriters; i++ {
		select {
		case werr := <-errCh:
			if !errors.Is(werr, io.ErrClosedPipe) {
				t.Fatalf("expected io.ErrClosedPipe after Close, got %v", werr)
			}
		case <-time.After(time.Second):
			t.Fatal("writer hung waiting on reattach after Close()")
		}
	}
	if time.Since(closeStart) > 500*time.Millisecond {
		t.Fatalf("Close took too long to wake waiting writers: %v", time.Since(closeStart))
	}
}

func TestInProcessPeerPTYWriteBoundedStreamDeadlineAndPartialFrameClose(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. Stalled QUIC stream write (n=0) times out promptly and releases pw.mu for later writes.
	st := newDeadlineFakePeerPTYStream(true)
	coord := newInProcessPeerPTYCoordinator(
		ctx,
		&MeshMobileEngine{},
		"node-peer-stall",
		"mpty-stall-001",
		80,
		24,
		"xterm-256color",
		st,
		proto.LinkDirect,
		nil,
		nil,
	)
	coord.writeTimeoutNs.Store(int64(60 * time.Millisecond))

	t0 := time.Now()
	if _, err := coord.Write([]byte("blocked")); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("expected os.ErrDeadlineExceeded on stalled stream, got %v", err)
	}
	if time.Since(t0) > 600*time.Millisecond {
		t.Fatalf("stalled stream write did not honor bounded write deadline: %v", time.Since(t0))
	}

	st.setStall(false)
	if n, err := coord.Write([]byte("ok")); err != nil || n != 2 {
		t.Fatalf("expected write to succeed once stream unstalled, got n=%d err=%v", n, err)
	}
	_ = coord.Close()

	// 2. Partial frame write timeout aborts the stream leg so length-prefixed framing cannot corrupt.
	partialStream := newDeadlineFakePeerPTYStream(true)
	partialStream.partialBytes = 3
	coord2 := newInProcessPeerPTYCoordinator(
		ctx,
		&MeshMobileEngine{},
		"node-peer-partial",
		"mpty-partial-001",
		80,
		24,
		"xterm-256color",
		partialStream,
		proto.LinkDirect,
		nil,
		nil,
	)
	coord2.writeTimeoutNs.Store(int64(40 * time.Millisecond))
	if _, err := coord2.Write([]byte("hello-partial")); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("expected os.ErrDeadlineExceeded on partial write, got %v", err)
	}
	partialStream.mu.Lock()
	wasClosed := partialStream.closed && partialStream.canceled
	partialStream.mu.Unlock()
	if !wasClosed {
		t.Fatal("expected partial frame write error to cancel and close stream leg")
	}
	_ = coord2.Close()
}

func TestInProcessPeerPTYControlDeniedSurfacingAndSafeRecovery(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Case 1: Active remote controller (ControllerID != 0) -> surface control_denied via meta event,
	// rate-limit identical repeats, clear on presence_update controller grant, NEVER auto-claim.
	s1 := newFakePeerPTYStream()
	var claimed1 atomic.Int32
	go func() {
		for {
			ft, payload, err := netd.ReadPTYFrame(s1.clientToServerR)
			if err != nil {
				return
			}
			if ft == proto.PTYFrameControl {
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
					claimed1.Add(1)
				}
			}
		}
	}()

	coord1 := newInProcessPeerPTYCoordinator(ctx, &MeshMobileEngine{}, "peer-1", "mpty-cd-1", 100, 30, "xterm-256color", s1, proto.LinkDirect, nil, nil)
	ts1 := NewTerminalSession(coord1.Write, coord1.Resize, coord1.Close)
	bm := &BridgeManager{}
	th := &terminalHandle{ctx: ctx, cancel: cancel, termSess: ts1}
	th.cond = sync.NewCond(&th.mu)
	ts1.SetOnControlDenied(func(ctrl proto.PTYControlPayload) {
		th.pushMeta(TerminalMetaEvent{
			State: "control_denied",
			Error: formatPTYControlDeniedError(ctrl),
		})
		ts1.Wake()
	})
	handle := bm.nextID.Add(1)
	bm.terminals.Store(handle, th)
	coord1.start(ts1)
	defer bm.CloseTerminal(handle)

	srvFW1 := netd.NewPTYFrameWriter(s1.serverToClientW)
	deniedPayload := proto.PTYControlPayload{
		Action:               proto.PTYControlDenied,
		ControllerID:         42,
		ControllerDeviceName: "iPhone 16",
		Reason:               "session write control is held by another attachment",
		YourRole:             proto.PTYRoleObserver,
	}
	// Send twice rapidly -> second identical denial must be rate-limited.
	if err := srvFW1.WriteControl(deniedPayload); err != nil {
		t.Fatalf("WriteControl denied #1: %v", err)
	}
	if err := srvFW1.WriteControl(deniedPayload); err != nil {
		t.Fatalf("WriteControl denied #2: %v", err)
	}

	kind, _, metaJSON := bm.ReadTerminal(handle, 1000)
	if kind != 2 {
		t.Fatalf("expected control_denied meta event (kind=2), got kind=%d", kind)
	}
	var ev TerminalMetaEvent
	if err := json.Unmarshal([]byte(metaJSON), &ev); err != nil {
		t.Fatalf("unmarshal meta: %v", err)
	}
	if ev.State != "control_denied" || !strings.Contains(ev.Error, "iPhone 16") {
		t.Fatalf("unexpected control_denied event: %+v", ev)
	}
	if kDup, _, _ := bm.ReadTerminal(handle, 50); kDup != 0 {
		t.Fatalf("expected duplicate identical control_denied to be rate-limited, got kind=%d", kDup)
	}
	if last, ok := ts1.LastControlDenied(); !ok || last.ControllerID != 42 {
		t.Fatalf("expected LastControlDenied controllerID=42, got ok=%v payload=%+v", ok, last)
	}
	if claimed1.Load() != 0 {
		t.Fatalf("must NOT auto-claim control when another attachment holds it (claims=%d)", claimed1.Load())
	}

	// Presence update promoting this client to controller clears LastControlDenied.
	if err := srvFW1.WriteControl(proto.PTYControlPayload{
		Action:   proto.PTYControlPresenceUpdate,
		YourRole: proto.PTYRoleController,
	}); err != nil {
		t.Fatalf("WriteControl presence_update: %v", err)
	}
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if _, ok := ts1.LastControlDenied(); !ok {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if _, ok := ts1.LastControlDenied(); ok {
		t.Fatal("expected LastControlDenied cleared after presence_update controller promotion")
	}

	// Case 2: No active controller (ControllerID == 0) on interactive attachment -> sends single claim_control.
	s2 := newFakePeerPTYStream()
	claimCh := make(chan proto.PTYControlPayload, 4)
	go func() {
		for {
			ft, payload, err := netd.ReadPTYFrame(s2.clientToServerR)
			if err != nil {
				return
			}
			if ft == proto.PTYFrameControl {
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
					claimCh <- ctrl
				}
			}
		}
	}()
	coord2 := newInProcessPeerPTYCoordinator(ctx, &MeshMobileEngine{}, "peer-2", "mpty-cd-2", 120, 40, "xterm-256color", s2, proto.LinkDirect, nil, nil)
	ts2 := NewTerminalSession(coord2.Write, coord2.Resize, coord2.Close)
	coord2.start(ts2)
	defer ts2.Close()

	srvFW2 := netd.NewPTYFrameWriter(s2.serverToClientW)
	orphanDenied := proto.PTYControlPayload{
		Action:       proto.PTYControlDenied,
		ControllerID: 0,
		Reason:       "attachment is in observer mode; send claim_control to write",
		YourRole:     proto.PTYRoleObserver,
	}
	_ = srvFW2.WriteControl(orphanDenied)
	_ = srvFW2.WriteControl(orphanDenied)
	select {
	case claim := <-claimCh:
		if claim.Cols != 120 || claim.Rows != 40 {
			t.Fatalf("unexpected claim_control dims: %+v", claim)
		}
	case <-time.After(time.Second):
		t.Fatal("expected interactive attachment to auto-send claim_control when ControllerID==0")
	}
	time.Sleep(40 * time.Millisecond)
	if len(claimCh) != 0 {
		t.Fatalf("expected at most one auto-claim per attachment gen, got extra %d", len(claimCh))
	}

	// Case 3: Read-only observe mode must NEVER auto-claim even when ControllerID == 0.
	s3 := newFakePeerPTYStream()
	var claimed3 atomic.Int32
	go func() {
		for {
			ft, payload, err := netd.ReadPTYFrame(s3.clientToServerR)
			if err != nil {
				return
			}
			if ft == proto.PTYFrameControl {
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
					claimed3.Add(1)
				}
			}
		}
	}()
	coord3 := newInProcessPeerPTYCoordinator(ctx, &MeshMobileEngine{}, "peer-3", "mpty-cd-3", 80, 24, "xterm-256color", s3, proto.LinkDirect, nil, nil)
	coord3.attachMode = proto.PTYAttachObserve
	ts3 := NewTerminalSession(coord3.Write, coord3.Resize, coord3.Close)
	coord3.start(ts3)
	defer ts3.Close()

	_ = netd.NewPTYFrameWriter(s3.serverToClientW).WriteControl(orphanDenied)
	time.Sleep(60 * time.Millisecond)
	if claimed3.Load() != 0 {
		t.Fatalf("read-only observer must NEVER send claim_control, got %d", claimed3.Load())
	}
}
