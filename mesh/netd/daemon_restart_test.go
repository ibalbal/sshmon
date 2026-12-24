package netd

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/ptyhost"
)

// restartDaemon runs a daemon that watches a stand-in executable.
func restartDaemon(t *testing.T) (*Daemon, string) {
	t.Helper()
	exe := filepath.Join(t.TempDir(), "sshmon-netd")
	writeExecutable(t, exe, "build 1")
	d, err := NewDaemon(t.Context(), Config{
		StateDir: t.TempDir(), ControlSocket: filepath.Join(testkit.ShortSocketTempDir(t), "r.sock"),
		LANMulticastPort: -1, Executable: startedImage(t, exe),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	if err := d.Start(); err != nil {
		t.Fatal(err)
	}
	return d, exe
}

// writeExecutable installs content at path the way an updater does: a new
// file renamed over the old one, so the path gets a new inode.
func writeExecutable(t *testing.T, path, content string) {
	t.Helper()
	tmp := path + ".new"
	if err := os.WriteFile(tmp, []byte(content), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, path); err != nil {
		t.Fatal(err)
	}
}

// startedImage is the executable as a process records it when it starts.
func startedImage(t *testing.T, path string) ExecutableImage {
	t.Helper()
	image, err := StatExecutableImage(path)
	if err != nil {
		t.Fatal(err)
	}
	return image
}

// observeReplacement runs the two checks a replacement needs: the new file
// must look the same in consecutive checks (an executableCheckInterval apart).
func observeReplacement(d *Daemon) {
	d.checkExecutable()
	d.checkExecutable()
}

func shutdownRequested(d *Daemon) bool {
	select {
	case <-d.ShutdownCh():
		return true
	default:
		return false
	}
}

func fakeSession(t *testing.T, d *Daemon, id string) {
	t.Helper()
	_, _, err := d.ptyManager.GetOrCreate(id, ptyhost.Caller{Local: true}, ptyhost.CreateOptions{
		Starter: func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
			return testkit.NewFakePTYHandle(), nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
}

// An idle netd whose executable was replaced seals its PTY host and shuts
// down for ExitCodeBinaryReplaced; nothing is pending in its status.
func TestReplacedExecutableRestartsAnIdleDaemon(t *testing.T) {
	d, exe := restartDaemon(t)
	writeExecutable(t, exe, "build 2")
	observeReplacement(d)

	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatalf("idle daemon after replacement: shutdown=%v binaryReplaced=%v", shutdownRequested(d), d.BinaryReplaced())
	}
	if st := d.buildControlStatus(); st.PendingRestart != nil {
		t.Fatalf("restarting daemon reports pendingRestart %+v", st.PendingRestart)
	}
	if _, _, err := d.ptyManager.GetOrCreate("late", ptyhost.Caller{Local: true}, ptyhost.CreateOptions{}); !errors.Is(err, ptyhost.ErrHostSealed) {
		t.Fatalf("session launch while restarting: %v, want ErrHostSealed", err)
	}
}

// With PTY sessions, the restart waits: status carries pendingRestart with
// the live count, and the last session's end, not a poll, restarts netd.
func TestReplacedExecutableWaitsForTheLastSession(t *testing.T) {
	d, exe := restartDaemon(t)
	fakeSession(t, d, "one")
	fakeSession(t, d, "two")
	writeExecutable(t, exe, "build 2")
	observeReplacement(d)

	if shutdownRequested(d) || d.BinaryReplaced() {
		t.Fatal("daemon with PTY sessions shut down for a replaced executable")
	}
	raw, err := json.Marshal(d.buildControlStatus())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"pendingRestart":{"reason":"binaryReplaced","liveSessions":2,"sessions":["one","two"]}`) {
		t.Fatalf("status = %s; want pendingRestart with the 2 live sessions", raw)
	}

	d.ptyManager.TerminateSession("one")
	if shutdownRequested(d) {
		t.Fatal("daemon restarted with a session still live")
	}
	if st := d.buildControlStatus(); st.PendingRestart == nil || st.PendingRestart.LiveSessions != 1 {
		t.Fatalf("pendingRestart after one session ended = %+v; want 1 live session", st.PendingRestart)
	}
	d.ptyManager.TerminateSession("two")
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("last session's end did not restart the daemon")
	}
}

// Reading the file or changing its mode is not a replacement, nor is a file
// that is missing mid-install. A new file at the path is, once it appears.
// By design a touch that changes only mtime also counts (see executableStamp).
func TestExecutableCheckIgnoresAccessAndWaitsForAMissingFile(t *testing.T) {
	d, exe := restartDaemon(t)
	if _, err := os.ReadFile(exe); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(exe, 0o700); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if shutdownRequested(d) {
		t.Fatal("read or chmod counted as a replacement")
	}

	if err := os.Remove(exe); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if shutdownRequested(d) {
		t.Fatal("a missing executable counted as a replacement")
	}
	writeExecutable(t, exe, "build 1")
	observeReplacement(d)
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("a file reappearing at the path did not count as a replacement")
	}
}

// A touch changes mtime, which counts as a replacement: the stamp does not
// hash content (see executableStamp).
func TestTouchedExecutableCountsAsReplaced(t *testing.T) {
	d, exe := restartDaemon(t)
	later := time.Now().Add(time.Hour)
	if err := os.Chtimes(exe, later, later); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if !d.BinaryReplaced() {
		t.Fatal("an mtime change did not count as a replacement")
	}
}
