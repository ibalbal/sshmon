package mobile

import (
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/proto"
)

const (
	initialTerminalRingCap  = 32 * 1024
	maxPendingTerminalBytes = 2 * 1024 * 1024
)

// terminalRingBuffer is a lazily grown, strictly bounded FIFO circular byte buffer
// providing O(1) read/write without bytes.Buffer memmove compaction under streaming output.
type terminalRingBuffer struct {
	buf   []byte
	head  int
	count int
}

func (r *terminalRingBuffer) len() int {
	return r.count
}

func (r *terminalRingBuffer) write(p []byte, maxCap int) int {
	if len(p) == 0 || maxCap <= 0 {
		return 0
	}
	avail := maxCap - r.count
	if avail <= 0 {
		return 0
	}
	toWrite := len(p)
	if toWrite > avail {
		toWrite = avail
	}
	needed := r.count + toWrite
	if needed > len(r.buf) {
		newCap := len(r.buf)
		if newCap == 0 {
			newCap = initialTerminalRingCap
			if newCap > maxCap {
				newCap = maxCap
			}
		}
		for newCap < needed && newCap < maxCap {
			newCap *= 2
		}
		if newCap > maxCap {
			newCap = maxCap
		}
		next := make([]byte, newCap)
		if r.count > 0 {
			first := len(r.buf) - r.head
			if first > r.count {
				first = r.count
			}
			copy(next, r.buf[r.head:r.head+first])
			if r.count > first {
				copy(next[first:], r.buf[:r.count-first])
			}
		}
		r.buf = next
		r.head = 0
	}
	tail := r.head + r.count
	if tail >= len(r.buf) {
		tail -= len(r.buf)
	}
	first := len(r.buf) - tail
	if first > toWrite {
		first = toWrite
	}
	copy(r.buf[tail:], p[:first])
	if toWrite > first {
		copy(r.buf[0:], p[first:toWrite])
	}
	r.count += toWrite
	return toWrite
}

func (r *terminalRingBuffer) read(dst []byte) int {
	if r.count == 0 || len(dst) == 0 {
		return 0
	}
	n := r.count
	if n > len(dst) {
		n = len(dst)
	}
	first := len(r.buf) - r.head
	if first > n {
		first = n
	}
	copy(dst, r.buf[r.head:r.head+first])
	if n > first {
		copy(dst[first:], r.buf[:n-first])
	}
	r.head += n
	if r.head >= len(r.buf) {
		r.head -= len(r.buf)
	}
	r.count -= n
	if r.count == 0 {
		r.head = 0
	}
	return n
}

// TerminalSession unifies an interactive PTY shell over either SSH (Direct / Jump / Mesh SUBNET_TCP / HOST_SSH)
// or zero-sshd Mesh PEER_PTY.
type TerminalSession struct {
	writeFn  func([]byte) (int, error)
	resizeFn func(cols, rows int) error
	closeFn  func() error
	detachFn func() error

	pushMu sync.Mutex // serializes chunked PushOutput across concurrent stdout/stderr pumps (never touches Write/Resize)

	mu                sync.Mutex
	ring              terminalRingBuffer
	maxPendingBytes   int // defaults to maxPendingTerminalBytes when <= 0
	readerWaiters     int
	writerWaiting     bool
	readSig           chan struct{}
	spaceSig          chan struct{}
	closedCh          chan struct{}
	exitedCh          chan struct{}
	readTimer         *time.Timer
	linkType          proto.LinkType
	onLinkChange      func(proto.LinkType)
	lastControlDenied *proto.PTYControlPayload
	onControlDenied   func(proto.PTYControlPayload)
	ptySessionID      string
	resumed           bool
	receivedBytes     atomic.Uint64
	wakeSeq           uint64
	closed            atomic.Bool
	exited            atomic.Bool
	exitCode          int
	streamErr         error
	closeOnce         sync.Once
}

func NewTerminalSession(
	writeFn func([]byte) (int, error),
	resizeFn func(cols, rows int) error,
	closeFn func() error,
) *TerminalSession {
	return &TerminalSession{
		writeFn:         writeFn,
		resizeFn:        resizeFn,
		closeFn:         closeFn,
		maxPendingBytes: maxPendingTerminalBytes,
		readSig:         make(chan struct{}, 1),
		spaceSig:        make(chan struct{}, 1),
		closedCh:        make(chan struct{}),
		exitedCh:        make(chan struct{}),
	}
}

func (ts *TerminalSession) effectiveMaxPendingLocked() int {
	if ts.maxPendingBytes > 0 {
		return ts.maxPendingBytes
	}
	return maxPendingTerminalBytes
}

func (ts *TerminalSession) signalReadLocked() {
	if ts.readerWaiters > 0 {
		select {
		case ts.readSig <- struct{}{}:
		default:
		}
	}
}

func (ts *TerminalSession) signalSpaceLocked() {
	if ts.writerWaiting {
		ts.writerWaiting = false
		select {
		case ts.spaceSig <- struct{}{}:
		default:
		}
	}
}

func (ts *TerminalSession) borrowReadTimerLocked(d time.Duration) *time.Timer {
	if t := ts.readTimer; t != nil {
		ts.readTimer = nil
		t.Reset(d)
		return t
	}
	return time.NewTimer(d)
}

