//go:build (!darwin && !windows) || ios

// iOS (gomobile core) and Linux/other builds never pin sockets: the OS / Network Extension
// owns routing there and we must not second-guess it.

package bypass

import (
	"errors"
	"net"
	"net/netip"
	"syscall"
)

func SupportsPhysicalInterfaceBind() bool {
	return false
}

func makeBindInterfaceControl(_ int) func(network, address string, c syscall.RawConn) error {
	return nil
}

func SetUDPConnBoundInterface(_ *net.UDPConn, _ bool, _ int) {}

func readRoutingSnapshot() RoutingSnapshot {
	return RoutingSnapshot{}
}

func DefaultGatewayIPv4() netip.Addr {
	return netip.Addr{}
}

func discoverLocalNonFakeDNSServers() []string {
	return nil
}

func invalidatePlatformTUNCache() {}

func IsPlatformVirtualInterface(iface net.Interface) bool {
	return IsVirtualInterfaceName(iface.Name)
}

func lookupPlatformBestRoute(_ netip.Addr) (routeEntry, bool) {
	return routeEntry{}, false
}

func isSocketBypassBlockedError(err error) bool {
	return errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM)
}
