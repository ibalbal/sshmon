package netd

import (
	"context"
	"net"

	"sshmon/mesh/sshcore"
)

// SetDirectDialForTest overrides outbound direct TCP dialing for in-process unit tests.
func (m *NativeSSHManager) SetDirectDialForTest(fn func(ctx context.Context, addr string) (net.Conn, error)) {
	m.directDialOverride = fn
}

// tcpTransportNetd adapts a plain dial func to sshcore.TransportFunc for tests.
func tcpTransportNetd(dial func(ctx context.Context, addr string) (net.Conn, error)) sshcore.TransportFunc {
	return func(ctx context.Context, addr string, _ sshcore.TransportHint) (net.Conn, error) {
		return dial(ctx, addr)
	}
}
