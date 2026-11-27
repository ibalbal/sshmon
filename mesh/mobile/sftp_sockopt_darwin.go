//go:build darwin

package mobile

import "syscall"

func configureSFTPSocketPairFDs(goFD, peerFD int) {
	// Prevent SIGPIPE on either end of the anonymous kernel socketpair.
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_NOSIGPIPE, 1)
	_ = syscall.SetsockoptInt(peerFD, syscall.SOL_SOCKET, syscall.SO_NOSIGPIPE, 1)

	// Best-effort larger socket buffers for high-throughput SFTP packets.
	const bufBytes = 256 * 1024
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_SNDBUF, bufBytes)
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_RCVBUF, bufBytes)
	_ = syscall.SetsockoptInt(peerFD, syscall.SOL_SOCKET, syscall.SO_SNDBUF, bufBytes)
	_ = syscall.SetsockoptInt(peerFD, syscall.SOL_SOCKET, syscall.SO_RCVBUF, bufBytes)
}
