//go:build !darwin && !linux && !freebsd

package netd

import "net"

func readConnMsgUDP(conn *net.UDPConn, buf, _ []byte) (int, int, *net.UDPAddr, error) {
	n, src, err := conn.ReadFromUDP(buf)
	return n, 0, src, err
}

func writeConnMsgUDP(conn *net.UDPConn, b, _ []byte, dst *net.UDPAddr) (int, int, error) {
	n, err := conn.WriteToUDP(b, dst)
	return n, 0, err
}

func filterNonPktInfoOOB(_ []byte) []byte {
	return nil
}

func parseUDPSegmentSizeFromOOB(_ []byte) uint16 {
	return 0
}
