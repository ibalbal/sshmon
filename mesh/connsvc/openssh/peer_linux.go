package openssh

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

func verifyPeer(fd, expectedPID int) error {
	cred, err := unix.GetsockoptUcred(fd, unix.SOL_SOCKET, unix.SO_PEERCRED)
	if err != nil {
		return err
	}
	if int(cred.Pid) != expectedPID || int(cred.Uid) != os.Getuid() {
		return errors.New("OpenSSH helper control socket has an unexpected peer")
	}
	return nil
}
