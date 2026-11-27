//go:build !unix

package mobile

import "errors"

// OpenSFTPFD is unsupported on non-Unix platforms that lack POSIX AF_UNIX socketpair.
func (m *BridgeManager) OpenSFTPFD(_ string) (int32, error) {
	return -1, errors.New("in-process SFTP socketpair is only supported on Unix platforms")
}
