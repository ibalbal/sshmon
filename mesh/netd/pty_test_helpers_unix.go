//go:build !windows

package netd

import (
	"fmt"
	"io"
	"os"
	"testing"

	"github.com/creack/pty"
)

func shortTestBaseDir() string {
	return "/tmp"
}

func openTestLocalPTY(t *testing.T, cols, rows uint16) (io.WriteCloser, *os.File, func()) {
	t.Helper()
	ptyMaster, ptySlave, err := pty.Open()
	if err != nil {
		t.Fatalf("pty.Open: %v", err)
	}
	_ = pty.Setsize(ptyMaster, &pty.Winsize{Cols: cols, Rows: rows})
	cleanup := func() {
		_ = ptyMaster.Close()
		_ = ptySlave.Close()
	}
	return ptyMaster, ptySlave, cleanup
}

func resizeTestLocalPTY(t *testing.T, master io.WriteCloser, cols, rows uint16) bool {
	t.Helper()
	f, ok := master.(*os.File)
	if !ok {
		return false
	}
	if err := pty.Setsize(f, &pty.Winsize{Cols: cols, Rows: rows}); err != nil {
		t.Fatalf("pty.Setsize(%dx%d): %v", cols, rows, err)
	}
	return true
}

func testEchoExitCmd(marker string, code int) string {
	return fmt.Sprintf("echo %s && exit %d\n", marker, code)
}

func testBeforeDetachCmd() string {
	return "printf 'BEFORE_%s_DROP\\n' 'OK'; (sleep 0.35; printf 'WHILE_%s_DETACHED\\n' 'OK') &\n"
}

func testAfterResumeCmd() string {
	return "wait; printf 'AFTER_%s_RESUME\\n' 'OK' && exit 0\n"
}

func testStepOneCmd() string {
	return "printf 'STEP_%s_ONE\\n' 'OK'\n"
}

func testStepTwoExitCmd(code int) string {
	return fmt.Sprintf("printf 'STEP_%%s_TWO\\n' 'AFTER_DROP' && exit %d\n", code)
}
