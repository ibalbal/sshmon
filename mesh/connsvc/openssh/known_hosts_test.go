//go:build (darwin && !ios) || linux

package openssh

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/conn"
)

func TestOpenSSHKnownHostsAppFirstBehavior(t *testing.T) {
	binary := testOpenSSH(t)
	active := testHostKey(t)
	stale := testHostKey(t)
	addr := serveKnownHostsTest(t, active)
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	app, user := filepath.Join(dir, "App Known Hosts"), filepath.Join(dir, "User Known Hosts")
	for path, key := range map[string]ssh.PublicKey{app: stale.PublicKey(), user: active.PublicKey()} {
		line := knownhosts.Line([]string{addr}, key)
		if err := os.WriteFile(path, []byte(line+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	store, err := conn.NewFileTrustStore(app, conn.WithUserKnownHostsPath(user))
	if err != nil {
		t.Fatal(err)
	}
	manager, opts := prepareTestManager(t, binary)
	opts.Target = conn.ConnectionTarget{Host: host, Username: "fixture"}
	opts.Target.Port, _ = strconv.Atoi(port)
	opts.Trust = store
	run := func() ([]byte, error) {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		inv, err := manager.Prepare(ctx, opts)
		if err != nil {
			t.Fatal(err)
		}
		defer inv.Cleanup()
		i := slices.IndexFunc(inv.Args, func(arg string) bool { return strings.HasPrefix(arg, "UserKnownHostsFile=") })
		if i < 0 {
			t.Fatal("invocation lacks UserKnownHostsFile")
		}
		return exec.CommandContext(ctx, binary, "-F", "/dev/null", "-T", "-o", "BatchMode=yes",
			"-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
			"-o", inv.Args[i], "-p", port, "-l", "fixture", "--", host, "true").CombinedOutput()
	}
	out, err := run()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || !bytes.Contains(out, []byte("REMOTE HOST IDENTIFICATION HAS CHANGED")) {
		t.Fatalf("conflicting app pin = %v, output %s", err, out)
	}
	var api conn.APIError
	if err := ClassifyExit(exit.ExitCode(), string(out)); !errors.As(err, &api) || api.Code != conn.ErrCodeHostKeyChanged {
		t.Fatalf("conflicting app pin returned %v, want hostKeyChanged", err)
	}
	if err := os.Remove(app); err != nil {
		t.Fatal(err)
	}
	if out, err := run(); err != nil {
		t.Fatalf("user pin with no app entry = %v, output %s", err, out)
	}
}

func TestOpenSSHUsesIndependentKnownHostsForJumpHops(t *testing.T) {
	manager, opts := prepareTestManager(t, "/usr/bin/ssh")
	dir := t.TempDir()
	app, user := filepath.Join(dir, "app"), filepath.Join(dir, "user")
	var err error
	opts.Trust, err = conn.NewFileTrustStore(app, conn.WithUserKnownHostsPath(user))
	if err != nil {
		t.Fatal(err)
	}
	opts.Target.JumpChain = []conn.ConnectionHop{
		{ID: "hop-0", Host: "198.51.100.1", Port: 2223, Username: "first"},
		{ID: "hop-1", Host: "10.0.0.5", Username: "second"},
	}
	host, port, scope := conn.TrustNameForHop(opts.Target, 1)
	if err := opts.Trust.AcceptWithScope(host, port, testHostKey(t).PublicKey(), false, scope); err != nil {
		t.Fatal(err)
	}
	inv, err := manager.Prepare(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	stages, err := filepath.Glob(filepath.Join(manager.dir, "stage-*"))
	if err != nil || len(stages) != 1 {
		t.Fatalf("stages = %q, %v", stages, err)
	}
	baseOption := "UserKnownHostsFile=" + configLiteral(app)
	for file, want := range map[string]string{
		"hop-0.sh": shellWord(baseOption + " " + configLiteral(user)),
		"hop-1.sh": shellWord(baseOption) + " ",
	} {
		script, err := os.ReadFile(filepath.Join(stages[0], file))
		if err != nil || !strings.Contains(string(script), want) {
			t.Fatalf("%s lacks %q, err=%v\n%s", file, want, err, script)
		}
		if file == "hop-1.sh" && !strings.Contains(string(script), shellWord("HostKeyAlias="+configLiteral(host))) {
			t.Fatalf("%s uses a different host key alias: %s", file, script)
		}
	}
	if !slices.Contains(inv.Args, baseOption+" "+configLiteral(user)) {
		t.Fatalf("target did not fall back to user known_hosts: %q", inv.Args)
	}
}

func testHostKey(t *testing.T) ssh.Signer {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return signer
}

func serveKnownHostsTest(t *testing.T, key ssh.Signer) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	config := &ssh.ServerConfig{NoClientAuth: true}
	config.AddHostKey(key)
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			go serveKnownHostsConn(raw, config)
		}
	}()
	return listener.Addr().String()
}

func serveKnownHostsConn(raw net.Conn, config *ssh.ServerConfig) {
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(30 * time.Second)) // safety net only; must exceed the client timeouts used by callers
	server, channels, requests, err := ssh.NewServerConn(raw, config)
	if err != nil {
		return
	}
	defer server.Close()
	go ssh.DiscardRequests(requests)
	for incoming := range channels {
		channel, requests, err := incoming.Accept()
		if err != nil {
			return
		}
		for req := range requests {
			_ = req.Reply(req.Type == "exec", nil)
			if req.Type == "exec" {
				_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{}))
				_ = channel.Close()
				return
			}
		}
	}
}
