//go:build (!darwin && !windows) || ios

package bypass

import (
	"net"
	"syscall"
)

func makeStrictBindInterfaceControl(_ int, purpose EgressPurpose) func(network, address string, c syscall.RawConn) error {
	return func(_, _ string, _ syscall.RawConn) error {
		return RouteUnavailable(purpose, "physical interface binding unsupported on this platform", nil)
	}
}

func SetUDPConnBoundInterfaceStrict(_ *net.UDPConn, _ bool, ifIndex int) error {
	if ifIndex <= 0 {
		return nil
	}
	return RouteUnavailable(EgressMeshPeer, "physical interface binding unsupported on this platform", nil)
}
