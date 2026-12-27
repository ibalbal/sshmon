//go:build windows

package bypass

import (
	"net"
	"strings"
	"syscall"

	"golang.org/x/sys/windows"
)

// makeStrictBindInterfaceControl pins one socket to ifIndex via IP_UNICAST_IF / IPV6_UNICAST_IF
// and fails closed with ErrRouteUnavailable if setsockopt or raw socket control fails.
func makeStrictBindInterfaceControl(ifIndex int, purpose EgressPurpose) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 {
		return func(_, _ string, _ syscall.RawConn) error {
			return RouteUnavailable(purpose, "physical interface binding unavailable", nil)
		}
	}
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, winIPv6UnicastIF, ifIndex)
			} else {
				sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, winIPUnicastIF, int(htonl32(uint32(ifIndex))))
			}
		}); err != nil {
			return formatStrictBindErr(purpose, ifIndex, err)
		}
		if sockErr != nil {
			return formatStrictBindErr(purpose, ifIndex, sockErr)
		}
		return nil
	}
}

// SetUDPConnBoundInterfaceStrict pins conn to ifIndex (>0) via IP_UNICAST_IF / IPV6_UNICAST_IF
// (or clears binding when ifIndex == 0) and returns an error matching ErrRouteUnavailable
// whenever strict binding fails.
func SetUDPConnBoundInterfaceStrict(conn *net.UDPConn, isV6 bool, ifIndex int) error {
	if conn == nil {
		return RouteUnavailable(EgressMeshPeer, "udp socket is nil", nil)
	}
	if ifIndex < 0 {
		ifIndex = 0
	}
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return formatStrictBindErr(EgressMeshPeer, ifIndex, err)
	}
	var sockErr error
	if err := rawConn.Control(func(fd uintptr) {
		if isV6 {
			sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, winIPv6UnicastIF, ifIndex)
		} else {
			sockErr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, winIPUnicastIF, int(htonl32(uint32(ifIndex))))
		}
	}); err != nil {
		return formatStrictBindErr(EgressMeshPeer, ifIndex, err)
	}
	if sockErr != nil {
		return formatStrictBindErr(EgressMeshPeer, ifIndex, sockErr)
	}
	return nil
}
