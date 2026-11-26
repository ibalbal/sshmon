//go:build (!darwin && !windows) || ios

// iOS (gomobile core) and Linux/other builds never pin sockets: the OS / Network Extension
// owns routing there and we must not second-guess it.

package netd

import (
	"errors"
	"net"
	"net/netip"
	"syscall"
)

func supportsPhysicalInterfaceBind() bool {
	return false
}

func makeBindInterfaceControl(_ int) func(network, address string, c syscall.RawConn) error {
	return nil
}

func setUDPConnBoundInterface(_ *net.UDPConn, _ bool, _ int) {}

func readRoutingSnapshot() routingSnapshot {
	return routingSnapshot{}
}

func discoverLocalNonFakeDNSServers() []string {
	return nil
}

func invalidatePlatformTUNCache() {}

func isPlatformVirtualInterface(iface net.Interface) bool {
	return isVirtualInterfaceName(iface.Name)
}

func lookupPlatformBestRoute(_ netip.Addr) (routeEntry, bool) {
	return routeEntry{}, false
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, syscall.EACCES) ||
		errors.Is(err, syscall.EPERM) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.EHOSTUNREACH)
}
