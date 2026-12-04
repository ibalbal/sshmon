//go:build !unix || ios

package sshcore

import (
	"context"
	"errors"
	"net"
)

func dialMeshSubnetOverControlSocket(_ context.Context, _, _, _ string) (net.Conn, error) {
	return nil, errors.New("mesh unix control socket bridge is unavailable on this platform")
}

func dialMeshHostSSHOverControlSocket(_ context.Context, _, _ string) (net.Conn, error) {
	return nil, errors.New("mesh unix control socket bridge is unavailable on this platform")
}
