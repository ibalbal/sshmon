package mobile

import (
	"bytes"
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/proto"
)

const maxPendingTerminalBytes = 2 * 1024 * 1024

// TerminalSession unifies an interactive PTY shell over either SSH (Direct / Jump / Mesh SUBNET_TCP / HOST_SSH)
// or zero-sshd Mesh PEER_PTY.
type TerminalSession struct {
	writeFn  func([]byte) (int, error)
	resizeFn func(cols, rows int) error
	closeFn  func() error
	detachFn func() error

	mu            sync.Mutex
	cond          *sync.Cond
	buf           bytes.Buffer
	linkType      proto.LinkType
	onLinkChange  func(proto.LinkType)
	ptySessionID  string
	resumed       bool
	receivedBytes atomic.Uint64
	wakeSeq       uint64
	closed        bool
	exited        bool
	exitCode      int
	streamErr     error
	closeOnce     sync.Once
}

func NewTerminalSession(
	writeFn func([]byte) (int, error),
	resizeFn func(cols, rows int) error,
	closeFn func() error,
) *TerminalSession {
	ts := &TerminalSession{
		writeFn:  writeFn,
		resizeFn: resizeFn,
		closeFn:  closeFn,
	}
	ts.cond = sync.NewCond(&ts.mu)
	return ts
}

// LinkType returns the exact active Mesh LinkType ("direct" or "relay") carrying this terminal,
// or "" for non-Mesh direct/jump SSH terminals.
func (ts *TerminalSession) LinkType() proto.LinkType {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return ts.linkType
}

// SetLinkType updates the active Mesh LinkType and notifies any registered link-change listener
// when the transport transitions (e.g., PEER_PTY hot-migration from relay -> direct).
func (ts *TerminalSession) SetLinkType(lt proto.LinkType) {
	ts.mu.Lock()
	prev := ts.linkType
	ts.linkType = lt
	cb := ts.onLinkChange
	ts.mu.Unlock()
	if cb != nil && lt != "" && lt != prev {
		cb(lt)
	}
}

// SetOnLinkChange registers a callback invoked on subsequent LinkType transitions and returns
// the current LinkType atomically.
func (ts *TerminalSession) SetOnLinkChange(fn func(proto.LinkType)) proto.LinkType {
	ts.mu.Lock()
	ts.onLinkChange = fn
	cur := ts.linkType
	ts.mu.Unlock()
	return cur
}

// SetPTYSessionMetadata records persistent Mesh PEER_PTY session identity and resume state.
func (ts *TerminalSession) SetPTYSessionMetadata(sessionID string, resumed bool, initialOffset uint64) {
	ts.mu.Lock()
	ts.ptySessionID = sessionID
	ts.resumed = resumed
	ts.mu.Unlock()
	ts.receivedBytes.Store(initialOffset)
}

func (ts *TerminalSession) PTYSessionID() string {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return ts.ptySessionID
}

func (ts *TerminalSession) Resumed() bool {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return ts.resumed
}

func (ts *TerminalSession) ReceivedBytes() uint64 {
	return ts.receivedBytes.Load()
}

func (ts *TerminalSession) SetReceivedBytes(offset uint64) {
	ts.receivedBytes.Store(offset)
}

func (ts *TerminalSession) SetDetachFunc(fn func() error) {
	ts.mu.Lock()
	ts.detachFn = fn
	ts.mu.Unlock()
}

// Wake interrupts any blocked ReadChunk call immediately so pending metadata events can be delivered at 0ms.
func (ts *TerminalSession) Wake() {
	ts.mu.Lock()
	ts.wakeSeq++
	ts.cond.Broadcast()
	ts.mu.Unlock()
}

