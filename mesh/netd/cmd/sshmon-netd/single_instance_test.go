//go:build !windows

package main

import (
	"bytes"
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/netd"
)

const childDaemonArgs = "AIRTTY_TEST_CHILD_DAEMON_ARGS"

func TestChildDaemonProcess(t *testing.T) {
	raw := os.Getenv(childDaemonArgs)
	if raw == "" {
		t.Skip("helper process for TestSecondDaemonExitsWithoutTouchingTheRunningOne")
	}
	os.Args = append([]string{os.Args[0], "daemon"}, strings.Split(raw, "\n")...)
	main()
}

func startChildDaemon(t *testing.T, ctx context.Context, stateDir, socket string, stderr *bytes.Buffer, extra ...string) *exec.Cmd {
	t.Helper()
	cmd := childDaemon(ctx, stateDir, socket, stderr, extra...)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	return cmd
}

func childDaemon(ctx context.Context, stateDir, socket string, stderr *bytes.Buffer, extra ...string) *exec.Cmd {
	args := append([]string{"--state-dir", stateDir, "--control-socket", socket}, extra...)
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestChildDaemonProcess$")
	cmd.Env = append(os.Environ(), childDaemonArgs+"="+strings.Join(args, "\n"), "AIRTTY_HELPER_TOKEN=")
	cmd.Stderr = stderr
	return cmd
}

func assertLockedExit(t *testing.T, err error, stderr *bytes.Buffer) {
	t.Helper()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != netd.ExitCodeStateDirLocked ||
		!strings.Contains(stderr.String(), netd.ErrStateDirLocked.Error()) {
		t.Fatalf("daemon = %v, stderr %q; want exit %d with the lock message", err, stderr.String(), netd.ExitCodeStateDirLocked)
	}
}

func waitForSocket(t *testing.T, ctx context.Context, path string) os.FileInfo {
	t.Helper()
	for {
		if conn, err := net.Dial("unix", path); err == nil {
			_ = conn.Close()
			info, err := os.Lstat(path)
			if err != nil {
				t.Fatal(err)
			}
			return info
		}
		select {
		case <-ctx.Done():
			t.Fatalf("control socket %s never became reachable", path)
		case <-time.After(20 * time.Millisecond):
		}
	}
}

func stopChildDaemon(t *testing.T, cmd *exec.Cmd) {
	t.Helper()
	if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	if err := cmd.Wait(); err != nil {
		t.Fatalf("daemon exit after SIGTERM: %v", err)
	}
}

// The running netd keeps its socket and identity; a second without a lock wait
// exits at once with ExitCodeStateDirLocked and binds nothing. After the holder exits, the
// next start owns the state directory.
func TestSecondDaemonExitsWithoutTouchingTheRunningOne(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "c.sock")

	var firstErr bytes.Buffer
	first := startChildDaemon(t, ctx, stateDir, socket, &firstErr)
	published := waitForSocket(t, ctx, socket)

	var secondErr bytes.Buffer
	second := startChildDaemon(t, ctx, stateDir, socket, &secondErr, "--lock-wait=0")
	assertLockedExit(t, second.Wait(), &secondErr)
	if current, err := os.Lstat(socket); err != nil || !os.SameFile(current, published) {
		t.Fatalf("running daemon's socket replaced or removed: %v, %v", current, err)
	}
	waitForSocket(t, ctx, socket)

	stopChildDaemon(t, first)
	if _, err := os.Lstat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("exited daemon left its socket: Lstat error = %v (stderr %q)", err, firstErr.String())
	}
	var nextErr bytes.Buffer
	next := startChildDaemon(t, ctx, stateDir, socket, &nextErr)
	waitForSocket(t, ctx, socket)
	stopChildDaemon(t, next)
}

