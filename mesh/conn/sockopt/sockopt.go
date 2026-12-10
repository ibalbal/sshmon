package sockopt

import (
	"net"
	"syscall"
)

const sshTransportNotsentLowat = 16 * 1024

// SSHTransportTCPControl applies the shared SSH transport options before connect.
func SSHTransportTCPControl(_, _ string, rawConn syscall.RawConn) error {
	if rawConn != nil {
		_ = rawConn.Control(applySSHTransportFD)
	}
	return nil
}

// ApplySSHTransportTCP applies the shared SSH transport options to an open TCP
// connection. Other connection types are left untouched.
func ApplySSHTransportTCP(conn net.Conn) {
	tcpConn, ok := conn.(*net.TCPConn)
	if !ok || tcpConn == nil {
		return
	}
	_ = tcpConn.SetNoDelay(true)
	if rawConn, err := tcpConn.SyscallConn(); err == nil {
		_ = rawConn.Control(applySSHTransportFD)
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
