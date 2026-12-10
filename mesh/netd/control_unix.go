//go:build !windows

package netd

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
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

func cleanupControlSocket(controlSocket string) {
	if controlSocket != "" {
		_ = os.Remove(ExpandPath(controlSocket))
	}
}
