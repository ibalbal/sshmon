package mobile

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

func TestTerminalSessionRingBufferWrapGrowAndDrainOrder(t *testing.T) {
	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)
	defer ts.Close()

	// Exercise repeated write/read wrap-around inside initial 32 KiB capacity first.
	var want bytes.Buffer
	var got bytes.Buffer
	chunk := bytes.Repeat([]byte("你好世界🚀abc\x1b[32mOK\x1b[0m"), 400) // > 8 KiB with multi-byte UTF-8 + ANSI
	if !utf8.Valid(chunk) {
		t.Fatal("test chunk must be valid UTF-8")
	}

	for i := 0; i < 12; i++ {
		if err := ts.PushOutput(chunk); err != nil {
			t.Fatalf("PushOutput wrap iter %d: %v", i, err)
		}
		want.Write(chunk)

		// Drain slightly smaller than chunk to force head/tail wrap-around and subsequent growth while wrapped.
		out, exited, _, err := ts.ReadChunk(len(chunk)-777, 50*time.Millisecond)
		if err != nil || exited {
			t.Fatalf("ReadChunk wrap iter %d: exited=%v err=%v", i, exited, err)
		}
		got.Write(out)
	}

	// Push an additional 180 KiB while wrapped so the ring grows across multiple powers of two.
	big := bytes.Repeat([]byte("终端输出-WRAP-GROW-✨\n"), 8000)
	if err := ts.PushOutput(big); err != nil {
		t.Fatalf("PushOutput big: %v", err)
	}
	want.Write(big)

	for {
		out, exited, _, err := ts.ReadChunk(17*1024, 0)
		if err != nil || exited {
			t.Fatalf("drain ReadChunk: exited=%v err=%v", exited, err)
		}
		if len(out) == 0 {
			break
		}
		got.Write(out)
	}

	if !bytes.Equal(got.Bytes(), want.Bytes()) {
		t.Fatalf("ring buffer FIFO mismatch: got %d bytes, want %d bytes", got.Len(), want.Len())
	}
	if !utf8.Valid(got.Bytes()) {
		t.Fatal("drained terminal output is not valid UTF-8")
	}
	ts.mu.Lock()
	bufCap := len(ts.ring.buf)
	ts.mu.Unlock()
	if bufCap > maxPendingTerminalBytes {
		t.Fatalf("ring buffer exceeded maxPendingTerminalBytes: got %d > %d", bufCap, maxPendingTerminalBytes)
	}
}

