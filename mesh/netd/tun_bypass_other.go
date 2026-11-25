//go:build !darwin || ios

// iOS (gomobile core) and non-macOS builds never pin sockets: the OS / Network Extension
// owns routing there and we must not second-guess it.

package netd

import (
	"net"
	"syscall"
)

func supportsPhysicalInterfaceBind() bool {
	return false
}

func makeBindInterfaceControl(_ int) func(network, address string, c syscall.RawConn) error {
	return nil
}

func setUDPConnBoundInterface(_ *net.UDPConn, _ bool, _ int) {}

func readRoutingTables() (v4 string, v6 string) {
	return "", ""
}

func discoverLocalNonFakeDNSServers() []string {
	return nil
}
