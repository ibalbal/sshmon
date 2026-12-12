package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"

	"github.com/quic-go/quic-go"
)

func TestResumableFullDuplexSmallWindowNoDeadlockAndCleanHalfClose(t *testing.T) {
	// Exercise ResumableClientStream.runSingleLeg paired directly with resumableSession.serveAttachment
	// using a tiny 16 KiB ring while transferring 256 KiB (16x full window) concurrently in both
	// directions plus clean half-close -> ResumableFrameClose teardown.
	const (
		smallRing = 16 * 1024
		totalDir  = 256 * 1024
	)
	clientSend := make([]byte, totalDir)
	serverSend := make([]byte, totalDir)
	for i := range clientSend {
		clientSend[i] = byte((i*37 + 11) & 0xFF)
		serverSend[i] = byte((i*19 + 3) & 0xFF)
	}

	mgr := newResumableSessionManager()
	mgr.ringCap = smallRing
	defer mgr.CloseAll()

	backendCli, rawBackendSrv := testkit.NewDuplexPipePair()
	backendSrv := &testkit.HalfCloseDuplexPipe{DuplexPipeConn: rawBackendSrv}
	defer backendCli.Close()
	defer backendSrv.Close()

	sess, err := mgr.registerNew("fd-small-win", proto.StreamLocalPort, 8080, testkit.MustGenTestPubKey(t), "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	srvQS := newBlockingWriteQUICStream(c2sR, s2cW, 0)
	cliQS := newBlockingWriteQUICStream(s2cR, c2sW, 0)
	srvBS := newInboundPeerStream(srvQS, proto.StreamLocalPort, proto.RouteMeshDirect)
	cliBS := NewBufferedStream(cliQS)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, srvBS, 0, false, proto.RouteMeshDirect)
	}()

	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(cliBS.br, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	leg := &trackedStream{BufferedStream: cliBS}
	cs := &ResumableClientStream{
		daemon:    &Daemon{ctx: ctx},
		peerID:    "peer-b",
		sessionID: "fd-small-win",
		txRing:    newSlidingByteRing(smallRing),
		txWakeCh:  make(chan struct{}, 1),
		activeLeg: leg,
		closedCh:  make(chan struct{}),
		doneCh:    make(chan struct{}),
	}
	legDone := make(chan struct{})
	go func() {
		defer close(legDone)
		cs.runSingleLeg(leg, openResp)
	}()

	errCh := make(chan error, 4)
	go func() {
		for off := 0; off < len(serverSend); off += 2048 {
			end := min(off+2048, len(serverSend))
			if _, werr := backendCli.Write(serverSend[off:end]); werr != nil {
				errCh <- fmt.Errorf("backend write: %w", werr)
				return
			}
		}
		_ = backendCli.CloseSend()
		errCh <- nil
	}()
	go func() {
		got, rerr := io.ReadAll(backendCli)
		if rerr != nil {
			errCh <- fmt.Errorf("backend read: %w", rerr)
			return
		}
		if !bytes.Equal(got, clientSend) {
			errCh <- fmt.Errorf("backend received mismatch: len=%d want=%d", len(got), len(clientSend))
			return
		}
		errCh <- nil
	}()
	go func() {
		for off := 0; off < len(clientSend); off += 1536 {
			end := min(off+1536, len(clientSend))
			if _, werr := cs.Write(clientSend[off:end]); werr != nil {
				errCh <- fmt.Errorf("client write: %w", werr)
				return
			}
		}
		_ = cs.CloseWrite()
		errCh <- nil
	}()
	go func() {
		got, rerr := io.ReadAll(cs)
		if rerr != nil {
			errCh <- fmt.Errorf("client read: %w", rerr)
			return
		}
		if !bytes.Equal(got, serverSend) {
			errCh <- fmt.Errorf("client received mismatch: len=%d want=%d", len(got), len(serverSend))
			return
		}
		errCh <- nil
	}()

	for i := 0; i < 4; i++ {
		select {
		case e := <-errCh:
			if e != nil {
				t.Fatal(e)
			}
		case <-time.After(8 * time.Second):
			t.Fatalf("full-duplex transfer deadlocked on small 16 KiB window (completed %d/4 goroutines)", i)
		}
	}

	_ = cs.Close()
	select {
	case <-legDone:
	case <-time.After(3 * time.Second):
		t.Fatal("client runSingleLeg did not terminate cleanly")
	}
	select {
	case <-serveDone:
	case <-time.After(3 * time.Second):
		t.Fatal("server serveAttachment did not terminate cleanly")
	}
	testkit.WaitForCondition(t, 2*time.Second, "resumable session cleaned up from manager", func() bool {
		return mgr.ActiveCount() == 0
	})
}

