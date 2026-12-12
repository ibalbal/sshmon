package connsvc

import (
	"context"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
)

// Bound writes when a PTY stops and the App is no longer reading.
const appPTYEndWriteBudget = 250 * time.Millisecond

// ptyAppWire lets the PTY attachment stop its pumps while the HTTP stream
// handler retains ownership of the fd and the terminal write.
type ptyAppWire struct {
	net.Conn
	partial     io.Reader // bytes already read by the handshake before the pump takes over
	writeBudget sync.Once
	writeFailed atomic.Bool
	readStopped atomic.Bool
}

func (w *ptyAppWire) Read(p []byte) (int, error) {
	if w.readStopped.Load() {
		return 0, context.Canceled
	}
	if w.partial != nil {
		if n, err := w.partial.Read(p); n > 0 || err != io.EOF {
			return n, err
		}
		w.partial = nil
	}
	n, err := w.Conn.Read(p)
	if err != nil && w.readStopped.Load() {
		return n, context.Canceled
	}
	return n, err
}

func (w *ptyAppWire) Write(p []byte) (int, error) {
	if w.writeFailed.Load() {
		// A failed write may have left an incomplete frame on the wire.
		return 0, io.ErrClosedPipe
	}
	n, err := w.Conn.Write(p)
	if err != nil {
		w.writeFailed.Store(true)
	}
	return n, err
}

func (w *ptyAppWire) Close() error {
	w.writeBudget.Do(func() {
		_ = w.SetWriteDeadline(time.Now().Add(appPTYEndWriteBudget))
	})
	w.readStopped.Store(true)
	return w.SetReadDeadline(time.Now())
}

func (w *ptyAppWire) beginTerminalWrite() {
	// The pumps have stopped. If teardown used the write deadline, allow the
	// terminal frame its own budget. Write still rejects an incomplete stream.
	w.writeBudget.Do(func() {})
	_ = w.SetWriteDeadline(time.Now().Add(appPTYEndWriteBudget))
}

func (st *activeStream) preparePTYWire() { st.wire = &ptyAppWire{Conn: st.wire} }

func (st *activeStream) interruptPTYIO() { _ = st.wire.Close() }

func (st *activeStream) writePTYExit(w *frame.Writer, code int) error {
	st.wire.(*ptyAppWire).beginTerminalWrite()
	return w.WriteExit(code)
}

func (st *activeStream) writePTYError(w *frame.Writer, err error) error {
	st.wire.(*ptyAppWire).beginTerminalWrite()
	return w.WriteControlJSON(conn.PTYErrorControlMessage{Type: conn.PTYControlTypeError, Error: st.apiError(err)})
}

func (st *activeStream) writePTYEnd(exitCode *int, err error) {
	if exitCode != nil || st.wire.(*ptyAppWire).writeFailed.Load() {
		return // The terminal message was sent or a write already failed.
	}
	if err == nil {
		err = context.Canceled
	}
	_ = st.writePTYError(frame.NewWriter(st.wire), err)
}