func (ts *TerminalSession) returnReadTimerLocked(t *time.Timer) {
	if t == nil {
		return
	}
	t.Stop()
	if !ts.closed.Load() && ts.readTimer == nil {
		ts.readTimer = t
	}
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

// NotifyControlDenied records the latest remote PTY control_denied payload and invokes any registered listener.
func (ts *TerminalSession) NotifyControlDenied(ctrl proto.PTYControlPayload) {
	cp := ctrl
	ts.mu.Lock()
	ts.lastControlDenied = &cp
	cb := ts.onControlDenied
	ts.mu.Unlock()
	if cb != nil {
		cb(cp)
	}
}

// ClearControlDenied clears any previously recorded control_denied state (e.g. after control recovery or reattach).
func (ts *TerminalSession) ClearControlDenied() {
	ts.mu.Lock()
	ts.lastControlDenied = nil
	ts.mu.Unlock()
}

// LastControlDenied returns the most recent active control_denied payload, if any.
func (ts *TerminalSession) LastControlDenied() (proto.PTYControlPayload, bool) {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	if ts.lastControlDenied == nil {
		return proto.PTYControlPayload{}, false
	}
	return *ts.lastControlDenied, true
}

// SetOnControlDenied registers a listener invoked when the remote peer rejects PTY input/close with control_denied,
// returning a copy of any already-active control_denied payload atomically.
func (ts *TerminalSession) SetOnControlDenied(fn func(proto.PTYControlPayload)) *proto.PTYControlPayload {
	ts.mu.Lock()
	ts.onControlDenied = fn
	var cur *proto.PTYControlPayload
	if ts.lastControlDenied != nil {
		cp := *ts.lastControlDenied
		cur = &cp
	}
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
	ts.signalReadLocked()
	ts.mu.Unlock()
}

// PushOutput appends remote PTY bytes in strict FIFO order without dropping bytes and wakes any
// waiting reader immediately. When the bounded 2 MiB ring buffer is full, PushOutput applies
// backpressure until ReadChunk drains space or the session closes.
func (ts *TerminalSession) PushOutput(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	if ts.closed.Load() {
		return io.ErrClosedPipe
	}
	// Hold pushMu across any multi-chunk backpressure wait so concurrent stdout/stderr writers
	// never interleave mid-UTF-8 rune or mid-VT escape sequence.
	ts.pushMu.Lock()
	defer ts.pushMu.Unlock()

	rem := data
	for len(rem) > 0 {
		ts.mu.Lock()
		if ts.closed.Load() {
			ts.mu.Unlock()
			return io.ErrClosedPipe
		}
		maxCap := ts.effectiveMaxPendingLocked()
		n := ts.ring.write(rem, maxCap)
		if n > 0 {
			rem = rem[n:]
			ts.signalReadLocked()
			if len(rem) == 0 {
				ts.mu.Unlock()
				return nil
			}
		}
		ts.writerWaiting = true
		ts.mu.Unlock()

		select {
		case <-ts.spaceSig:
		case <-ts.closedCh:
			return io.ErrClosedPipe
		}
	}
	return nil
}

// Finish marks the remote shell as exited (or failed) and wakes readers.
func (ts *TerminalSession) Finish(exitCode int, err error) {
	ts.mu.Lock()
	if !ts.exited.Load() {
		ts.exited.Store(true)
		ts.exitCode = exitCode
		if err != nil && !errors.Is(err, io.EOF) {
			ts.streamErr = err
		}
		close(ts.exitedCh)
	}
	ts.signalReadLocked()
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

	var timer *time.Timer
	defer func() {
		ts.returnReadTimerLocked(timer)
	}()

	startWake := ts.wakeSeq
	for ts.ring.len() == 0 && !ts.exited.Load() && !ts.closed.Load() && ts.wakeSeq == startWake {
		if timeout <= 0 {
			return nil, false, 0, nil
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			return nil, false, 0, nil
		}
		if timer == nil {
			timer = ts.borrowReadTimerLocked(rem)
		} else {
			timer.Reset(rem)
		}
		ts.readerWaiters++
		ts.mu.Unlock()

		timedOut := false
		select {
		case <-ts.readSig:
		case <-ts.exitedCh:
		case <-ts.closedCh:
		case <-timer.C:
			timedOut = true
		}

		ts.mu.Lock()
		ts.readerWaiters--
		if ts.ring.len() == 0 && !ts.exited.Load() && !ts.closed.Load() && ts.wakeSeq == startWake && (timedOut || time.Now().After(deadline)) {
			return nil, false, 0, nil
		}
	}

	if ts.ring.len() > 0 {
		n := ts.ring.len()
		if n > maxBytes {
			n = maxBytes
		}
		out := make([]byte, n)
		ts.ring.read(out)
		ts.signalSpaceLocked()
		if ts.ring.len() > 0 {
			ts.signalReadLocked()
		}
		return out, false, 0, nil
	}

	if ts.wakeSeq != startWake {
		ts.signalReadLocked()
	}

	if ts.closed.Load() && !ts.exited.Load() {
		return nil, true, ts.exitCode, io.EOF
	}
	if !ts.exited.Load() && !ts.closed.Load() {
		return nil, false, 0, nil
	}
	return nil, true, ts.exitCode, ts.streamErr
}

func (ts *TerminalSession) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if ts.closed.Load() || ts.exited.Load() {
		return 0, io.ErrClosedPipe
	}
	return ts.writeFn(p)
}

func (ts *TerminalSession) Resize(cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return errors.New("invalid terminal dimensions")
	}
	if ts.closed.Load() || ts.exited.Load() {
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
		ts.closed.Store(true)
		if ts.readTimer != nil {
			ts.readTimer.Stop()
			ts.readTimer = nil
		}
		close(ts.closedCh)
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
		ts.closed.Store(true)
		fn := ts.detachFn
		fallback := ts.closeFn
		if ts.readTimer != nil {
			ts.readTimer.Stop()
			ts.readTimer = nil
		}
		close(ts.closedCh)
		ts.mu.Unlock()
		if fn != nil {
			err = fn()
		} else if fallback != nil {
			err = fallback()
		}
	})
	return err
}
