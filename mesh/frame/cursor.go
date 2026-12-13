package frame

import (
	"encoding/json"

	"sshmon/mesh/proto"
)

// OutputCursor tracks the absolute PTY output offset a client has received,
// which is the offset it asks for when it resumes the session.
//
// An overflow_reset control moves the cursor to the replay base. The data
// frames that follow it start with RecoveryBytes of synthetic terminal reset
// sequence; those bytes are not session output and are not counted, even when
// they span several frames.
type OutputCursor struct {
	offset uint64
	skip   int
}

// NewOutputCursor starts counting at offset. The zero value starts at 0.
func NewOutputCursor(offset uint64) OutputCursor {
	return OutputCursor{offset: offset}
}

// Offset is the next session output offset the client has not received.
func (c *OutputCursor) Offset() uint64 { return c.offset }

// Set moves the cursor to offset and drops any pending recovery skip.
func (c *OutputCursor) Set(offset uint64) {
	c.offset, c.skip = offset, 0
}

// ClearSkip drops any pending synthetic recovery skip while preserving Offset.
// Reattach and replayBoundary paths call this so unfinished recovery bytes from
// an earlier link never suppress real output on the new link.
func (c *OutputCursor) ClearSkip() {
	c.skip = 0
}

// AlignTo raises the cursor to base and reports whether it moved.
func (c *OutputCursor) AlignTo(base uint64) bool {
	if base <= c.offset {
		return false
	}
	c.offset = base
	return true
}

// Observe accounts for one frame after it has been delivered to the client.
func (c *OutputCursor) Observe(kind byte, payload []byte) {
	switch kind {
	case proto.PTYFrameData:
		counted := len(payload)
		skipped := min(counted, c.skip)
		c.skip -= skipped
		c.offset += uint64(counted - skipped)
	case proto.PTYFrameControl:
		var control proto.PTYControlPayload
		if json.Unmarshal(payload, &control) != nil {
			return
		}
		switch control.Type {
		case proto.PTYControlOverflowReset:
			c.AlignTo(control.BaseOffset)
			c.skip = max(control.RecoveryBytes, 0)
		case proto.PTYControlReplayBoundary, proto.PTYControlSession:
			c.skip = 0
		}
	}
}
