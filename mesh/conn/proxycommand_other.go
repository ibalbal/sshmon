//go:build !unix || ios

package conn

import (
	"context"
	"net"
)

func dialProxyCommand(context.Context, string, string) (net.Conn, error) {
	return nil, ErrOpenSSHUnsupported
}
