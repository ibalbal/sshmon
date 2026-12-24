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
	"strconv"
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

// SIGTERM in the moment the control socket becomes connectable exits 0 and
// removes that socket. The handler is already armed, so the signal cannot
// fall through to the default kill.
func TestSIGTERMAfterTheSocketIsPublishedExitsZeroAndRemovesIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "s.sock")

	var stderr bytes.Buffer
	child := startChildDaemon(t, ctx, stateDir, socket, &stderr)
	waitForSocket(t, ctx, socket)
	if err := child.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	if err := child.Wait(); err != nil {
		t.Fatalf("daemon exit after SIGTERM: %v, stderr %q", err, stderr.String())
	}
	if code := child.ProcessState.ExitCode(); code != 0 {
		t.Fatalf("exit code = %d, want 0 (stderr %q)", code, stderr.String())
	}
	if _, err := os.Lstat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("exited daemon left its socket: Lstat error = %v", err)
	}
}

// SIGTERM while a second netd is waiting for the state-directory lock abandons
// the wait: exit 0, and the holder keeps the socket and the lock.
func TestSIGTERMWhileWaitingForTheLockExitsZeroWithoutTakingOver(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stateDir := t.TempDir()
	socket := filepath.Join(testkit.ShortSocketTempDir(t), "k.sock")

	var holderErr bytes.Buffer
	holder := startChildDaemon(t, ctx, stateDir, socket, &holderErr, "--lock-wait=0")
	published := waitForSocket(t, ctx, socket)

	var waiterErr bytes.Buffer
	waiter := startChildDaemon(t, ctx, stateDir, socket, &waiterErr, "--lock-wait=forever")
	waitUntilWaitingForStateLock(t, ctx, waiter, &waiterErr, stateDir, holder.Process.Pid)

	if err := waiter.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	if err := waiter.Wait(); err != nil {
		t.Fatalf("waiter exit after SIGTERM: %v, stderr %q", err, waiterErr.String())
	}
	if code := waiter.ProcessState.ExitCode(); code != 0 {
		t.Fatalf("waiter exit code = %d, want 0 (stderr %q)", code, waiterErr.String())
	}
	if current, err := os.Lstat(socket); err != nil || !os.SameFile(current, published) {
		t.Fatalf("holder socket changed: %v, %v", current, err)
	}
	waitForSocket(t, ctx, socket)
	if pid := stateLockHolderPID(stateDir); pid != holder.Process.Pid {
		t.Fatalf("state lock holder = %d, want %d", pid, holder.Process.Pid)
	}

	var blockedErr bytes.Buffer
	blocked := startChildDaemon(t, ctx, stateDir, socket, &blockedErr, "--lock-wait=0")
	assertLockedExit(t, blocked.Wait(), &blockedErr)
	stopChildDaemon(t, holder)
}

// stateLockFileName is the on-disk lock whose holder PID is the owner of the
// state directory. The waiter has it open and has not replaced that PID.
const stateLockFileName = "netd.lock"

func waitUntilWaitingForStateLock(t *testing.T, ctx context.Context, waiter *exec.Cmd, stderr *bytes.Buffer, stateDir string, holderPID int) {
	t.Helper()
	lockPath := filepath.Join(stateDir, stateLockFileName)
	for {
		if processHasOpenFile(waiter.Process.Pid, lockPath) && stateLockHolderPID(stateDir) == holderPID {
			return
		}
		if !processAlive(waiter.Process.Pid) {
			t.Fatalf("waiter exited before the lock wait: stderr %q", stderr.String())
		}
		select {
		case <-ctx.Done():
			t.Fatalf("pid %d never waited on %s", waiter.Process.Pid, lockPath)
		case <-time.After(20 * time.Millisecond):
		}
	}
}

func stateLockHolderPID(stateDir string) int {
	data, err := os.ReadFile(filepath.Join(stateDir, stateLockFileName))
	if err != nil {
		return 0
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil {
		return 0
	}
	return pid
}

func processAlive(pid int) bool {
	return syscall.Kill(pid, 0) == nil
}

func processHasOpenFile(pid int, path string) bool {
	want := resolvedPath(path)
	fdDir := filepath.Join("/proc", strconv.Itoa(pid), "fd")
	if fds, err := os.ReadDir(fdDir); err == nil {
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err == nil && resolvedPath(target) == want {
				return true
			}
		}
		return false
	}
	lsof, err := exec.LookPath("lsof")
	if err != nil {
		if _, statErr := os.Stat("/usr/sbin/lsof"); statErr == nil {
			lsof = "/usr/sbin/lsof"
		} else {
			return false
		}
	}
	lctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(lctx, lsof, "-a", "-p", strconv.Itoa(pid), "-Fn").Output()
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(out), "\n") {
		name, ok := strings.CutPrefix(line, "n")
		if !ok || name == "" {
			continue
		}
		if i := strings.Index(name, " ("); i >= 0 {
			name = name[:i]
		}
		if resolvedPath(name) == want {
			return true
		}
	}
	return false
}

func resolvedPath(path string) string {
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	return path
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
