package netd

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"path/filepath"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/ptyhost"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"

	"github.com/quic-go/quic-go"
)

func TestPTYCtrlPolicyGateAndWireRoundtrip(t *testing.T) {
	// Self-policy and SandboxInProcess enforcement for StreamPeerPTYCtrl.
	if err := checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: false}, proto.StreamPeerPTYCtrl); err == nil {
		t.Fatal("expected StreamPeerPTYCtrl blocked when AllowHostPTY=false")
	}
	if err := checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: true}, proto.StreamPeerPTYCtrl); err != nil {
		t.Fatalf("expected StreamPeerPTYCtrl allowed when AllowHostPTY=true, got %v", err)
	}

	dSandbox := &Daemon{cfg: Config{SandboxInProcess: true}}
	if err := dSandbox.checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: true}, proto.StreamPeerPTYCtrl); err == nil {
		t.Fatal("expected StreamPeerPTYCtrl blocked in SandboxInProcess mode")
	}

	// Wire-level serveInboundPTYCtrl over in-memory net.Pipe (zero loopback sockets).
	d, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(t.TempDir(), "state"), UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()
	owner := proto.UserInfo{ID: "u-wire", Username: "alice", Role: proto.RoleUser}
	d.SetOwnerUserForTest(owner)
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: true, SubnetPolicy: proto.SubnetPolicy{Mode: proto.SubnetNone}}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	d.ptyManager = ptyhost.NewHost(ptyhost.WithStarter(func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return testkit.NewFakePTYHandle(), nil
	}))

	callerPub := testkit.MustGenTestPubKey(t)
	d.UpsertPeer(proto.NodeInfo{
		ID:          "peer-alice-mac",
		OwnerUserID: owner.ID,
		Name:        "Alice Mac",
		PublicKey:   base64.StdEncoding.EncodeToString(callerPub),
	})

	cli, srv := net.Pipe()
	defer cli.Close()
	rec := &recordingCancelQUICStream{Conn: srv}
	bs := newInboundPeerStream(rec, proto.StreamPeerPTYCtrl, proto.RouteMeshDirect)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan struct{})
	go func() {
		defer close(done)
		d.serveInboundPTYCtrl(ctx, bs, callerPub, proto.StreamOpenRequest{Kind: proto.StreamPeerPTYCtrl, ControlProtocol: proto.PeerControlProtocolVersion}, nil, proto.RouteMeshDirect)
	}()

	br := bufio.NewReader(cli)
	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: err=%v resp=%+v", err, openResp)
	}

	if err := frame.WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "wire-1"}); err != nil {
		t.Fatalf("write create: %v", err)
	}
	var crResp proto.PTYCtrlResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &crResp); err != nil || !crResp.OK || crResp.Session == nil || crResp.Session.SessionID != "wire-1" {
		t.Fatalf("create resp: err=%v resp=%+v", err, crResp)
	}

	if err := frame.WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions}); err != nil {
		t.Fatalf("write list: %v", err)
	}
	var lsResp proto.PTYCtrlResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &lsResp); err != nil || !lsResp.OK || len(lsResp.Sessions) != 1 {
		t.Fatalf("list resp: err=%v resp=%+v", err, lsResp)
	}

	if err := frame.WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "wire-1"}); err != nil {
		t.Fatalf("write terminate: %v", err)
	}
	var tmResp proto.PTYCtrlResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &tmResp); err != nil || !tmResp.OK {
		t.Fatalf("terminate resp: err=%v resp=%+v", err, tmResp)
	}

	_ = cli.Close()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("serveInboundPTYCtrl did not exit after client close")
	}
}