func TestResumableClientStreamAckCoalescingDataPriorityAndWakeRace(t *testing.T) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sR.Close()
	defer s2cW.Close()

	qs := newBlockingWriteQUICStream(s2cR, c2sW, 0)
	leg := &trackedStream{BufferedStream: NewBufferedStream(qs)}

	dCtx, dCancel := context.WithCancel(context.Background())
	defer dCancel()
	cs := &ResumableClientStream{
		daemon:    &Daemon{ctx: dCtx},
		peerID:    "peer-b",
		sessionID: "rs-unit-1",
		txRing:    newSlidingByteRing(resumableRingCapacity),
		txWakeCh:  make(chan struct{}, 1),
		activeLeg: leg,
		closedCh:  make(chan struct{}),
		doneCh:    make(chan struct{}),
	}

	legDone := make(chan struct{})
	go func() {
		defer close(legDone)
		cs.runSingleLeg(leg, proto.StreamOpenResponse{OK: true, Resumable: true})
	}()

	srvFW := frame.NewWriter(s2cW)
	srvFrames := make(chan resumableWireFrame, 128)
	go func() {
		br := bufio.NewReader(c2sR)
		for {
			ft, payload, err := frame.Read(br)
			if err != nil {
				return
			}
			srvFrames <- resumableWireFrame{ft: ft, payload: append([]byte(nil), payload...), at: time.Now()}
		}
	}()

	// 1. Rapidly receive & Read() 8 tiny frames: must coalesce into <=2 ACKs (typically 1), never 8!
	readBuf := make([]byte, 64)
	for i := 0; i < 8; i++ {
		if err := srvFW.WriteFrame(proto.ResumableFrameData, []byte{'x'}); err != nil {
			t.Fatalf("srv write %d: %v", i, err)
		}
		if _, err := io.ReadFull(cs, readBuf[:1]); err != nil {
			t.Fatalf("client Read %d: %v", i, err)
		}
	}
	var ackCount int
	var lastAck uint64
	for lastAck < 8 {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				ackCount++
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client coalesced ack=8 (got %d count=%d)", lastAck, ackCount)
		}
	}
	if ackCount > 2 {
		t.Fatalf("expected 8 rapid client reads coalesced into <=2 ACKs, got %d", ackCount)
	}

	// 2. Small Read() + immediate Write(): outbound ResumableFrameData must beat non-urgent ACK.
	if err := srvFW.WriteFrame(proto.ResumableFrameData, []byte("ok")); err != nil {
		t.Fatalf("srv write ok: %v", err)
	}
	if _, err := io.ReadFull(cs, readBuf[:2]); err != nil {
		t.Fatalf("client Read ok: %v", err)
	}
	if _, err := cs.Write([]byte("KEYSTROKE")); err != nil {
		t.Fatalf("client Write: %v", err)
	}
	select {
	case fr := <-srvFrames:
		if fr.ft != proto.ResumableFrameData || string(fr.payload) != "KEYSTROKE" {
			t.Fatalf("expected client Data before delayed ACK, got ft=%d payload=%q", fr.ft, fr.payload)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for client KEYSTROKE frame")
	}
	for lastAck < 10 {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client ack=10 (got %d)", lastAck)
		}
	}

	// 3. Urgent window-threshold ACK after consuming >= resumableAckThreshold bytes.
	chunk := bytes.Repeat([]byte("D"), resumableMaxFrameChunk)
	go func() {
		_ = srvFW.WriteFrame(proto.ResumableFrameData, chunk)
		_ = srvFW.WriteFrame(proto.ResumableFrameData, chunk)
	}()
	sink := make([]byte, 2*len(chunk))
	if _, err := io.ReadFull(cs, sink); err != nil {
		t.Fatalf("client ReadFull bulk: %v", err)
	}
	wantAck := uint64(10 + len(sink))
	for lastAck < wantAck {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client urgent ack=%d (got %d)", wantAck, lastAck)
		}
	}

	// 4. Verify lazy readWakeCh deadline wakeup + clean Close teardown.
	_ = cs.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
	if _, rerr := cs.Read(readBuf[:1]); !errors.Is(rerr, os.ErrDeadlineExceeded) {
		t.Fatalf("expected ErrDeadlineExceeded, got %v", rerr)
	}
	_ = cs.Close()
	select {
	case <-legDone:
	case <-time.After(2 * time.Second):
		t.Fatal("runSingleLeg did not exit after Close")
	}
}

