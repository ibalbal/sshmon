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
	parentPrefix, socketName := filepath.Split(socketPath)
	var suffix [4]byte
	rand.Read(suffix[:])
	tempName := ".c" + hex.EncodeToString(suffix[:])
	if tempName == socketName {
		tempName = ".s" + tempName[2:]
	}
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
	// Track a successful bind separately so a listen failure can remove the
	// socket we created and a failed bind leaves any pre-existing file alone.
	syscall.ForkLock.RLock()
	fd, err := syscall.Socket(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err == nil {
		syscall.CloseOnExec(fd)
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return nil, fmt.Errorf("open control socket %s: %w", tempPath, err)
	}
	file := os.NewFile(uintptr(fd), tempPath)
	defer file.Close()
	if err := syscall.Bind(fd, &syscall.SockaddrUnix{Name: tempPath}); err != nil {
		return nil, fmt.Errorf("bind control socket %s: %w", tempPath, err)
	}
	published := false
	defer func() {
		if !published {
			_ = os.Remove(tempPath)
		}
	}()
	if err := syscall.Listen(fd, syscall.SOMAXCONN); err != nil {
		return nil, fmt.Errorf("listen on control socket %s: %w", tempPath, err)
	}
	if err := os.Chmod(tempPath, 0600); err != nil {
		return nil, fmt.Errorf("chmod 0600 %s: %w", tempPath, err)
	}
	listener, err := net.FileListener(file)
	if err != nil {
		return nil, fmt.Errorf("adopt control listener %s: %w", tempPath, err)
	}
	ln := listener.(*net.UnixListener)
	ln.SetUnlinkOnClose(false)
	if err := os.Rename(tempPath, socketPath); err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("publish control socket %s: %w", socketPath, err)
	}
	published = true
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
