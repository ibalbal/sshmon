//go:build linux

package netd

import (
	"net"
	"syscall"
)

const ipTOSLowDelay = 0x10 // IPTOS_LOWDELAY

func applyLinuxLowDelayFD(fd uintptr) {
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS, ipTOSLowDelay)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_TCLASS, ipTOSLowDelay)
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