func TestResumableSessionRXCtrlCNotBlockedByStalledTX(t *testing.T) {
	mgr := newResumableSessionManager()
	defer mgr.CloseAll()

	backendCli, backendSrv := testkit.NewDuplexPipePair()
	defer backendCli.Close()
	defer backendSrv.Close()

	ownerPub := testkit.MustGenTestPubKey(t)
	sess, err := mgr.registerNew("ctrlc-sess", proto.StreamHostSSH, 0, ownerPub, "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	// Block outbound Write once a 32 KiB ResumableFrameData frame starts writing (simulates stalled QUIC stream holding fw.mu).
	qs := newBlockingWriteQUICStream(c2sR, s2cW, resumableMaxFrameChunk)
	bs := newInboundPeerStream(qs, proto.StreamHostSSH, proto.RouteMeshDirect)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, bs, 0, false, proto.RouteMeshDirect)
	}()

	s2cBR := bufio.NewReader(s2cR)
	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(s2cBR, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	// Feed 32 KiB from backend so server TX enters and blocks inside WriteFrame(ResumableFrameData).
	bigChunk := bytes.Repeat([]byte("X"), resumableMaxFrameChunk)
	go func() {
		_, _ = backendCli.Write(bigChunk)
	}()

	select {
	case <-qs.writeStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for server TX to block on 32 KiB write")
	}

	// While server TX is blocked mid-Write, send keystrokes + Ctrl-C (\x03) inbound!
	clientFW := frame.NewWriter(c2sW)
	ctrlReceived := make(chan []byte, 1)
	go func() {
		buf := make([]byte, 4)
		_, rerr := io.ReadFull(backendCli, buf)
		if rerr == nil {
			ctrlReceived <- buf
		}
	}()

	if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte("ab\x03\n")); err != nil {
		t.Fatalf("write Ctrl-C frame: %v", err)
	}
	select {
	case got := <-ctrlReceived:
		if string(got) != "ab\x03\n" {
			t.Fatalf("unexpected backend bytes: %q", got)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("inbound Ctrl-C stalled behind blocked outbound 32 KiB write!")
	}

	// Release outbound TX and verify the 32 KiB frame + coalesced ACK arrive cleanly.
	close(qs.releaseWrite)
	gotData := 0
	var gotAck uint64
	readDone := make(chan error, 1)
	go func() {
		for gotData < len(bigChunk) || gotAck < 4 {
			ft, payload, rerr := frame.Read(s2cBR)
			if rerr != nil {
				readDone <- rerr
				return
			}
			switch ft {
			case proto.ResumableFrameData:
				gotData += len(payload)
			case proto.ResumableFrameAck:
				if len(payload) >= 8 {
					gotAck = binary.BigEndian.Uint64(payload[:8])
				}
			}
		}
		readDone <- nil
	}()
	select {
	case rerr := <-readDone:
		if rerr != nil {
			t.Fatalf("drain after unblock: %v", rerr)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for unblocked TX data/ACK (gotData=%d gotAck=%d)", gotData, gotAck)
	}

	_ = clientFW.WriteFrame(proto.ResumableFrameClose, nil)
	select {
	case <-serveDone:
	case <-time.After(2 * time.Second):
		t.Fatal("serveAttachment did not exit cleanly")
	}
}

func TestResumableSessionAckCoalescingDataPriorityAndWindowThreshold(t *testing.T) {
	if resumableRingCapacity != 1024*1024 {
		t.Fatalf("expected resumableRingCapacity=1MiB, got %d", resumableRingCapacity)
	}
	if got := resumableAckWindowThreshold(8 * 1024); got != 2*1024 {
		t.Fatalf("expected small ring ack threshold 2048, got %d", got)
	}
	if got := resumableAckWindowThreshold(resumableRingCapacity); got != resumableAckThreshold {
		t.Fatalf("expected default ring ack threshold %d, got %d", resumableAckThreshold, got)
	}

	mgr := newResumableSessionManager()
	defer mgr.CloseAll()

	backendCli, backendSrv := testkit.NewDuplexPipePair()
	defer backendCli.Close()
	defer backendSrv.Close()

	// Drain backend inbound bytes asynchronously and track total.
	var backendGot atomic.Int64
	go func() {
		buf := make([]byte, 32*1024)
		for {
			n, err := backendCli.Read(buf)
			if n > 0 {
				backendGot.Add(int64(n))
			}
			if err != nil {
				return
			}
		}
	}()

	sess, err := mgr.registerNew("coal-sess", proto.StreamHostSSH, 0, testkit.MustGenTestPubKey(t), "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	qs := newBlockingWriteQUICStream(c2sR, s2cW, 0)
	bs := newInboundPeerStream(qs, proto.StreamHostSSH, proto.RouteMeshDirect)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, bs, 0, false, proto.RouteMeshDirect)
	}()

	s2cBR := bufio.NewReader(s2cR)
	var openResp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(s2cBR, frame.MaxHeaderLine, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	framesCh := make(chan resumableWireFrame, 128)
	go func() {
		for {
			ft, payload, rerr := frame.Read(s2cBR)
			if rerr != nil {
				return
			}
			cp := append([]byte(nil), payload...)
			framesCh <- resumableWireFrame{ft: ft, payload: cp, at: time.Now()}
		}
	}()

	clientFW := frame.NewWriter(c2sW)

	// 1. Send 10 rapid 1-byte keystrokes: must coalesce into 1 (at most 2 under heavy -race jitter) ACKs instead of 10!
	for i := 0; i < 10; i++ {
		if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte{'a' + byte(i)}); err != nil {
			t.Fatalf("write key %d: %v", i, err)
		}
	}
	var ackCount int
	var lastAck uint64
	deadline := time.After(2 * time.Second)
	for lastAck < 10 {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				ackCount++
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-deadline:
			t.Fatalf("timed out waiting for coalesced ack=10 (got lastAck=%d count=%d)", lastAck, ackCount)
		}
	}
	if ackCount > 2 {
		t.Fatalf("expected 10 rapid keystrokes coalesced into <=2 ACKs (typically 1), got %d ACKs", ackCount)
	}

	// 2. Send a small inbound frame AND immediately produce outbound backend data:
	//    outbound ResumableFrameData must go ahead of the non-urgent delayed ACK!
	if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte("hi")); err != nil {
		t.Fatalf("write hi: %v", err)
	}
	if _, err := backendCli.Write([]byte("ECHO_FIRST")); err != nil {
		t.Fatalf("backend write: %v", err)
	}
	select {
	case first := <-framesCh:
		if first.ft != proto.ResumableFrameData || string(first.payload) != "ECHO_FIRST" {
			t.Fatalf("expected outbound Data prioritized ahead of non-urgent ACK, got ft=%d payload=%q", first.ft, first.payload)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for outbound Data frame")
	}
	// Drain delayed ACK for offset 12.
	for lastAck < 12 {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for delayed ack=12, got %d", lastAck)
		}
	}

	// 3. Urgent window threshold: sending resumableAckThreshold bytes triggers immediate ACK without waiting for full delay.
	bulk := bytes.Repeat([]byte("B"), resumableMaxFrameChunk)
	sent := uint64(12)
	start := time.Now()
	for sent < 12+resumableAckThreshold {
		if err := clientFW.WriteFrame(proto.ResumableFrameData, bulk); err != nil {
			t.Fatalf("write bulk: %v", err)
		}
		sent += uint64(len(bulk))
	}
	for lastAck < sent {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for urgent ack=%d, got %d", sent, lastAck)
		}
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("urgent window-threshold ACK took too long: %v", elapsed)
	}

	_ = clientFW.WriteFrame(proto.ResumableFrameClose, nil)
	<-serveDone
}

