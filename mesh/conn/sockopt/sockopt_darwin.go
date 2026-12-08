//go:build darwin

package sockopt

import (
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	ipTOSLowDelay          = 0x10   // IPTOS_LOWDELAY
	darwinSONetServiceType = 0x1116 // SO_NET_SERVICE_TYPE
	darwinNetServiceTypeVI = 3      // NET_SERVICE_TYPE_VI (WMM AC_VI interactive queue)
)

func applyLowDelayFD(fd uintptr) {
	_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, darwinSONetServiceType, darwinNetServiceTypeVI)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS, ipTOSLowDelay)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_TCLASS, ipTOSLowDelay)
}

func applyUDPFD(fd uintptr) {
	applyLowDelayFD(fd)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_RECVTOS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_RECVTCLASS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_DONTFRAG, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_DONTFRAG, 1)
}