func TestTerminalSessionRingBufferBackpressureCapAndCloseUnblock(t *testing.T) {
	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)
	ts.maxPendingBytes = 4096

	// Push larger than maxPendingBytes concurrently with reader draining in small pieces.
	payload := bytes.Repeat([]byte("漢字emoji🎉12345678"), 1024) // > 20 KiB > 4096 cap
	pushErrCh := make(chan error, 1)
	go func() {
		pushErrCh <- ts.PushOutput(payload)
	}()

	// Wait briefly until ring hits exact cap without exceeding it.
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		ts.mu.Lock()
		n := ts.ring.len()
		c := len(ts.ring.buf)
		ts.mu.Unlock()
		if n > ts.maxPendingBytes || c > ts.maxPendingBytes {
			t.Fatalf("ring exceeded cap: len=%d cap=%d max=%d", n, c, ts.maxPendingBytes)
		}
		if n == ts.maxPendingBytes {
			break
		}
		time.Sleep(time.Millisecond)
	}

	var drained bytes.Buffer
	for drained.Len() < len(payload) {
		out, exited, _, err := ts.ReadChunk(513, time.Second)
		if err != nil || exited || len(out) == 0 {
			t.Fatalf("ReadChunk during backpressure: len=%d exited=%v err=%v", len(out), exited, err)
		}
		drained.Write(out)
	}
	if err := <-pushErrCh; err != nil {
		t.Fatalf("PushOutput returned error: %v", err)
	}
	if !bytes.Equal(drained.Bytes(), payload) {
		t.Fatalf("backpressure payload mismatch: got %d bytes, want %d bytes", drained.Len(), len(payload))
	}

	// Fill again and confirm blocked PushOutput unblocks with io.ErrClosedPipe on Close().
	if err := ts.PushOutput(bytes.Repeat([]byte("A"), ts.maxPendingBytes)); err != nil {
		t.Fatalf("fill PushOutput: %v", err)
	}
	blockedErr := make(chan error, 1)
	go func() {
		blockedErr <- ts.PushOutput([]byte("BLOCKED"))
	}()
	time.Sleep(20 * time.Millisecond)
	select {
	case err := <-blockedErr:
		t.Fatalf("expected PushOutput to block at cap, returned early: %v", err)
	default:
	}

	_ = ts.Close()
	select {
	case err := <-blockedErr:
		if !errors.Is(err, io.ErrClosedPipe) {
			t.Fatalf("expected io.ErrClosedPipe on Close, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("blocked PushOutput did not unblock on Close()")
	}
}

func TestTerminalSessionConcurrentPushOutputNoUTF8Interleaving(t *testing.T) {
	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)
	ts.maxPendingBytes = 512

	msgA := strings.Repeat("甲乙丙丁", 200) // valid UTF-8 > cap
	msgB := strings.Repeat("🚀🔥✨🎉", 200) // valid UTF-8 > cap

	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); _ = ts.PushOutput([]byte(msgA)) }()
	go func() { defer wg.Done(); _ = ts.PushOutput([]byte(msgB)) }()

	totalWant := len(msgA) + len(msgB)
	var got bytes.Buffer
	for got.Len() < totalWant {
		out, exited, _, err := ts.ReadChunk(128, time.Second)
		if err != nil || exited {
			t.Fatalf("unexpected ReadChunk result: exited=%v err=%v", exited, err)
		}
		got.Write(out)
	}
	wg.Wait()

	s := got.String()
	if s != msgA+msgB && s != msgB+msgA {
		t.Fatalf("concurrent PushOutput interleaved mid-chunk (utf8 valid=%v, len=%d)", utf8.ValidString(s), len(s))
	}
}

func TestTerminalSessionReadChunkTimerReuseAndConcurrentReaders(t *testing.T) {
	ts := NewTerminalSession(
		func(p []byte) (int, error) { return len(p), nil },
		func(_, _ int) error { return nil },
		func() error { return nil },
	)

	// Immediate buffered read must not even allocate a readTimer.
	if err := ts.PushOutput([]byte("fast")); err != nil {
		t.Fatalf("PushOutput: %v", err)
	}
	// Because no reader was waiting, readSig must remain empty (no spurious signal).
	if len(ts.readSig) != 0 {
		t.Fatalf("expected zero spurious signal in readSig when no reader waits, got %d", len(ts.readSig))
	}
	got, exited, _, err := ts.ReadChunk(64, time.Second)
	if err != nil || exited || string(got) != "fast" {
		t.Fatalf("unexpected fast read: %q exited=%v err=%v", got, exited, err)
	}
	ts.mu.Lock()
	if ts.readTimer != nil {
		ts.mu.Unlock()
		t.Fatal("expected nil readTimer when ReadChunk returned buffered bytes immediately")
	}
	ts.mu.Unlock()

	// First blocking ReadChunk allocates one timer; subsequent calls reuse the exact same *time.Timer.
	_, _, _, _ = ts.ReadChunk(64, 5*time.Millisecond)
	ts.mu.Lock()
	firstTimer := ts.readTimer
	ts.mu.Unlock()
	if firstTimer == nil {
		t.Fatal("expected reusable readTimer to be cached after blocked ReadChunk")
	}
	for i := 0; i < 10; i++ {
		chunk, ex, _, rerr := ts.ReadChunk(64, 2*time.Millisecond)
		if rerr != nil || ex || len(chunk) != 0 {
			t.Fatalf("iter %d: unexpected chunk=%q exited=%v err=%v", i, chunk, ex, rerr)
		}
		ts.mu.Lock()
		curTimer := ts.readTimer
		ts.mu.Unlock()
		if curTimer != firstTimer {
			t.Fatalf("iter %d: expected readTimer reuse (%p), got new pointer %p", i, firstTimer, curTimer)
		}
	}

	// Concurrent blocked readers must not race on readTimer and both must wake on Wake()/Finish().
	var readerWG sync.WaitGroup
	for i := 0; i < 2; i++ {
		readerWG.Add(1)
		go func() {
			defer readerWG.Done()
			_, _, _, _ = ts.ReadChunk(64, 500*time.Millisecond)
		}()
	}
	time.Sleep(15 * time.Millisecond)
	ts.Wake()
	done := make(chan struct{})
	go func() { readerWG.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("concurrent ReadChunk callers did not wake promptly on Wake()")
	}

	_ = ts.Close()
	ts.mu.Lock()
	afterClose := ts.readTimer
	ts.mu.Unlock()
	if afterClose != nil {
		t.Fatal("expected readTimer to be stopped and cleared on Close()")
	}
}

