//go:build !darwin && !linux && !freebsd

package netd

import (
	"context"
	"net"
)

func listenMulticastSharedUDP(network, address string) (net.PacketConn, error) {
	var lc net.ListenConfig
	return lc.ListenPacket(context.Background(), network, address)
}