// A start that overlaps the previous instance's exit ends with one ready
// netd: a finite wait gives up with 75, a forever wait outlasts it and takes
// over once the holder exits, without the caller retrying.
func TestLockWaitTakesOverFromAnExitingHolder(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "w.sock")

	var holderErr bytes.Buffer
	holder := startChildDaemon(t, ctx, stateDir, socket, &holderErr, "--lock-wait=0")
	published := waitForSocket(t, ctx, socket)

	var waiterErr bytes.Buffer
	waiter := startChildDaemon(t, ctx, stateDir, socket, &waiterErr, "--lock-wait=forever")
	waiterExit := make(chan error, 1)
	go func() { waiterExit <- waiter.Wait() }()

	var finiteErr bytes.Buffer
	finite := startChildDaemon(t, ctx, stateDir, socket, &finiteErr, "--lock-wait=300ms")
	assertLockedExit(t, finite.Wait(), &finiteErr)
	select {
	case err := <-waiterExit:
		t.Fatalf("forever waiter exited while the lock was held: %v, stderr %q", err, waiterErr.String())
	default:
	}
	if current, err := os.Lstat(socket); err != nil || !os.SameFile(current, published) {
		t.Fatalf("waiters touched the holder's socket: %v, %v", current, err)
	}

	stopChildDaemon(t, holder)
	taken := waitForSocket(t, ctx, socket)
	if os.SameFile(taken, published) {
		t.Fatal("socket after takeover is still the old holder's")
	}
	var lateErr bytes.Buffer
	late := startChildDaemon(t, ctx, stateDir, socket, &lateErr, "--lock-wait=0")
	assertLockedExit(t, late.Wait(), &lateErr)

	if err := waiter.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	if err := <-waiterExit; err != nil {
		t.Fatalf("waiter exit after SIGTERM: %v, stderr %q", err, waiterErr.String())
	}
}

// With --exit-with-parent, closing the parent's end of the stdin pipe (what
// happens when the App exits or crashes) shuts netd down: it exits 0, removes
// its socket, and frees the state directory for the next start.
func TestExitWithParentShutsDownAtStdinEOF(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "p.sock")

	var childErr bytes.Buffer
	child := childDaemon(ctx, stateDir, socket, &childErr, "--lock-wait=0", "--exit-with-parent")
	pipe, err := child.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	waitForSocket(t, ctx, socket)

	if err := pipe.Close(); err != nil {
		t.Fatal(err)
	}
	if err := child.Wait(); err != nil {
		t.Fatalf("daemon exit after stdin EOF: %v, stderr %q", err, childErr.String())
	}
	if _, err := os.Lstat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("daemon left its socket after stdin EOF: Lstat error = %v", err)
	}
	var nextErr bytes.Buffer
	next := startChildDaemon(t, ctx, stateDir, socket, &nextErr, "--lock-wait=0")
	waitForSocket(t, ctx, socket)
	stopChildDaemon(t, next)
}

// A real netd whose executable is replaced while it hosts no session exits
// with ExitCodeBinaryReplaced within one check interval, having removed its
// socket and released the lock for the new build.
func TestReplacedExecutableExitsWithBinaryReplaced(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "x.sock")
	exe := filepath.Join(t.TempDir(), "sshmon-netd")
	copyExecutable(t, os.Args[0], exe)

	var childErr bytes.Buffer
	child := childDaemon(ctx, stateDir, socket, &childErr, "--lock-wait=0")
	child.Path, child.Args[0] = exe, exe
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	waitForSocket(t, ctx, socket)

	copyExecutable(t, os.Args[0], exe+".new")
	if err := os.Rename(exe+".new", exe); err != nil {
		t.Fatal(err)
	}
	err := child.Wait()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != netd.ExitCodeBinaryReplaced {
		t.Fatalf("daemon after replacement = %v, stderr %q; want exit %d", err, childErr.String(), netd.ExitCodeBinaryReplaced)
	}
	if _, err := os.Lstat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("restarting daemon left its socket: Lstat error = %v", err)
	}
	var nextErr bytes.Buffer
	next := startChildDaemon(t, ctx, stateDir, socket, &nextErr, "--lock-wait=0")
	waitForSocket(t, ctx, socket)
	stopChildDaemon(t, next)
}

func copyExecutable(t *testing.T, from, to string) {
	t.Helper()
	data, err := os.ReadFile(from)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(to, data, 0o755); err != nil {
		t.Fatal(err)
	}
}
