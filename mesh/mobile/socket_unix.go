//go:build unix

package mobile

import (
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
)

func openConnSocketpair() (int, net.Conn, error) {
	// ForkLock prevents a Go child process from inheriting either of the
	// descriptors between socketpair and setting close-on-exec.
	syscall.ForkLock.RLock()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err == nil {
		syscall.CloseOnExec(fds[0])
		syscall.CloseOnExec(fds[1])
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return -1, nil, fmt.Errorf("mobile socketpair: %w", err)
	}
	// Both ends: the archive no longer ignores SIGPIPE process-wide, so neither
	// Swift nor Go writes may raise it when the peer has closed.
	if err := errors.Join(setClientSocketOptions(fds[0]), setClientSocketOptions(fds[1])); err != nil {
		closeConnFD(fds[0])
		closeConnFD(fds[1])
		return -1, nil, fmt.Errorf("mobile socket options: %w", err)
	}
	file := os.NewFile(uintptr(fds[1]), "mobile connection")
	server, err := net.FileConn(file)
	_ = file.Close() // FileConn owns a duplicate.
	if err != nil {
		closeConnFD(fds[0])
		return -1, nil, fmt.Errorf("mobile server socket: %w", err)
	}
	return fds[0], server, nil
}

func closeConnFD(fd int) { _ = syscall.Close(fd) }
