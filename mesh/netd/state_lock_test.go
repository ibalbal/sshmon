package netd

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"sshmon/mesh/internal/testkit"
)

// One state directory has one netd: a second daemon fails before it reads the
// identity or binds its control socket, and the first one's Close hands the
// directory to the next start.
func TestSecondDaemonForStateDirFailsBeforeBindingSocket(t *testing.T) {
	stateDir := t.TempDir()
	socketDir := testkit.ShortSocketTempDir(t)
	firstSocket := filepath.Join(socketDir, "a.sock")
	secondSocket := filepath.Join(socketDir, "b.sock")

	first, err := NewDaemon(t.Context(), Config{StateDir: stateDir, ControlSocket: firstSocket, LANMulticastPort: -1})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = first.Close() })
	if err := first.Start(); err != nil {
		t.Fatal(err)
	}
	published, err := os.Lstat(firstSocket)
	if err != nil {
		t.Fatal(err)
	}

	for _, socket := range []string{secondSocket, firstSocket} {
		second, err := NewDaemon(t.Context(), Config{StateDir: stateDir, ControlSocket: socket, LANMulticastPort: -1})
		if !errors.Is(err, ErrStateDirLocked) {
			if second != nil {
				_ = second.Close()
			}
			t.Fatalf("second daemon on %s: error = %v, want ErrStateDirLocked", socket, err)
		}
	}
	if _, err := os.Lstat(secondSocket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("locked-out daemon left a socket: Lstat error = %v", err)
	}
	if current, err := os.Lstat(firstSocket); err != nil || !os.SameFile(current, published) {
		t.Fatalf("first daemon's socket changed: %v, %v", current, err)
	}

	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(firstSocket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("closed daemon kept its socket: Lstat error = %v", err)
	}
	next, err := NewDaemon(t.Context(), Config{StateDir: stateDir, ControlSocket: secondSocket, LANMulticastPort: -1})
	if err != nil {
		t.Fatalf("daemon after the holder closed: %v", err)
	}
	_ = next.Close()
}

// A finite wait gives up with ErrStateDirLocked; an unbounded wait outlasts it
// and takes the lock as soon as the holder lets go.
func TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver(t *testing.T) {
	stateDir := t.TempDir()
	holder, err := acquireStateDirLock(t.Context(), stateDir, 0)
	if err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{})
	type result struct {
		lock *stateDirLock
		err  error
	}
	waiter := make(chan result, 1)
	go func() {
		close(started)
		lock, err := acquireStateDirLock(t.Context(), stateDir, LockWaitForever)
		waiter <- result{lock, err}
	}()
	<-started

	const finite = 150 * time.Millisecond
	begin := time.Now()
	if lock, err := acquireStateDirLock(t.Context(), stateDir, finite); !errors.Is(err, ErrStateDirLocked) {
		lock.Release()
		t.Fatalf("finite wait = %v, want ErrStateDirLocked", err)
	}
	if elapsed := time.Since(begin); elapsed < finite {
		t.Fatalf("finite wait gave up after %v, before its %v deadline", elapsed, finite)
	}
	select {
	case got := <-waiter:
		got.lock.Release()
		t.Fatalf("unbounded wait returned while the lock was held: %v", got.err)
	default:
	}

	holder.Release()
	got := <-waiter
	if got.err != nil {
		t.Fatalf("unbounded wait after release: %v", got.err)
	}
	got.lock.Release()
}

// Cancelling the wait returns before this process becomes the holder, and the
// process that already holds the lock keeps it.
func TestCancelledLockWaitDoesNotTakeTheLock(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		stateDir := t.TempDir()
		holder, err := acquireStateDirLock(t.Context(), stateDir, 0)
		if err != nil {
			t.Fatal(err)
		}
		defer holder.Release()

		already, cancelNow := context.WithCancel(t.Context())
		cancelNow()
		if lock, err := acquireStateDirLock(already, stateDir, LockWaitForever); !errors.Is(err, context.Canceled) {
			if lock != nil {
				lock.Release()
			}
			t.Fatalf("already-cancelled wait = %v, want context.Canceled", err)
		}

		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		type result struct {
			lock *stateDirLock
			err  error
		}
		waiter := make(chan result, 1)
		go func() {
			lock, err := acquireStateDirLock(ctx, stateDir, LockWaitForever)
			waiter <- result{lock, err}
		}()
		// Wait returns only once the waiter is durably blocked in the retry
		// select, after flock has reported the lock held.
		synctest.Wait()
		select {
		case got := <-waiter:
			if got.lock != nil {
				got.lock.Release()
			}
			t.Fatalf("waiter returned before cancel: %v", got.err)
		default:
		}
		if lock, err := acquireStateDirLock(t.Context(), stateDir, 0); !errors.Is(err, ErrStateDirLocked) {
			if lock != nil {
				lock.Release()
			}
			t.Fatalf("holder lost the lock while the waiter was blocked: %v", err)
		}

		cancel()
		synctest.Wait()
		got := <-waiter
		if got.lock != nil {
			got.lock.Release()
			t.Fatal("cancelled wait held the lock")
		}
		if !errors.Is(got.err, context.Canceled) {
			t.Fatalf("cancelled wait = %v, want context.Canceled", got.err)
		}

		if lock, err := acquireStateDirLock(t.Context(), stateDir, 0); !errors.Is(err, ErrStateDirLocked) {
			if lock != nil {
				lock.Release()
			}
			t.Fatalf("holder lost the lock after the cancelled wait: %v", err)
		}
	})
}