type blockingWriteQUICStream struct {
	quic.Stream
	r io.ReadCloser
	w io.WriteCloser

	blockWriteOnce sync.Once
	blockThreshold int
	writeStarted   chan struct{}
	releaseWrite   chan struct{}
	closeOnce      sync.Once
}

func newBlockingWriteQUICStream(r io.ReadCloser, w io.WriteCloser, blockThreshold int) *blockingWriteQUICStream {
	return &blockingWriteQUICStream{
		r:              r,
		w:              w,
		blockThreshold: blockThreshold,
		writeStarted:   make(chan struct{}),
		releaseWrite:   make(chan struct{}),
	}
}

func (s *blockingWriteQUICStream) Read(p []byte) (int, error) {
	return s.r.Read(p)
}

func (s *blockingWriteQUICStream) Write(p []byte) (int, error) {
	if s.blockThreshold > 0 && len(p) >= s.blockThreshold {
		s.blockWriteOnce.Do(func() {
			close(s.writeStarted)
			<-s.releaseWrite
		})
	}
	return s.w.Write(p)
}

func (s *blockingWriteQUICStream) Close() error {
	s.closeOnce.Do(func() {
		select {
		case <-s.releaseWrite:
		default:
			close(s.releaseWrite)
		}
		_ = s.w.Close()
		_ = s.r.Close()
	})
	return nil
}

func (s *blockingWriteQUICStream) CancelRead(_ quic.StreamErrorCode) {
	_ = s.r.Close()
}

func (s *blockingWriteQUICStream) CancelWrite(_ quic.StreamErrorCode) {
	_ = s.Close()
}

func (s *blockingWriteQUICStream) SetDeadline(_ time.Time) error { return nil }

func (s *blockingWriteQUICStream) SetReadDeadline(_ time.Time) error { return nil }

func (s *blockingWriteQUICStream) SetWriteDeadline(_ time.Time) error { return nil }

type resumableWireFrame struct {
	ft      byte
	payload []byte
	at      time.Time
}
