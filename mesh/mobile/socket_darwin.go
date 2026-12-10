//go:build darwin

package mobile

import "syscall"

func setClientSocketOptions(fd int) error {
	return syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_NOSIGPIPE, 1)
}
