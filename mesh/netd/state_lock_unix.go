//go:build !windows

package netd

import (
	"errors"
	"os"
	"syscall"
)

var errLockHeld = syscall.EWOULDBLOCK

func lockFileExclusive(file *os.File) error {
	for {
		err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if !errors.Is(err, syscall.EINTR) {
			return err
		}
	}
}