func TestPTYCtrlGrantMaxSessionsAndExpiryAndRingCap(t *testing.T) {
	mgr, _, _, _ := newStubPTYHost(0, ptyhost.WithGrantRingBudget(4*1024*1024)) // 4 MiB per-grant cap for lean -race test
	defer mgr.CloseAll()

	futureExp := time.Now().Add(time.Hour).Unix()
	guest := ptyhost.Caller{
		Pub:            testkit.MustGenTestPubKey(t),
		UserID:         "u-guest",
		GrantID:        "grant-capped",
		ShareID:        "share-capped",
		MaxSessions:    2,
		GrantExpiresAt: futureExp,
		IsGuest:        true,
	}

	if r := mgr.HandleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-1"}); !r.OK {
		t.Fatalf("g-1 create failed: %+v", r)
	}
	if r := mgr.HandleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-2"}); !r.OK {
		t.Fatalf("g-2 create failed: %+v", r)
	}
	if r := mgr.HandleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-3"}); r.OK || !strings.Contains(r.Error, "maxSessions") {
		t.Fatalf("expected maxSessions rejection on 3rd grant session, got %+v", r)
	}

	// Host owner is unaffected by guest's MaxSessions cap.
	owner := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-owner"}
	if r := mgr.HandleCtrlRequest(owner, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "owner-1"}); !r.OK {
		t.Fatalf("owner create failed: %+v", r)
	}

	// Per-grant ring budget rejects a single grant trying to exhaust host memory even when MaxSessions == 0.
	unlimGuest := ptyhost.Caller{
		Pub:            testkit.MustGenTestPubKey(t),
		UserID:         "u-guest2",
		GrantID:        "grant-ring",
		ShareID:        "share-ring",
		MaxSessions:    0,
		GrantExpiresAt: futureExp,
		IsGuest:        true,
	}
	if r := mgr.HandleCtrlRequest(unlimGuest, proto.PTYCtrlRequest{
		Action: proto.PTYCtrlCreateSession, SessionID: "gr-1", RingCapacityBytes: 4 * 1024 * 1024,
	}); !r.OK {
		t.Fatalf("gr-1 create failed: %+v", r)
	}
	if r := mgr.HandleCtrlRequest(unlimGuest, proto.PTYCtrlRequest{
		Action: proto.PTYCtrlCreateSession, SessionID: "gr-2",
	}); r.OK || !strings.Contains(r.Error, "grant PTY ring buffer memory budget exceeded") {
		t.Fatalf("expected grant ring budget rejection, got %+v", r)
	}

	// Wire-level serveInboundPTYCtrl rejects requests once GrantTicket expires mid-stream.
	d, err := NewDaemon(t.Context(), Config{StateDir: filepath.Join(t.TempDir(), "state"), UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: true, SubnetPolicy: proto.SubnetPolicy{Mode: proto.SubnetNone}}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	d.ptyManager = ptyhost.NewHost(ptyhost.WithStarter(func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		return testkit.NewFakePTYHandle(), nil
	}))

	cli, srv := net.Pipe()
	defer cli.Close()
	recorder := &recordingCancelQUICStream{Conn: srv}
	bs := newInboundPeerStream(recorder, proto.StreamPeerPTYCtrl, proto.RouteMeshDirect)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	expiringTicket := &proto.GrantTicketPayload{
		GrantID:       "grant-exp",
		ShareCodeID:   "share-exp",
		GranteeUserID: "u-exp",
		MaxSessions:   1,
		ExpiresAt:     time.Now().Unix() + 2,
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		d.serveInboundPTYCtrl(ctx, bs, guest.Pub, proto.StreamOpenRequest{Kind: proto.StreamPeerPTYCtrl, ControlProtocol: proto.PeerControlProtocolVersion}, expiringTicket, proto.RouteMeshDirect)
	}()
	br := bufio.NewReader(cli)
	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: err=%v resp=%+v", err, openResp)
	}
	_ = cli.SetReadDeadline(time.Unix(expiringTicket.ExpiresAt, 0).Add(time.Second))
	if _, err := br.ReadByte(); err != io.EOF {
		t.Fatalf("read after PTY control ticket expiry = %v, want EOF from reset", err)
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("serveInboundPTYCtrl did not exit after ticket expiry")
	}
	code := quic.StreamErrorCode(proto.DenyExpired.StreamErrorCode())
	assertStreamCancelCodes(t, recorder, []quic.StreamErrorCode{code}, []quic.StreamErrorCode{code})
}

