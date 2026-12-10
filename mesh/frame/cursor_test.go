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

func TestOverflowResetControlGolden(t *testing.T) {
	want, err := os.ReadFile("../conn/testdata/contract/p1-03g/pty-overflow-reset.json")
	if err != nil {
		t.Fatal(err)
	}
	if got := overflowReset(t, 4096, 5); !bytes.Equal(got, bytes.TrimSpace(want)) {
		t.Fatalf("overflow reset = %s, want %s", got, want)
	}
}
