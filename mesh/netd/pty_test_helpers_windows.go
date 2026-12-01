//go:build windows

package netd

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func shortTestBaseDir() string {
	return os.TempDir()
}

func openTestLocalPTY(t *testing.T, _, _ uint16) (io.WriteCloser, *os.File, func()) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	cleanup := func() {
		_ = w.Close()
		_ = r.Close()
	}
	return w, r, cleanup
}

func resizeTestLocalPTY(_ *testing.T, _ io.WriteCloser, _, _ uint16) bool {
	return false
}

func isWindowsPowerShell() bool {
	exe, _ := resolveWindowsShell()
	base := strings.ToLower(filepath.Base(exe))
	return strings.Contains(base, "pwsh") || strings.Contains(base, "powershell")
}

func testEchoExitCmd(marker string, code int) string {
	if isWindowsPowerShell() {
		mid := len(marker) / 2
		return fmt.Sprintf("Write-Output ('%s' + '%s'); exit %d\r\n", marker[:mid], marker[mid:], code)
	}
	return fmt.Sprintf("echo %s & exit %d\r\n", marker, code)
}

func testBeforeDetachCmd() string {
	if isWindowsPowerShell() {
		return "Write-Output ('BEFORE_' + 'OK' + '_DROP'); Start-Sleep -Milliseconds 500; Write-Output ('WHILE_' + 'OK' + '_DETACHED')\r\n"
	}
	return "echo BEFORE_OK_DROP & ping -n 2 127.0.0.1 >nul & echo WHILE_OK_DETACHED\r\n"
}

func testAfterResumeCmd() string {
	if isWindowsPowerShell() {
		return "Write-Output ('AFTER_' + 'OK' + '_RESUME'); exit 0\r\n"
	}
	return "echo AFTER_OK_RESUME & exit 0\r\n"
}

func testStepOneCmd() string {
	if isWindowsPowerShell() {
		return "Write-Output ('STEP_' + 'OK' + '_ONE')\r\n"
	}
	return "echo STEP_OK_ONE\r\n"
}

func testStepTwoExitCmd(code int) string {
	if isWindowsPowerShell() {
		return fmt.Sprintf("Write-Output ('STEP_' + 'AFTER_DROP' + '_TWO'); exit %d\r\n", code)
	}
	return fmt.Sprintf("echo STEP_AFTER_DROP_TWO & exit %d\r\n", code)
}
