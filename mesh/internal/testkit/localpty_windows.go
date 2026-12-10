//go:build windows

package testkit

import (
	"fmt"
	"os"
	"path/filepath"
	"sshmon/mesh/internal/winshell"
	"strings"
)

func ShortTestBaseDir() string {
	return os.TempDir()
}

func IsWindowsPowerShell() bool {
	exe, _ := winshell.Resolve()
	base := strings.ToLower(filepath.Base(exe))
	return strings.Contains(base, "pwsh") || strings.Contains(base, "powershell")
}

func EchoExitCmd(marker string, code int) string {
	if IsWindowsPowerShell() {
		mid := len(marker) / 2
		return fmt.Sprintf("Write-Output ('%s' + '%s'); exit %d\r\n", marker[:mid], marker[mid:], code)
	}
	return fmt.Sprintf("echo %s & exit %d\r\n", marker, code)
}

func BeforeDetachCmd() string {
	if IsWindowsPowerShell() {
		return "Write-Output ('BEFORE_' + 'OK' + '_DROP'); Start-Sleep -Milliseconds 500; Write-Output ('WHILE_' + 'OK' + '_DETACHED')\r\n"
	}
	return "echo BEFORE_OK_DROP & ping -n 2 127.0.0.1 >nul & echo WHILE_OK_DETACHED\r\n"
}

func AfterResumeCmd() string {
	if IsWindowsPowerShell() {
		return "Write-Output ('AFTER_' + 'OK' + '_RESUME'); exit 0\r\n"
	}
	return "echo AFTER_OK_RESUME & exit 0\r\n"
}

func StepOneCmd() string {
	if IsWindowsPowerShell() {
		return "Write-Output ('STEP_' + 'OK' + '_ONE')\r\n"
	}
	return "echo STEP_OK_ONE\r\n"
}

func StepTwoExitCmd(code int) string {
	if IsWindowsPowerShell() {
		return fmt.Sprintf("Write-Output ('STEP_' + 'AFTER_DROP' + '_TWO'); exit %d\r\n", code)
	}
	return fmt.Sprintf("echo STEP_AFTER_DROP_TWO & exit %d\r\n", code)
}