func TestTerminalSessionWriteAndResizeDoNotContendOnMu(t *testing.T) {
	var writes atomic.Int32
	var resizes atomic.Int32
	ts := NewTerminalSession(
		func(p []byte) (int, error) {
			writes.Add(1)
			return len(p), nil
		},
		func(_, _ int) error {
			resizes.Add(1)
			return nil
		},
		func() error { return nil },
	)

	// Explicitly hold ts.mu to simulate heavy 2 MiB ring buffer activity; Write & Resize must proceed lock-free.
	ts.mu.Lock()
	done := make(chan error, 1)
	go func() {
		if n, err := ts.Write([]byte("x")); err != nil || n != 1 {
			done <- errors.New("Write failed while ts.mu held")
			return
		}
		if err := ts.Resize(120, 40); err != nil {
			done <- err
			return
		}
		done <- nil
	}()
	select {
	case err := <-done:
		ts.mu.Unlock()
		if err != nil {
			t.Fatalf("lock-free Write/Resize failed: %v", err)
		}
	case <-time.After(500 * time.Millisecond):
		ts.mu.Unlock()
		t.Fatal("Write/Resize blocked on ts.mu instead of using atomic closed/exited flags")
	}

	if writes.Load() != 1 || resizes.Load() != 1 {
		t.Fatalf("unexpected counts writes=%d resizes=%d", writes.Load(), resizes.Load())
	}

	// Finish marks exited atomically -> Write/Resize return io.ErrClosedPipe without calling writeFn.
	if err := ts.PushOutput([]byte("tail-bytes")); err != nil {
		t.Fatalf("PushOutput tail: %v", err)
	}
	ts.Finish(7, nil)
	if _, err := ts.Write([]byte("after-exit")); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("expected io.ErrClosedPipe after Finish, got %v", err)
	}
	if err := ts.Resize(80, 24); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("expected io.ErrClosedPipe on Resize after Finish, got %v", err)
	}

	// Buffered tail bytes must still drain before exit notification.
	out, exited, code, err := ts.ReadChunk(64, time.Second)
	if err != nil || exited || string(out) != "tail-bytes" {
		t.Fatalf("expected tail-bytes before exit, got %q exited=%v code=%d err=%v", out, exited, code, err)
	}
	out2, exited2, code2, err2 := ts.ReadChunk(64, time.Second)
	if len(out2) != 0 || !exited2 || code2 != 7 || err2 != nil {
		t.Fatalf("expected exited=true code=7 err=nil, got len=%d exited=%v code=%d err=%v", len(out2), exited2, code2, err2)
	}
}
