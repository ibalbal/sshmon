//go:build !windows

package netd

import (
	"os"
	"testing"
)

// Execute bits that are not this process's do not make a replacement: a file
// mode 0o011 has execute bits, but its owner (this user) may not run it.
func TestReplacementNeedsAFileThisProcessMayExecute(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root may execute any file with an execute bit")
	}
	d, exe := restartDaemon(t)
	tmp := exe + ".new"
	if err := os.WriteFile(tmp, []byte("complete, executable by others only"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(tmp, 0o011); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, exe); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if shutdownRequested(d) {
		t.Fatal("a file this process may not execute counted as a replacement")
	}
	if err := os.Chmod(exe, 0o744); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("a stable file this process may execute did not restart the idle daemon")
	}
}
