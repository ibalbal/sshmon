package frame

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"

	"sshmon/mesh/proto"
)

func overflowReset(t *testing.T, base uint64, recovery int) []byte {
	t.Helper()
	raw, err := json.Marshal(proto.PTYControlPayload{
		Type: proto.PTYControlOverflowReset, BaseOffset: base, RecoveryBytes: recovery,
	})
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestOutputCursorSkipsRecoveryBytesAcrossFrames(t *testing.T) {
	c := NewOutputCursor(10)
	c.Observe(proto.PTYFrameData, []byte("abcd"))
	if got := c.Offset(); got != 14 {
		t.Fatalf("offset after data = %d, want 14", got)
	}
	c.Observe(proto.PTYFrameControl, overflowReset(t, 4096, 5))
	if got := c.Offset(); got != 4096 {
		t.Fatalf("offset after reset = %d, want 4096", got)
	}
	// Recovery sequence split over two frames, the second also carrying output.
	c.Observe(proto.PTYFrameData, []byte("RST"))
	c.Observe(proto.PTYFrameData, []byte("\x1b[real"))
	if got := c.Offset(); got != 4096+4 {
		t.Fatalf("offset after recovery = %d, want %d", got, 4096+4)
	}
	// A reset to an older base never moves the cursor back.
	c.Observe(proto.PTYFrameControl, overflowReset(t, 100, 0))
	c.Observe(proto.PTYFrameData, []byte("x"))
	if got := c.Offset(); got != 4101 {
		t.Fatalf("offset after stale reset = %d, want 4101", got)
	}
}

func TestOutputCursorIgnoresOtherControls(t *testing.T) {
	c := NewOutputCursor(0)
	c.Observe(proto.PTYFrameControl, []byte(`{"type":"route","route":{"kind":"direct"}}`))
	c.Observe(proto.PTYFrameControl, []byte(`not json`))
	c.Observe(proto.PTYFrameControl, []byte(`{"action":"overflow_reset","baseOffset":4096,"recoveryBytes":3}`))
	c.Observe(proto.PTYFramePong, nil)
	c.Observe(proto.PTYFrameData, []byte("ok"))
	if got := c.Offset(); got != 2 {
		t.Fatalf("offset = %d, want 2", got)
	}
	c.Set(7)
	if c.AlignTo(5) || c.Offset() != 7 || !c.AlignTo(9) || c.Offset() != 9 {
		t.Fatalf("Set/AlignTo = %d, want 9", c.Offset())
	}
}

func TestOutputCursorReattachClearsSkipButRouteDoesNot(t *testing.T) {
	c := NewOutputCursor(100)
	c.Observe(proto.PTYFrameControl, overflowReset(t, 200, 5))
	c.Observe(proto.PTYFrameData, []byte("RS")) // 2 of 5 recovery bytes consumed, 3 remain.
	if got := c.Offset(); got != 200 {
		t.Fatalf("offset mid-recovery = %d, want 200", got)
	}
	// Plain route update MUST NOT clear pending recovery skip.
	c.Observe(proto.PTYFrameControl, []byte(`{"type":"route","route":{"kind":"direct"}}`))
	c.Observe(proto.PTYFrameData, []byte("T")) // 3rd recovery byte still skipped.
	if got := c.Offset(); got != 200 {
		t.Fatalf("route cleared pending skip: offset = %d, want 200", got)
	}
	// In-stream replayBoundary clears remaining skip (2 bytes) while preserving offset.
	boundary, err := json.Marshal(proto.PTYReplayBoundaryPayload{
		Type:            proto.PTYControlReplayBoundary,
		CurrentOffset:   200,
		ShellGeneration: 1,
		Control:         proto.PTYControlState{Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive},
	})
	if err != nil {
		t.Fatal(err)
	}
	c.Observe(proto.PTYFrameControl, boundary)
	c.Observe(proto.PTYFrameData, []byte("real"))
	if got := c.Offset(); got != 204 {
		t.Fatalf("offset after replayBoundary = %d, want 204", got)
	}
	// ClearSkip also drops pending skip explicitly on reattach without overflow.
	c.Observe(proto.PTYFrameControl, overflowReset(t, 300, 4))
	c.Observe(proto.PTYFrameData, []byte("A"))
	c.ClearSkip()
	c.Observe(proto.PTYFrameData, []byte("xyz"))
	if got := c.Offset(); got != 303 {
		t.Fatalf("offset after ClearSkip = %d, want 303", got)
	}
	// Session control frame also clears any pending skip.
	c.Observe(proto.PTYFrameControl, overflowReset(t, 400, 4))
	c.Observe(proto.PTYFrameControl, []byte(`{"type":"session"}`))
	c.Observe(proto.PTYFrameData, []byte("ok"))
	if got := c.Offset(); got != 402 {
		t.Fatalf("offset after session = %d, want 402", got)
	}
}

func TestOverflowResetControlGolden(t *testing.T) {
	want, err := os.ReadFile("../conn/testdata/contract/p1-03g/pty-overflow-reset.json")
	if err != nil {
		t.Fatal(err)
	}
	if got := overflowReset(t, 4096, 5); !bytes.Equal(got, bytes.TrimSpace(want)) {
		t.Fatalf("overflow reset = %s, want %s", got, want)
	}
}
