//go:build (!darwin || ios) && !linux

package openssh

import (
	"errors"
	"os"
)

func openJumpStderr(string) (*os.File, error) {
	return nil, errors.New("OpenSSH hosting is unavailable on this platform")
}

func lockDirectory(string) (*os.File, error) {
	return nil, errors.New("OpenSSH hosting is unavailable on this platform")
}

func ownedByCurrentUser(os.FileInfo) bool { return false }
func detachDialHelper() error {
	return errors.New("OpenSSH helper processes are unavailable on this platform")
}

func watchControlDirectory(string) (controlDirectoryWatch, error) {
	return nil, errors.New("OpenSSH hosting is unavailable on this platform")
}

func verifyPeer(int, int) error {
	return errors.New("OpenSSH helper peer verification is unavailable on this platform")
}
