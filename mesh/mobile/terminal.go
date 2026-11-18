package mobile

import (
	"bytes"
	"errors"
	"io"
	"sync"
	"time"
)

const maxPendingTerminalBytes = 2 * 1024 * 1024

// TerminalSession unifies an interactive PTY shell over either SSH (Direct / Jump / Mesh SUBNET_TCP)
// or zero-sshd Mesh PEER_PTY.
type TerminalSession struct {
	writeFn  func([]byte) (int, error)
	resizeFn func(cols, rows int) error
	closeFn  func() error

	mu        sync.Mutex
	cond      *sync.Cond
	buf       bytes.Buffer
	closed    bool
	exited    bool
	exitCode  int
	streamErr error
	closeOnce sync.Once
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

	for ts.buf.Len() == 0 && !ts.exited && !ts.closed {
		if timeout <= 0 {
			return nil, false, 0, nil
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			return nil, false, 0, nil
		}
		timer := time.AfterFunc(rem, func() {
			ts.cond.Broadcast()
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
