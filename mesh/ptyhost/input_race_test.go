package ptyhost

import (
	"io"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

// M7(a): Host replaces shell while outbound backpressure stalls shellReplaced before reaching client.
func TestPTYInputDroppedWhileShellReplacedBlockedByOutputBackpressure(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	t.Cleanup(m.CloseAll)
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "bp-replace", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	var blockedStream *blockingWriteStream
	c := attachTestClientWithServerStream(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1"}, false, func(base *testkit.DuplexPipeConn) io.ReadWriteCloser {
		blockedStream = newBlockingWriteStream(base)
		return blockedStream
	})
	t.Cleanup(func() {
		blockedStream.unblock()
		handle.Terminate()
	})

	// Consume the immediate initial outputSize before arming the outbound
	// write barrier so the barrier deterministically stalls outputGeneration.
	readNextOutputSize(t, c, 80, 24, 0)
	blockedStream.arm()
	if !handle.push(1, "bp-chunk") {
		t.Fatal("failed to push G1 chunk")
	}
	waitSignal(t, blockedStream.blocked, "outbound pump write backpressure barrier")

	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	handle.setActiveGen(2)

	// Stale input arrives before shellReplaced can be written to client.
	// Writing a follow-up Ping on the synchronous io.Pipe proves inputData completed before unblocking.
	const stale = "stale-under-backpressure"
	if err := c.fw.WriteData([]byte(stale)); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	if got := handle.writtenFor(2); got != "" {
		t.Fatalf("stale input leaked to G2 while backpressured: %q", got)
	}

	blockedStream.unblock()

	readOutputGenFrame(t, c, 1, 0)
	if replaced := readControlType(t, c, proto.PTYControlShellReplaced); replaced.ShellGeneration != 2 {
		t.Fatalf("shellReplaced = %+v", replaced)
	}
	if drop := readControlType(t, c, proto.PTYControlInputDropped); drop.Bytes != len(stale) {
		t.Fatalf("inputDropped = %+v, want %d", drop, len(stale))
	}
	readControlType(t, c, "route")
	readPongBounded(t, c)
	readDataExactFrame(t, c, "bp-chunk")
	if got := handle.writtenFor(2); got != "" {
		t.Fatalf("stale input leaked to G2: %q", got)
	}

	if err := c.fw.WriteControlJSON(proto.PTYAckShellGenerationPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: 2}); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WriteData([]byte("resumed-g2")); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, c)
	if got := handle.writtenFor(2); got != "resumed-g2" {
		t.Fatalf("G2 written = %q, want resumed-g2", got)
	}
}

// M7(b): inputData reads writeGen and releases s.mu, pauses at deterministic barrier before
// WriteGeneration, shell replacement completes while paused, and barrier releases.
func TestPTYInputWriteGenerationBarrierRace(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	t.Cleanup(m.CloseAll)
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "writegen-race", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	c := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1"}, false)

	entered := make(chan struct{})
	release := make(chan struct{})
	releaseOnce := sync.OnceFunc(func() { close(release) })
	var enterOnce sync.Once
	handle.setBeforeWriteGen(func(gen uint64) {
		if gen == 1 {
			enterOnce.Do(func() {
				close(entered)
				select {
				case <-release:
				case <-handle.done:
				}
			})
		}
	})
	t.Cleanup(func() {
		releaseOnce()
		handle.Terminate()
	})

	// inputData reads writeGen=1 and releases s.mu, then pauses right before WriteGeneration runs.
	const raced = "raced-before-writegen"
	if err := c.fw.WriteData([]byte(raced)); err != nil {
		t.Fatal(err)
	}
	waitSignal(t, entered, "WriteGeneration barrier entry")

	// Complete shell replacement G1 -> G2 while inputData is paused outside s.mu.
	if gen, err := s.ReplaceShell(route); err != nil || gen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}
	handle.setActiveGen(2)
	if replaced := readControlType(t, c, proto.PTYControlShellReplaced); replaced.ShellGeneration != 2 {
		t.Fatalf("shellReplaced = %+v", replaced)
	}
	readControlType(t, c, "route")

	// Release WriteGeneration barrier -> stale gen 1 write is rejected, reported via inputDropped.
	releaseOnce()
	if drop := readControlType(t, c, proto.PTYControlInputDropped); drop.Bytes != len(raced) {
		t.Fatalf("inputDropped = %+v, want %d", drop, len(raced))
	}
	if handle.writtenFor(1) != "" || handle.writtenFor(2) != "" {
		t.Fatalf("raced input leaked: g1=%q g2=%q", handle.writtenFor(1), handle.writtenFor(2))
	}

	// ACK restores input to G2.
	if err := c.fw.WriteControlJSON(proto.PTYAckShellGenerationPayload{Type: proto.PTYControlAckShellGeneration, ShellGeneration: 2}); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WriteData([]byte("acked-after-race")); err != nil {
		t.Fatal(err)
	}
	if err := c.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, c)
	if got := handle.writtenFor(2); got != "acked-after-race" {
		t.Fatalf("G2 written = %q, want acked-after-race", got)
	}
}
