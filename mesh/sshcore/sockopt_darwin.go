//go:build darwin

package sshcore

import (
	"net"
	"syscall"
)

const (
	ipTOSLowDelay          = 0x10   // IPTOS_LOWDELAY
	darwinSONetServiceType = 0x1116 // SO_NET_SERVICE_TYPE
	darwinNetServiceTypeVI = 3      // NET_SERVICE_TYPE_VI (WMM AC_VI interactive low-latency queue)
)

func applyDarwinInteractiveTCPFD(fd uintptr) {
	_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, darwinSONetServiceType, darwinNetServiceTypeVI)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS, ipTOSLowDelay)
	_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_TCLASS, ipTOSLowDelay)
}

// InteractiveTCPSocketControl configures low-delay QoS options on a TCP socket prior to connect.
func InteractiveTCPSocketControl(_, _ string, rawConn syscall.RawConn) error {
	if rawConn != nil {
		_ = rawConn.Control(applyDarwinInteractiveTCPFD)
	}
	return nil
}

// ApplyInteractiveTCPSocketOptions applies TCP_NODELAY, IP_TOS/IPV6_TCLASS LOWDELAY, and Darwin
// SO_NET_SERVICE_TYPE=NET_SERVICE_TYPE_VI on direct interactive TCP connections.
func ApplyInteractiveTCPSocketOptions(conn net.Conn) {
	tcpConn, ok := conn.(*net.TCPConn)
	if !ok || tcpConn == nil {
		return
	}
	_ = tcpConn.SetNoDelay(true)
	if rawConn, err := tcpConn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyDarwinInteractiveTCPFD)
	}
}
