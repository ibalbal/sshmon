//go:build !windows

package netd

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// Darwin's sun_path has room for 104 bytes, including the terminating NUL.
const controlSocketPathSize = 104

func listenControl(controlSocket string) (net.Listener, bool, error) {
	socketPath := ExpandPath(controlSocket)
	if socketPath == "" {
		return nil, false, errors.New("empty control socket path")
	}
	if len(socketPath) >= controlSocketPathSize {
		return nil, false, fmt.Errorf("control socket path %s: %w", socketPath, syscall.ENAMETOOLONG)
	}
	parentPrefix, _ := filepath.Split(socketPath)
	var suffix [4]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return nil, false, fmt.Errorf("generate temporary control socket name: %w", err)
	}
	tempName := ".c" + hex.EncodeToString(suffix[:])
	// Keep the caller's directory spelling so both paths traverse the same
	// directory, even when a symlink is followed by a ".." component.
	tempPath := parentPrefix + tempName
	if len(tempPath) >= controlSocketPathSize {
		return nil, false, fmt.Errorf("temporary control socket path %s: %w", tempPath, syscall.ENAMETOOLONG)
	}
	parentDir := strings.TrimRight(parentPrefix, "/")
	if parentDir == "" {
		if parentPrefix == "" {
			parentDir = "."
		} else {
			parentDir = "/"
		}
	}
	if err := EnsureSecureDir(parentDir); err != nil {
		return nil, false, err
	}

	ln, err := publishControlSocket(tempPath, socketPath)
	return ln, false, err
}

func publishControlSocket(tempPath, socketPath string) (net.Listener, error) {
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: tempPath, Net: "unix"})
	if err != nil {
		return nil, fmt.Errorf("listen on control socket %s: %w", tempPath, err)
	}
	if err := os.Chmod(tempPath, 0600); err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("chmod 0600 %s: %w", tempPath, err)
	}
	if err := os.Rename(tempPath, socketPath); err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("publish control socket %s: %w", socketPath, err)
	}
	ln.SetUnlinkOnClose(false)
	return &publishedControlListener{UnixListener: ln, path: socketPath}, nil
}

type publishedControlListener struct {
	*net.UnixListener
	path string
}

// The kernel's socket address still names the original temporary path.
func (l *publishedControlListener) Addr() net.Addr {
	return &net.UnixAddr{Name: l.path, Net: "unix"}
}

func cleanupControlSocket(controlSocket string) {
	if controlSocket != "" {
		_ = os.Remove(ExpandPath(controlSocket))
	}
}