// PushOutput appends remote PTY bytes and wakes any waiting reader immediately.
func (ts *TerminalSession) PushOutput(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	ts.mu.Lock()
	defer ts.mu.Unlock()
	for !ts.closed && ts.buf.Len() >= maxPendingTerminalBytes {
		ts.cond.Wait()
	}
	if ts.closed {
		return io.ErrClosedPipe
	}
	_, _ = ts.buf.Write(data)
	ts.cond.Broadcast()
	return nil
}

// Finish marks the remote shell as exited (or failed) and wakes readers.
func (ts *TerminalSession) Finish(exitCode int, err error) {
	ts.mu.Lock()
	if !ts.exited {
		ts.exited = true
		ts.exitCode = exitCode
		if err != nil && !errors.Is(err, io.EOF) {
			ts.streamErr = err
		}
	}
	ts.cond.Broadcast()
	ts.mu.Unlock()
}

// ReadChunk waits up to timeout for terminal output bytes or exit notification.
func (ts *TerminalSession) ReadChunk(maxBytes int, timeout time.Duration) (data []byte, exited bool, exitCode int, err error) {
	if maxBytes <= 0 {
		maxBytes = 32 * 1024
	}
	deadline := time.Time{}
	if timeout > 0 {
		deadline = time.Now().Add(timeout)
	}

	ts.mu.Lock()
	defer ts.mu.Unlock()

	startWake := ts.wakeSeq
	for ts.buf.Len() == 0 && !ts.exited && !ts.closed && ts.wakeSeq == startWake {
		if timeout <= 0 {
			return nil, false, 0, nil
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			return nil, false, 0, nil
		}
		timer := time.AfterFunc(rem, func() {
			ts.mu.Lock()
			ts.cond.Broadcast()
			ts.mu.Unlock()
		})
		ts.cond.Wait()
		timer.Stop()
		if ts.buf.Len() == 0 && !ts.exited && !ts.closed && time.Now().After(deadline) {
			return nil, false, 0, nil
		}
	}

	if ts.buf.Len() > 0 {
		n := ts.buf.Len()
		if n > maxBytes {
			n = maxBytes
		}
		out := make([]byte, n)
		_, _ = ts.buf.Read(out)
		ts.cond.Broadcast()
		return out, false, 0, nil
	}

	if ts.closed && !ts.exited {
		return nil, true, ts.exitCode, io.EOF
	}
	if !ts.exited && !ts.closed {
		return nil, false, 0, nil
	}
	return nil, true, ts.exitCode, ts.streamErr
}

func (ts *TerminalSession) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	ts.mu.Lock()
	closed := ts.closed || ts.exited
	ts.mu.Unlock()
	if closed {
		return 0, io.ErrClosedPipe
	}
	return ts.writeFn(p)
}

func (ts *TerminalSession) Resize(cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return errors.New("invalid terminal dimensions")
	}
	ts.mu.Lock()
	closed := ts.closed || ts.exited
	ts.mu.Unlock()
	if closed {
		return io.ErrClosedPipe
	}
	if ts.resizeFn == nil {
		return nil
	}
	return ts.resizeFn(cols, rows)
}

func (ts *TerminalSession) Close() error {
	var err error
	ts.closeOnce.Do(func() {
		ts.mu.Lock()
		ts.closed = true
		ts.cond.Broadcast()
		ts.mu.Unlock()
		if ts.closeFn != nil {
			err = ts.closeFn()
		}
	})
	return err
}

// Detach explicitly detaches the local stream leg (sending PTYFrameDetach when supported by
// detachFn) without sending PTYFrameClose so the remote 12h managedPTYSession stays alive for
// other attached devices and future reattachment.
func (ts *TerminalSession) Detach() error {
	var err error
	ts.closeOnce.Do(func() {
		ts.mu.Lock()
		ts.closed = true
		fn := ts.detachFn
		fallback := ts.closeFn
		ts.cond.Broadcast()
		ts.mu.Unlock()
		if fn != nil {
			err = fn()
		} else if fallback != nil {
			err = fallback()
		}
	})
	return err
}
