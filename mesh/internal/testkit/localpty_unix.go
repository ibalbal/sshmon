//go:build !windows

package testkit

import (
	"fmt"
)

func ShortTestBaseDir() string {
	return "/tmp"
}

func EchoExitCmd(marker string, code int) string {
	return fmt.Sprintf("echo %s && exit %d\n", marker, code)
}

func BeforeDetachCmd() string {
	return "printf 'BEFORE_%s_DROP\\n' 'OK'; (sleep 0.35; printf 'WHILE_%s_DETACHED\\n' 'OK') &\n"
}

func AfterResumeCmd() string {
	return "wait; printf 'AFTER_%s_RESUME\\n' 'OK' && exit 0\n"
}

func StepOneCmd() string {
	return "printf 'STEP_%s_ONE\\n' 'OK'\n"
}

func StepTwoExitCmd(code int) string {
	return fmt.Sprintf("printf 'STEP_%%s_TWO\\n' 'AFTER_DROP' && exit %d\n", code)
}
