//go:build (darwin && !ios) || linux

package openssh

import (
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
)

func TestControlPathUsesPersistentPrivateKey(t *testing.T) {
	state, err := os.MkdirTemp("/tmp", "at-key-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(state) })
	opts := Options{Target: conn.Target{
		ServerID: "fixture", Host: "example.com", Username: "fixture",
		Password: "test password", Passphrase: "test passphrase",
	}}
	start := func() (socket, keyPath string) {
		t.Helper()
		manager, err := NewMasterManager("/usr/bin/ssh", state)
		if err != nil {
			t.Fatal(err)
		}
		defer manager.Close()
		socket, err = manager.controlPath(opts)
		if err != nil {
			t.Fatal(err)
		}
		return socket, filepath.Join(manager.dir, controlKeyFile)
	}
	first, keyPath := start()
	info, err := os.Lstat(keyPath)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode() != 0o600 || info.Size() != 32 {
		t.Fatalf("control key mode = %v, size = %d, want a 32-byte 0600 file", info.Mode(), info.Size())
	}
	restarted, _ := start()
	if restarted != first {
		t.Fatalf("control path changed after restart: %q → %q", first, restarted)
	}
	key, err := readControlKey(keyPath)
	if err != nil {
		t.Fatal(err)
	}
	key[0] ^= 0xff
	if err := writeControlKey(keyPath, key); err != nil {
		t.Fatal(err)
	}
	rotated, _ := start()
	if rotated == first || filepath.Dir(rotated) != filepath.Dir(first) {
		t.Fatalf("key rotation should change only the name: %q → %q", first, rotated)
	}
}

func TestControlKeyRejectsUnsafeExistingFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, controlKeyFile)
	if err := os.WriteFile(path, make([]byte, controlKeySize), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := loadControlKey(dir); err == nil {
		t.Fatal("accepted a readable control key")
	}
	target := filepath.Join(dir, "key")
	if err := writeControlKey(target, [controlKeySize]byte{}); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	if _, err := loadControlKey(dir); err == nil {
		t.Fatal("accepted a symlink as the control key")
	}
}

func TestStartupSweepsOrphanedOpenSSHMaster(t *testing.T) {
	binary := testOpenSSH(t)
	addr := serveKnownHostsTest(t, testHostKey(t))
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		t.Fatal(err)
	}
	state, err := os.MkdirTemp("/tmp", "at-sweep-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(state)
	root, err := chooseControlDirectory(controlDirectories(state))
	if err != nil {
		t.Fatal(err)
	}
	server := filepath.Join(root, digest("test", serverDirBytes/2))
	if err := privateDirectory(server); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(server, strings.Repeat("a", controlHashBytes))
	stale := &MasterManager{executable: binary, dir: root}
	defer stale.exitMaster(socket)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, "-F", "/dev/null", "-S", socket, "-fN",
		"-o", "ControlMaster=yes", "-o", "ControlPersist=600", "-o", "BatchMode=yes",
		"-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
		"-p", port, "-l", "fixture", "--", host)
	if err := cmd.Run(); err != nil {
		t.Fatalf("start orphaned master: %v", err)
	}
	info, err := os.Lstat(socket)
	if err != nil || info.Mode()&os.ModeSocket == 0 {
		t.Fatalf("expected a live master socket at %q: %v", socket, err)
	}
	manager, err := NewMasterManager(binary, state)
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Lstat(socket); errors.Is(err, os.ErrNotExist) {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("orphaned OpenSSH master retained its socket after startup sweep")
}
