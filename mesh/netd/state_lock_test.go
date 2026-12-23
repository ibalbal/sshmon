package netd

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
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

	first, err := NewDaemon(Config{StateDir: stateDir, ControlSocket: firstSocket, LANMulticastPort: -1})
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
		second, err := NewDaemon(Config{StateDir: stateDir, ControlSocket: socket, LANMulticastPort: -1})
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
	next, err := NewDaemon(Config{StateDir: stateDir, ControlSocket: secondSocket, LANMulticastPort: -1})
	if err != nil {
		t.Fatalf("daemon after the holder closed: %v", err)
	}
	_ = next.Close()
}

// A finite wait gives up with ErrStateDirLocked; an unbounded wait outlasts it
// and takes the lock as soon as the holder lets go.
func TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver(t *testing.T) {
	stateDir := t.TempDir()
	holder, err := acquireStateDirLock(stateDir, 0)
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
		lock, err := acquireStateDirLock(stateDir, LockWaitForever)
		waiter <- result{lock, err}
	}()
	<-started

	const finite = 150 * time.Millisecond
	begin := time.Now()
	if lock, err := acquireStateDirLock(stateDir, finite); !errors.Is(err, ErrStateDirLocked) {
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
