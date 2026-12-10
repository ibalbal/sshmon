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
	"sshmon/mesh/sshcore"
)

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
	socket := filepath.Join(root, strings.Repeat("a", controlHashBytes))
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

func TestControlPathSharesStreamModesAndSeparatesCredentials(t *testing.T) {
	manager := &MasterManager{dir: t.TempDir()}
	opts := Options{Target: conn.Target{
		ServerID: "terminal", Host: "example.com", Username: "fixture", Password: "first-password",
	}, Mode: PTY}
	first := manager.controlPath(opts)
	req := opts.Target.ToConnectionRequest(conn.RouteStep{})
	if name := filepath.Base(first); name != sshcore.ConnectionFingerprint(req)[:controlHashBytes] {
		t.Fatal("the control path does not use the shared process fingerprint")
	}
	for _, mode := range []Mode{SFTP, Script, Command} {
		stream := opts
		stream.Mode, stream.Command = mode, "test"
		if got := manager.controlPath(stream); got != first {
			t.Fatalf("mode %v uses a distinct ControlPath", mode)
		}
	}
	opts.Target.ServerID = "files"
	if got := manager.controlPath(opts); got != first {
		t.Fatal("a separate host record uses a distinct ControlPath for the same identity")
	}
	opts.Target.Password = "updated-password"
	if got := manager.controlPath(opts); got == first {
		t.Fatal("updated credentials reused the old ControlPath")
	}
}
