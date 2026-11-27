package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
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
			reattachCalls.Add(1)
			gotReattachReq = req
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
	if gotReattachReq.SessionID != sessionID {
		t.Fatalf("expected SessionID=%q, got %q", sessionID, gotReattachReq.SessionID)
	}
	if gotReattachReq.ResumeOffset != uint64(len(initialGreeting)) {
		t.Fatalf("expected ResumeOffset=%d, got %d", len(initialGreeting), gotReattachReq.ResumeOffset)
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
