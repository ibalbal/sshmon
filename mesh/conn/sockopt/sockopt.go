package sockopt

import (
	"net"
	"syscall"
)

// InteractiveTCPControl is a net.Dialer.Control hook that marks an interactive
// TCP socket as low-delay before connect.
func InteractiveTCPControl(_, _ string, rawConn syscall.RawConn) error {
	if rawConn != nil {
		_ = rawConn.Control(applyLowDelayFD)
	}
	return nil
}

// ApplyInteractiveTCP enables TCP_NODELAY and low-delay QoS on an established
// interactive TCP connection. Non-TCP connections are left untouched.
func ApplyInteractiveTCP(conn net.Conn) {
	tcpConn, ok := conn.(*net.TCPConn)
	if !ok || tcpConn == nil {
		return
	}
	_ = tcpConn.SetNoDelay(true)
	if rawConn, err := tcpConn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyLowDelayFD)
	}
}

// ApplyInteractiveUDP applies low-delay QoS, ECN/TOS reception and
// don't-fragment / PMTU probing to a magicsock UDP socket.
func ApplyInteractiveUDP(conn *net.UDPConn) {
	if conn == nil {
		return
	}
	if rawConn, err := conn.SyscallConn(); err == nil {
		_ = rawConn.Control(applyUDPFD)
	}
}
