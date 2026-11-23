//go:build !darwin && !linux

package netd

import "net"

func applyInteractiveUDPSocketOptions(_ *net.UDPConn) {}

func applyInteractiveTCPSocketOptions(conn *net.TCPConn) {
	if conn == nil {
		return
	}
	_ = conn.SetNoDelay(true)
}