func TestMultiAttachQUICBufferedStreamTeardownNoLeak(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYHost(4096)
	defer mgr.CloseAll()

	mac := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-q", NodeID: "mac", ClientInstanceID: "m1", DeviceName: "Mac"}
	ios := ptyhost.Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-q", NodeID: "ios", ClientInstanceID: "i1", DeviceName: "iPhone"}

	// (a) PTYFrameExit returns cleanly without hanging <-inDone when peer has not closed its write half,
	//     and does NOT call CancelWrite or expire write deadline before clean FIN.
	sess1, _, err := mgr.GetOrCreate("quic-exit", mac, ptyhost.CreateOptions{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("create quic-exit: %v", err)
	}
	mu.Lock()
	fake1 := (*handles)[0]
	mu.Unlock()

	cli1, srv1 := newHalfCloseQUICStreamPair()
	defer cli1.Close()
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		sess1.AttachWithCaller(context.Background(), NewBufferedStream(srv1), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "quic-exit", Cols: 80, Rows: 24, ClientInstanceID: "m1",
		}, proto.RouteMeshDirect, false)
	}()

	br1 := bufio.NewReader(cli1)
	var r1 proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br1, frame.MaxHeaderLine, &r1); err != nil || !r1.OK {
		t.Fatalf("openResp1: err=%v resp=%+v", err, r1)
	}
	fake1.Finish(0)
	ft, payload, err := frame.Read(br1)
	if err != nil || ft != proto.PTYFrameControl {
		t.Fatalf("expected initial outputSize control, got ft=%d payload=%q err=%v", ft, payload, err)
	}
	var initSize proto.PTYOutputSizePayload
	if err := json.Unmarshal(payload, &initSize); err != nil || initSize.Cols != 80 || initSize.Rows != 24 || initSize.AtOffset != 0 {
		t.Fatalf("unexpected initial outputSize: %q err=%v", payload, err)
	}
	ft, _, err = frame.Read(br1)
	if err != nil || ft != proto.PTYFrameExit {
		t.Fatalf("expected PTYFrameExit, got ft=%d err=%v", ft, err)
	}
	// Notice cli1 is intentionally NOT closed yet (peer hasn't sent FIN)!
	select {
	case <-done1:
	case <-time.After(2 * time.Second):
		t.Fatal("attachWithCaller leaked <-inDone on real QUIC half-close semantics after PTYFrameExit")
	}
	srv1.mu.Lock()
	if len(srv1.readCodes) != 1 || srv1.readCodes[0] != 0 || len(srv1.writeCodes) != 0 || !srv1.writeDeadline.IsZero() {
		srv1.mu.Unlock()
		t.Fatalf("expected CancelRead(0) with zero CancelWrite and no expired write deadline on clean exit; read=%v write=%v dl=%v",
			srv1.readCodes, srv1.writeCodes, srv1.writeDeadline)
	}
	srv1.mu.Unlock()

	// (b) Flow-control-blocked observer sending PTYFrameDetach(9) unblocks <-outDone via SetWriteDeadline
	//     without calling CancelWrite, and hot-migration prevLeg kick unblocks both halves too.
	sess2, _, err := mgr.GetOrCreate("quic-stall", mac, ptyhost.CreateOptions{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("create quic-stall: %v", err)
	}
	mu.Lock()
	fake2 := (*handles)[1]
	mu.Unlock()

	macCli, macSrv := newHalfCloseQUICStreamPair()
	defer macCli.Close()
	macDone := make(chan struct{})
	go func() {
		defer close(macDone)
		sess2.AttachWithCaller(context.Background(), NewBufferedStream(macSrv), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "quic-stall", Cols: 80, Rows: 24, ClientInstanceID: "m1",
		}, proto.RouteMeshDirect, false)
	}()
	macBR := bufio.NewReader(macCli)
	var mr proto.StreamOpenResponse
	if err := frame.ReadJSONLine(macBR, frame.MaxHeaderLine, &mr); err != nil || !mr.OK {
		t.Fatalf("mac openResp: err=%v resp=%+v", err, mr)
	}

	obsCli, obsSrv := newHalfCloseQUICStreamPair()
	defer obsCli.Close()
	obsDone := make(chan struct{})
	go func() {
		defer close(obsDone)
		sess2.AttachWithCaller(context.Background(), NewBufferedStream(obsSrv), ios, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "quic-stall", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve, ClientInstanceID: "i1",
		}, proto.RouteMeshDirect, true)
	}()
	obsBR := bufio.NewReader(obsCli)
	var or proto.StreamOpenResponse
	if err := frame.ReadJSONLine(obsBR, frame.MaxHeaderLine, &or); err != nil || !or.OK {
		t.Fatalf("obs openResp: err=%v resp=%+v", err, or)
	}

	// Drain obs's initial presence_update so the synchronous io.Pipe is idle, then simulate a
	// QUIC send flow-control stall on observer stream right before PTY output.
	if _, _, rerr := frame.Read(obsBR); rerr != nil {
		t.Fatalf("obs initial presence_update: %v", rerr)
	}
	obsSrv.mu.Lock()
	obsSrv.writeBlocked = true
	obsSrv.mu.Unlock()
	go func() { _, _ = fake2.OutW.Write([]byte("STALL_TRIGGER")) }()
	select {
	case <-obsSrv.writeEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("observer pump never entered blocked Write")
	}

	if err := frame.NewWriter(obsCli).WriteDetach(); err != nil {
		t.Fatalf("obs WriteDetach: %v", err)
	}
	select {
	case <-obsDone:
	case <-time.After(2 * time.Second):
		t.Fatal("stalled observer leaked <-outDone after PTYFrameDetach on QUIC stream")
	}
	obsSrv.mu.Lock()
	if len(obsSrv.writeCodes) != 0 {
		obsSrv.mu.Unlock()
		t.Fatalf("expected clean detach without CancelWrite, got %v", obsSrv.writeCodes)
	}
	obsSrv.mu.Unlock()

	// (c) Hot-migration kick of flow-control-blocked prevLeg exits immediately.
	// First drain earlier presence/STALL_TRIGGER frames from macBR so mac's synchronous io.Pipe
	// write completes and the next Write hits the simulated QUIC flow-control block.
	sawDetachPres := false
	sawStallData := false
	for !sawDetachPres || !sawStallData {
		ft, payload, rerr := frame.Read(macBR)
		if rerr != nil {
			t.Fatalf("macBR drain: %v", rerr)
		}
		if ft == proto.PTYFrameControl {
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && ctrl.Type == proto.PTYControlPresenceUpdate && len(ctrl.Attachments) == 1 {
				sawDetachPres = true
			}
		} else if ft == proto.PTYFrameData && strings.Contains(string(payload), "STALL_TRIGGER") {
			sawStallData = true
		}
	}
	macSrv.mu.Lock()
	macSrv.writeBlocked = true
	macSrv.mu.Unlock()
	go func() { _, _ = fake2.OutW.Write([]byte("KICK_TRIGGER")) }()
	select {
	case <-macSrv.writeEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("mac pump never entered blocked Write")
	}
	macCli2, macSrv2 := newHalfCloseQUICStreamPair()
	defer macCli2.Close()
	macDone2 := make(chan struct{})
	go func() {
		defer close(macDone2)
		sess2.AttachWithCaller(context.Background(), NewBufferedStream(macSrv2), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, ControlProtocol: proto.PeerControlProtocolVersion, SessionID: "quic-stall", Cols: 80, Rows: 24, ClientInstanceID: "m1", ControlLease: mr.ControlLease,
		}, proto.RouteMeshDirect, true)
	}()
	macBR2 := bufio.NewReader(macCli2)
	var mr2 proto.StreamOpenResponse
	if err := frame.ReadJSONLine(macBR2, frame.MaxHeaderLine, &mr2); err != nil || !mr2.OK || mr2.Role != proto.PTYRoleController {
		t.Fatalf("mac2 openResp: err=%v resp=%+v", err, mr2)
	}
	select {
	case <-macDone:
	case <-time.After(2 * time.Second):
		t.Fatal("replaced prevLeg leaked goroutines on QUIC stream kick")
	}
	if err := frame.NewWriter(macCli2).WriteCloseRequest("req-mac2-close"); err != nil {
		t.Fatalf("mac2 WriteCloseRequest: %v", err)
	}
	for {
		ft, _, rerr := frame.Read(macBR2)
		if rerr != nil {
			t.Fatalf("mac2 read PTYFrameExit: %v", rerr)
		}
		if ft == proto.PTYFrameExit {
			break
		}
	}
	<-macDone2
}

