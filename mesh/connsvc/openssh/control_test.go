//go:build (darwin && !ios) || linux

package openssh

import (
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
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
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	defer stale.exitMaster(ctx, socket)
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
	if _, err := os.Lstat(socket); !os.IsNotExist(err) {
		t.Fatalf("orphaned OpenSSH master retained its socket after startup sweep: %v", err)
	}
}

func TestControlPathSharesStreamModesAndSeparatesRevisions(t *testing.T) {

	opts := Options{
		Target: conn.ConnectionTarget{
			ServerID: "terminal", Host: "example.com", Username: "fixture",
		},
		Mode: PTY,
	}
	first, firstKey, err := masterKey(opts)
	if err != nil {
		t.Fatal(err)
	}
	req := conn.BuildConnectionRequest(conn.RoutePlan{Target: opts.Target}, conn.RouteStep{})
	want, err := sshcore.OpenSSHMasterKey(req, sshcore.IdentityContext{})
	if err != nil {
		t.Fatal(err)
	}
	if firstKey != want {
		t.Fatal("the control path does not use the shared declared-identity master key")
	}
	for _, mode := range []Mode{SFTP, Script, Command} {
		stream := opts
		stream.Mode, stream.Command = mode, "test"
		if got, _, err := masterKey(stream); err != nil || got != first {
			t.Fatalf("mode %v uses a distinct ControlPath: %v", mode, err)
		}
	}
	// Credential-free reuse by saved DeclarationKey resolves the exact same ControlPath.
	reuseOpts := Options{Target: opts.Target, DeclarationKey: firstKey, Mode: Script}
	if got, _, err := masterKey(reuseOpts); err != nil || got != first {
		t.Fatalf("declaration key reuse ControlPath = %q, %v; want %q", got, err, first)
	}
	// B.11 / user ruling (ServerID isolation): the stable ServerID is part of the
	// identity, so a separate host record never shares a ControlMaster.
	opts.Target.ServerID = "files"
	if got, _, err := masterKey(opts); err != nil || got == first {
		t.Fatal("a separate host record shared the ControlPath of another record")
	}
	opts.Target.ServerID = "terminal"
	opts.Target.CredentialRevision = "779ee4cd-a8be-40fc-b10d-30c4fb8ffce5"
	if got, _, err := masterKey(opts); err != nil || got == first {
		t.Fatalf("updated revision still shared a master or failed: %v", err)
	}
}

func TestScopeCancellationRejectsLateSocket(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	scope, invalidate := context.WithCancel(t.Context())
	defer invalidate()
	opts.Scope, opts.ScopeKey = scope, "generation-1"
	first, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Cleanup()
	invalidate()
	select {
	case <-first.Master.AuthDone():
	case <-time.After(2 * time.Second):
		t.Fatal("startup did not resolve after scope invalidation")
	}
	late, err := net.Listen("unix", first.ControlSocket)
	if err != nil {
		t.Fatal(err)
	}
	defer late.Close()
	first.Master.PublishRoute(proto.RouteInfo{Kind: proto.RouteDirect})
	if first.Master.Authenticated() {
		t.Fatal("late socket authenticated a cancelled master")
	}
	if _, err := m.Prepare(t.Context(), opts); err == nil {
		t.Fatal("restarted invalidated scope")
	}
	opts.Scope, opts.ScopeKey = t.Context(), "generation-2"
	second, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Cleanup()
	if second.Reused || first.ControlSocket == second.ControlSocket {
		t.Fatal("new generation inherited stale socket")
	}
}

func TestExplicitBorrowCannotRestartMissingMaster(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	initial, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	opts.DeclarationKey = initial.DeclarationKey
	initial.Cleanup()
	next, err := m.Prepare(t.Context(), opts)
	if err == nil {
		next.Cleanup()
		t.Fatal("explicit borrow silently restarted SSH")
	}
}

func TestEvictScopedDoesNotRetireReplacement(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	scope, cancel := context.WithCancel(t.Context())
	defer cancel()
	opts.Scope = scope
	first, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Cleanup()
	var next Invocation
	count, err := m.EvictScoped(t.Context(), opts.Target.ServerID, func() {
		cancel()
		<-first.Master.AuthDone()
		opts.Scope, opts.ScopeKey = t.Context(), "replacement"
		var prepErr error
		next, prepErr = m.Prepare(t.Context(), opts)
		if prepErr != nil {
			t.Fatal(prepErr)
		}
	})
	defer next.Cleanup()
	if count != 1 || err != nil {
		t.Fatalf("evict count %d error %v", count, err)
	}
	select {
	case <-next.Master.AuthDone():
		t.Fatal("evicted replacement")
	default:
	}
}
