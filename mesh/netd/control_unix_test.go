//go:build !windows

package netd

import (
	"context"
	"errors"
	"fmt"
	"net"
	"time"
)

func dialControl(ctx context.Context, controlSocket string) (net.Conn, error) {
	sockPath := ExpandPath(controlSocket)
	if sockPath == "" {
		return nil, errors.New("--control-socket is required")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("connect control socket %s: %w", sockPath, err)
	}
	return conn, nil
}