// halfCloseQUICStream mimics real quic.Stream semantics: Close() only closes the send side (FIN)
// and neither unblocks ReceiveStream.Read nor aborts a SendStream.Write blocked on flow control
// until CancelRead or an expired SetWriteDeadline is invoked.
type halfCloseQUICStream struct {
	quic.Stream
	c2sR *io.PipeReader
	s2cW *io.PipeWriter

	mu            sync.Mutex
	readCodes     []quic.StreamErrorCode
	writeCodes    []quic.StreamErrorCode
	writeBlocked  bool
	writeEntered  chan struct{}
	writeUnblock  chan struct{}
	writeUnblOnce sync.Once
	writeDeadline time.Time
}

func newHalfCloseQUICStreamPair() (*testkit.DuplexPipeConn, *halfCloseQUICStream) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	cli := testkit.NewDuplexPipeConn(s2cR, c2sW)
	srv := &halfCloseQUICStream{
		c2sR:         c2sR,
		s2cW:         s2cW,
		writeEntered: make(chan struct{}),
		writeUnblock: make(chan struct{}),
	}
	return cli, srv
}

func (s *halfCloseQUICStream) Read(p []byte) (int, error) {
	return s.c2sR.Read(p)
}

func (s *halfCloseQUICStream) Write(p []byte) (int, error) {
	s.mu.Lock()
	blocked := s.writeBlocked
	dl := s.writeDeadline
	s.mu.Unlock()
	if !dl.IsZero() && !dl.After(time.Now()) {
		return 0, context.DeadlineExceeded
	}
	if blocked {
		select {
		case <-s.writeEntered:
		default:
			close(s.writeEntered)
		}
		<-s.writeUnblock
		return 0, context.DeadlineExceeded
	}
	return s.s2cW.Write(p)
}

