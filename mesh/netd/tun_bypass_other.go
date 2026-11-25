//go:build !darwin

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

func discoverDefaultPhysicalInterfaceNames() (v4 []string, v6 []string) {
	return nil, nil
}

func discoverLocalNonFakeDNSServers() []string {
	return nil
}
