//go:build darwin && !ios

package bypass

import (
	"net"
	"strings"
	"syscall"
)

// makeStrictBindInterfaceControl pins one socket to ifIndex via IP_BOUND_IF / IPV6_BOUND_IF
// and fails closed with ErrRouteUnavailable if setsockopt or raw socket control fails.
func makeStrictBindInterfaceControl(ifIndex int, purpose EgressPurpose) func(network, address string, c syscall.RawConn) error {
	if ifIndex <= 0 || darwinBindRejected.Load() {
		return func(_, _ string, _ syscall.RawConn) error {
			return RouteUnavailable(purpose, "physical interface binding unavailable", nil)
		}
	}
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
			} else {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
			}
		}); err != nil {
			if isSocketBypassBlockedError(err) {
				darwinBindRejected.Store(true)
			}
			return formatStrictBindErr(purpose, ifIndex, err)
		}
		if sockErr != nil {
			if isSocketBypassBlockedError(sockErr) {
				darwinBindRejected.Store(true)
			}
			return formatStrictBindErr(purpose, ifIndex, sockErr)
		}
		return nil
	}
}

// SetUDPConnBoundInterfaceStrict pins conn to ifIndex (>0) via IP_BOUND_IF / IPV6_BOUND_IF
// (or clears binding when ifIndex == 0) and returns an error matching ErrRouteUnavailable
// whenever strict binding fails.
func SetUDPConnBoundInterfaceStrict(conn *net.UDPConn, isV6 bool, ifIndex int) error {
	if conn == nil {
		return RouteUnavailable(EgressMeshPeer, "udp socket is nil", nil)
	}
	if ifIndex < 0 {
		ifIndex = 0
	}
	if ifIndex > 0 && darwinBindRejected.Load() {
		return RouteUnavailable(EgressMeshPeer, "physical interface binding unavailable", nil)
	}
	rawConn, err := conn.SyscallConn()
	if err != nil {
		return formatStrictBindErr(EgressMeshPeer, ifIndex, err)
	}
	var sockErr error
	if err := rawConn.Control(func(fd uintptr) {
		if isV6 {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, darwinIPv6BoundIF, ifIndex)
		} else {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIndex)
		}
	}); err != nil {
		if ifIndex > 0 && isSocketBypassBlockedError(err) {
			darwinBindRejected.Store(true)
		}
		return formatStrictBindErr(EgressMeshPeer, ifIndex, err)
	}
	if sockErr != nil {
		if ifIndex > 0 && isSocketBypassBlockedError(sockErr) {
			darwinBindRejected.Store(true)
		}
		return formatStrictBindErr(EgressMeshPeer, ifIndex, sockErr)
	}
	return nil
}
