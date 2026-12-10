//go:build !ios

package openssh

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

func verifyPeer(fd, expectedPID int) error {
	pid, err := unix.GetsockoptInt(fd, unix.SOL_LOCAL, unix.LOCAL_PEERPID)
	if err != nil {
		return err
	}
	cred, err := unix.GetsockoptXucred(fd, unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	if err != nil {
		return err
	}
	if pid != expectedPID || int(cred.Uid) != os.Getuid() {
		return errors.New("OpenSSH helper control socket has an unexpected peer")
	}
	return nil
}
