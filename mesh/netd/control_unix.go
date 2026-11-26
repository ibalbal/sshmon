//go:build !windows

package netd

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"
)

func listenControl(controlSocket string) (net.Listener, bool, error) {
	socketPath := ExpandPath(controlSocket)
	if socketPath == "" {
		return nil, false, errors.New("empty control socket path")
	}
	parentDir := filepath.Dir(socketPath)
	if err := EnsureSecureDir(parentDir); err != nil {
		return nil, false, err
	}
	_ = os.Remove(socketPath)

	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		return nil, false, fmt.Errorf("listen control socket %s: %w", socketPath, err)
	}
	if err := os.Chmod(socketPath, 0600); err != nil {
		_ = ln.Close()
		return nil, false, fmt.Errorf("chmod 0600 %s: %w", socketPath, err)
	}
	return ln, false, nil
}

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

func cleanupControlSocket(controlSocket string) {
	if controlSocket != "" {
		_ = os.Remove(ExpandPath(controlSocket))
	}
}