// Close only sends FIN on s2cW (does NOT unblock c2sR.Read or flow-control-blocked Write).
func (s *halfCloseQUICStream) Close() error {
	return s.s2cW.Close()
}

func (s *halfCloseQUICStream) SetWriteDeadline(t time.Time) error {
	s.mu.Lock()
	s.writeDeadline = t
	s.mu.Unlock()
	if !t.IsZero() && !t.After(time.Now()) {
		s.writeUnblOnce.Do(func() { close(s.writeUnblock) })
	}
	return nil
}

func (s *halfCloseQUICStream) SetReadDeadline(_ time.Time) error { return nil }

func (s *halfCloseQUICStream) SetDeadline(_ time.Time) error { return nil }

func (s *halfCloseQUICStream) CancelRead(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.readCodes = append(s.readCodes, code)
	s.mu.Unlock()
	_ = s.c2sR.CloseWithError(io.ErrClosedPipe)
}

func (s *halfCloseQUICStream) CancelWrite(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.writeCodes = append(s.writeCodes, code)
	s.mu.Unlock()
	s.writeUnblOnce.Do(func() { close(s.writeUnblock) })
	_ = s.s2cW.CloseWithError(io.ErrClosedPipe)
}

// newStubPTYHost returns a Host whose sessions run on fake PTY handles, recording each handle
// and launch spec. ringCap <= 0 keeps the default ring size.
func newStubPTYHost(ringCap int, opts ...ptyhost.Option) (*ptyhost.Host, *sync.Mutex, *[]*testkit.FakePTYHandle, *[]ptyhost.LaunchSpec) {
	var mu sync.Mutex
	var handles []*testkit.FakePTYHandle
	var specs []ptyhost.LaunchSpec
	opts = append([]ptyhost.Option{ptyhost.WithRingCapacity(ringCap), ptyhost.WithStarter(func(_, _ uint16, spec ptyhost.LaunchSpec) (ptyhost.Handle, error) {
		f := testkit.NewFakePTYHandle()
		mu.Lock()
		handles = append(handles, f)
		specs = append(specs, spec)
		mu.Unlock()
		return f, nil
	})}, opts...)
	return ptyhost.NewHost(opts...), &mu, &handles, &specs
}
