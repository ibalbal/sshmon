//go:build linux

package netd

import (
	"net"
	"syscall"

	"golang.org/x/sys/unix"
)

const ipTOSLowDelay = 0x10 // IPTOS_LOWDELAY

func applyLinuxLowDelayFD(fd uintptr) {
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS, ipTOSLowDelay)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_TCLASS, ipTOSLowDelay)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_RECVTOS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_RECVTCLASS, 1)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_MTU_DISCOVER, unix.IP_PMTUDISC_PROBE)
	_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_MTU_DISCOVER, unix.IPV6_PMTUDISC_PROBE)
}

func applyInteractiveUDPSocketOptions(conn *net.UDPConn) {
	if conn == nil {
		return
	}
	if rawConn, err := conn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyLinuxLowDelayFD)
	}
}

func applyInteractiveTCPSocketOptions(conn *net.TCPConn) {
	if conn == nil {
		return
	}
	_ = conn.SetNoDelay(true)
	if rawConn, err := conn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyLinuxLowDelayFD)
	}
}
