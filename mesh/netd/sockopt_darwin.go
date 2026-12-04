//go:build darwin

package netd

import (
	"net"
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	ipTOSLowDelay          = 0x10   // IPTOS_LOWDELAY
	darwinSONetServiceType = 0x1116 // SO_NET_SERVICE_TYPE
	darwinNetServiceTypeVI = 3      // NET_SERVICE_TYPE_VI (WMM AC_VI interactive low-latency queue)
)

func applyDarwinLowDelayFD(fd uintptr) {
	_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, darwinSONetServiceType, darwinNetServiceTypeVI)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS, ipTOSLowDelay)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_TCLASS, ipTOSLowDelay)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_RECVTOS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_RECVTCLASS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_DONTFRAG, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_DONTFRAG, 1)
}

func applyInteractiveUDPSocketOptions(conn *net.UDPConn) {
	if conn == nil {
		return
	}
	if rawConn, err := conn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyDarwinLowDelayFD)
	}
}

func applyInteractiveTCPSocketOptions(conn *net.TCPConn) {
	if conn == nil {
		return
	}
	_ = conn.SetNoDelay(true)
	if rawConn, err := conn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyDarwinLowDelayFD)
	}
}
