//go:build !unix

package mobile

import (
	"errors"
	"net"
)

func openConnSocketpair() (int, net.Conn, error) {
	return -1, nil, errors.New("mobile connection socketpairs require Unix")
}

func closeConnFD(int) {}
