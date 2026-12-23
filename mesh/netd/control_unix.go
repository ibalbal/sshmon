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

// publishControlSocket binds a temporary name, secures it, and renames it onto
// socketPath, so the public path appears only once it is listening with 0600.
// The rename also replaces a socket file left by a holder that was killed.
// The state directory lock keeps a live netd from ever being replaced here.
func publishControlSocket(tempPath, socketPath string) (net.Listener, error) {
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: tempPath, Net: "unix"})
	if err != nil {
		return nil, fmt.Errorf("listen on control socket %s: %w", tempPath, err)
	}
	if err := os.Chmod(tempPath, 0600); err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("chmod 0600 %s: %w", tempPath, err)
	}
	published, err := os.Lstat(tempPath)
	if err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("stat control socket %s: %w", tempPath, err)
	}
	if err := os.Rename(tempPath, socketPath); err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("publish control socket %s: %w", socketPath, err)
	}
	ln.SetUnlinkOnClose(false)
	return &publishedControlListener{UnixListener: ln, path: socketPath, published: published}, nil
}

// publishedControlListener owns the directory entry it published and nothing else.
type publishedControlListener struct {
	*net.UnixListener
	path      string
	published os.FileInfo
}

// The kernel's socket address still names the original temporary path.
func (l *publishedControlListener) Addr() net.Addr {
	return &net.UnixAddr{Name: l.path, Net: "unix"}
}

// Close stops listening and removes the public path only while it still names
// the socket this listener published.
func (l *publishedControlListener) Close() error {
	err := l.UnixListener.Close()
	if current, statErr := os.Lstat(l.path); statErr == nil && os.SameFile(current, l.published) {
		_ = os.Remove(l.path)
	}
	return err
}
