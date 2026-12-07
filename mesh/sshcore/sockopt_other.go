//go:build !darwin && !linux

package sshcore

import (
	"net"
	"syscall"
)

// InteractiveTCPSocketControl is a no-op on platforms without Darwin/Linux QoS socket options.
func InteractiveTCPSocketControl(_, _ string, _ syscall.RawConn) error {
	return nil
}

// ApplyInteractiveTCPSocketOptions enables TCP_NODELAY on direct interactive TCP connections.
func ApplyInteractiveTCPSocketOptions(conn net.Conn) {
	tcpConn, ok := conn.(*net.TCPConn)
	if !ok || tcpConn == nil {
		return
	}
	_ = tcpConn.SetNoDelay(true)
}
