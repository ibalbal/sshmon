//go:build unix && !darwin

package mobile

import "syscall"

func configureSFTPSocketPairFDs(goFD, peerFD int) {
	const bufBytes = 256 * 1024
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_SNDBUF, bufBytes)
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_RCVBUF, bufBytes)
	_ = syscall.SetsockoptInt(peerFD, syscall.SOL_SOCKET, syscall.SO_SNDBUF, bufBytes)
	_ = syscall.SetsockoptInt(peerFD, syscall.SOL_SOCKET, syscall.SO_RCVBUF, bufBytes)
}
