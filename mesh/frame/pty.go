package frame

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"

	"sshmon/mesh/proto"
)

const (
	// MaxPayload is the largest payload a single frame may carry (1 MiB).
	MaxPayload = 1024 * 1024
	// MaxScratch caps reusable scratch buffers so hot paths do not pin large allocations.
	MaxScratch = 64 * 1024
	// DataChunk is the largest data payload WriteData emits per frame.
	DataChunk = 32 * 1024

	headerLen            = 5
	smallPayloadStackMax = 512
)

// ErrPayloadTooLarge identifies a received frame that exceeds MaxPayload.
var ErrPayloadTooLarge = errors.New("exceeds limit")

// ExitPayload is serialized as JSON in proto.PTYFrameExit (type 3).
type ExitPayload struct {
	ExitCode int `json:"exitCode"`
}

// Writer serializes frames safely across concurrent goroutines.
type Writer struct {
	mu  sync.Mutex
	w   io.Writer
	buf []byte // reusable scratch buffer (capped at MaxScratch+headerLen)
}

// NewWriter returns a Writer that emits frames to w.
func NewWriter(w io.Writer) *Writer {
	return &Writer{w: w}
}

// WriteFrame writes one frame. Header and payload go out in a single Write call so
// interactive keystrokes never split across two socket / QUIC / relay packets.
func (fw *Writer) WriteFrame(frameType byte, payload []byte) error {
	if len(payload) > MaxPayload {
		return errors.New("pty frame payload exceeds max size")
	}
	fw.mu.Lock()
	defer fw.mu.Unlock()

	total := headerLen + len(payload)
	if len(payload) <= smallPayloadStackMax {
		var stackBuf [headerLen + smallPayloadStackMax]byte
		putHeader(stackBuf[:], frameType, len(payload))
		copy(stackBuf[headerLen:], payload)
		return WriteAll(fw.w, stackBuf[:total])
	}
	var combined []byte
	if total <= headerLen+MaxScratch {
		if cap(fw.buf) < total {
			fw.buf = make([]byte, total)
		}
		combined = fw.buf[:total]
	} else {
		combined = make([]byte, total)
	}
	putHeader(combined, frameType, len(payload))
	copy(combined[headerLen:], payload)
	return WriteAll(fw.w, combined)
}

// WriteData splits data into DataChunk-sized proto.PTYFrameData frames.
func (fw *Writer) WriteData(data []byte) error {
	for len(data) > 0 {
		chunk := data[:min(len(data), DataChunk)]
		if err := fw.WriteFrame(proto.PTYFrameData, chunk); err != nil {
			return err
		}
		data = data[len(chunk):]
	}
	return nil
}

// WriteResize sends a proto.PTYFrameResize frame.
func (fw *Writer) WriteResize(cols, rows uint16) error {
	return fw.writeJSON(proto.PTYFrameResize, proto.PTYResizePayload{Cols: cols, Rows: rows})
}

// WriteExit sends a proto.PTYFrameExit frame.
func (fw *Writer) WriteExit(exitCode int) error {
	return fw.writeJSON(proto.PTYFrameExit, ExitPayload{ExitCode: exitCode})
}

// WriteControlJSON sends a proto.PTYFrameControl frame carrying any JSON value
// (for example conn.PTYSessionControlMessage or conn.PTYRouteControlMessage).
func (fw *Writer) WriteControlJSON(v any) error {
	return fw.writeJSON(proto.PTYFrameControl, v)
}

func (fw *Writer) WriteClose() error { return fw.WriteFrame(proto.PTYFrameClose, nil) }

// WriteCloseRequest sends a proto.PTYFrameClose frame carrying JSON {"requestID":"..."}.
func (fw *Writer) WriteCloseRequest(requestID string) error {
	if !proto.ValidPTYCloseRequestID(requestID) {
		return fmt.Errorf("pty close requestID must be 1..%d UTF-8 bytes", proto.MaxPTYCloseRequestIDBytes)
	}
	return fw.writeJSON(proto.PTYFrameClose, proto.PTYCloseRequestPayload{RequestID: requestID})
}
func (fw *Writer) WritePing() error   { return fw.WriteFrame(proto.PTYFramePing, nil) }
func (fw *Writer) WritePong() error   { return fw.WriteFrame(proto.PTYFramePong, nil) }
func (fw *Writer) WriteDetach() error { return fw.WriteFrame(proto.PTYFrameDetach, nil) }

func (fw *Writer) writeJSON(frameType byte, v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return fw.WriteFrame(frameType, raw)
}

// Read reads one frame into a freshly allocated payload.
func Read(r io.Reader) (byte, []byte, error) {
	frameType, length, err := readHeader(r)
	if err != nil || length == 0 {
		return frameType, nil, err
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, err
	}
	return frameType, payload, nil
}

// ReadInto reads one frame reusing scratch when large enough, eliminating per-frame
// heap allocations on interactive hot paths. payload aliases scratch until the next call.
func ReadInto(r io.Reader, scratch []byte) (byte, []byte, []byte, error) {
	frameType, length, err := readHeader(r)
	if err != nil || length == 0 {
		return frameType, nil, scratch, err
	}
	var payload []byte
	switch {
	case int(length) <= cap(scratch):
		payload = scratch[:length]
	case int(length) <= MaxScratch:
		scratch = make([]byte, length)
		payload = scratch
	default:
		payload = make([]byte, length)
	}
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, scratch, err
	}
	return frameType, payload, scratch, nil
}

// WriteAll writes all of b, failing with io.ErrShortWrite on a zero-progress write.
func WriteAll(w io.Writer, b []byte) error {
	for len(b) > 0 {
		n, err := w.Write(b)
		b = b[n:]
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

func putHeader(dst []byte, frameType byte, n int) {
	dst[0] = frameType
	binary.BigEndian.PutUint32(dst[1:headerLen], uint32(n))
}

func readHeader(r io.Reader) (byte, uint32, error) {
	var hdr [headerLen]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, 0, err
	}
	length := binary.BigEndian.Uint32(hdr[1:headerLen])
	if length > MaxPayload {
		return 0, 0, fmt.Errorf("pty frame length %d %w", length, ErrPayloadTooLarge)
	}
	return hdr[0], length, nil
}
