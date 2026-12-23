//go:build !windows

package netd

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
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

func TestListenControlPublishesReadySocket(t *testing.T) {
	for _, replaceStaleSocket := range []bool{false, true} {
		name := "new socket"
		if replaceStaleSocket {
			name = "replace stale socket"
		}
		t.Run(name, func(t *testing.T) {
			dir := testkit.ShortSocketTempDir(t)
			path := filepath.Join(dir, "c.sock")
			var previous os.FileInfo
			if replaceStaleSocket {
				stale, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
				if err != nil {
					t.Fatal(err)
				}
				stale.SetUnlinkOnClose(false)
				if err := stale.Close(); err != nil {
					t.Fatal(err)
				}
				previous, err = os.Lstat(path)
				if err != nil {
					t.Fatal(err)
				}
			}

			observerStarted := make(chan struct{})
			listenFinished := make(chan struct{})
			observed := make(chan error, 1)
			go func() {
				observed <- observePublishedControlSocket(path, previous, observerStarted, listenFinished)
			}()
			<-observerStarted
			ln, requireToken, err := listenControl(path)
			close(listenFinished)
			observationErr := <-observed
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = ln.Close() })
			if observationErr != nil {
				t.Fatal(observationErr)
			}
			if requireToken {
				t.Error("Unix control socket unexpectedly requires a token")
			}
			if got := ln.Addr().String(); got != path {
				t.Errorf("listener address = %q, want %q", got, path)
			}
			if err := ln.Close(); err != nil {
				t.Fatal(err)
			}
			entries, err := os.ReadDir(dir)
			if err != nil || len(entries) != 0 {
				t.Fatalf("after listener close, directory entries = %v, error = %v, want the published socket removed", entries, err)
			}
		})
	}
}

func observePublishedControlSocket(path string, previous os.FileInfo, observerStarted chan struct{}, listenFinished <-chan struct{}) error {
	for {
		finished := false
		select {
		case <-listenFinished:
			finished = true
		default:
		}
		info, err := os.Lstat(path)
		if observerStarted != nil {
			close(observerStarted)
			observerStarted = nil
		}
		switch {
		case err == nil && (previous == nil || !os.SameFile(previous, info)):
			// Use the mode observed on the first Lstat and connect exactly once.
			conn, err := net.Dial("unix", path)
			if err != nil {
				return fmt.Errorf("first dial of published control socket: %w", err)
			}
			defer conn.Close()
			if info.Mode() != os.ModeSocket|0600 {
				return fmt.Errorf("first observed socket mode = %v, want socket with 0600", info.Mode())
			}
			return nil
		case err != nil && (previous != nil || !errors.Is(err, os.ErrNotExist)):
			return fmt.Errorf("observe control socket: %w", err)
		case finished:
			return errors.New("listenControl finished without publishing a new socket")
		}
	}
}

func TestListenControlRejectsOverlengthTemporaryPath(t *testing.T) {
	base := testkit.ShortSocketTempDir(t)
	parentLength := controlSocketPathSize - len("/.c00000000")
	dir := filepath.Join(base, strings.Repeat("x", parentLength-len(base)-1))
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	// The public name fits, but a temporary name in the same directory cannot.
	path := filepath.Join(dir, "c.sock")
	ln, _, err := listenControl(path)
	if ln != nil {
		_ = ln.Close()
		t.Fatal("overlength temporary path unexpectedly opened a listener")
	}
	if !errors.Is(err, syscall.ENAMETOOLONG) || !strings.Contains(err.Error(), "temporary control socket path") {
		t.Fatalf("listenControl error = %v, want overlength temporary socket path", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 {
		t.Fatalf("directory entries = %v, error = %v, want empty directory", entries, err)
	}
}

func TestListenControlCleansUpFailedPublication(t *testing.T) {
	dir := testkit.ShortSocketTempDir(t)
	path := filepath.Join(dir, "c.sock")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	ln, _, err := listenControl(path)
	if ln != nil {
		_ = ln.Close()
		t.Fatal("publishing over a directory unexpectedly opened a listener")
	}
	if err == nil || !strings.Contains(err.Error(), "publish control socket") {
		t.Fatalf("listenControl error = %v, want publication failure", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != filepath.Base(path) || !entries[0].IsDir() {
		t.Fatalf("directory entries = %v, error = %v, want only original directory", entries, err)
	}
}

func TestListenControlSecuresPublicationDirectory(t *testing.T) {
	dir := testkit.ShortSocketTempDir(t)
	publicationDir := filepath.Join(dir, "run")
	nested := filepath.Join(publicationDir, "nested")
	if err := os.MkdirAll(nested, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(publicationDir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(nested, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	path := dir + "/link/../c.sock"
	ln, _, err := listenControl(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	info, err := os.Stat(publicationDir)
	if err != nil {
		t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != 0700 {
		t.Errorf("publication directory permissions = %04o, want 0700", got)
	}
	conn, err := net.Dial("unix", filepath.Join(publicationDir, "c.sock"))
	if err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
}

// A closing listener must not delete a path that now names another socket.
// Within one state directory the lock makes this unreachable (see
// TestSecondDaemonForStateDirFailsBeforeBindingSocket); the listener still
// owns only its own entry.
func TestClosingReplacedControlListenerKeepsSuccessorSocket(t *testing.T) {
	dir := testkit.ShortSocketTempDir(t)
	path := filepath.Join(dir, "c.sock")
	first, _, err := listenControl(path)
	if err != nil {
		t.Fatal(err)
	}
	second, _, err := listenControl(path)
	if err != nil {
		_ = first.Close()
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = second.Close() })
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	conn, err := net.Dial("unix", path)
	if err != nil {
		t.Fatalf("successor socket unreachable after the replaced listener closed: %v", err)
	}
	_ = conn.Close()
	if err := second.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("after the successor closed, Lstat error = %v, want its socket removed", err)
	}
}
