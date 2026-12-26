//go:build (darwin && !ios) || linux

package openssh

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
)

func TestControlDirectoryLengthAndOwner(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "at-unit-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	long := filepath.Join(dir, strings.Repeat("z", unixSocketPathBytes))
	world := filepath.Join(dir, "unsafe")
	if err := os.Mkdir(world, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	usable := filepath.Join(dir, "good")
	got, err := chooseControlDirectory([]string{long, world, link, usable})
	if err != nil || got != usable {
		t.Fatalf("control directory = %q, %v, want %q", got, err, usable)
	}
	if err := checkPrivateDirectory(got); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(long); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("oversized directory unexpectedly created: %v", err)
	}
}

func prepareTestManager(t *testing.T, binary string) (*MasterManager, Options) {
	t.Helper()
	dir := t.TempDir()
	m, err := NewMasterManager(binary, dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		m.Close()
		if filepath.Dir(m.dir) != dir {
			_ = os.RemoveAll(m.dir)
		}
	})
	trust, err := conn.NewFileTrustStore(filepath.Join(dir, "App Hosts %test"))
	if err != nil {
		t.Fatal(err)
	}
	opts := Options{
		Scope: t.Context(), ScopeKey: "test",
		Target: conn.ConnectionTarget{ServerID: "fixture", Host: "EXAMPLE.com", Port: 2222, Username: "fixture"},
		Trust:  trust,
		Helper: HelperEnv{Executable: "/tmp/test's % netd", Socket: "/tmp/test.sock", Token: "session-only"},
	}
	return m, opts
}

func TestBuildArgumentsAndEnvironment(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	opts.Target.Host = "-oDangerous"
	opts.Target.Username = "-lnot-an-option"
	opts.Target.IdentityFiles = []string{"/tmp/private key", "/tmp/private key"}
	opts.Command = "uname -s"
	t.Setenv("SSHMON_CONTROL_TOKEN", "control")
	t.Setenv("AIRTTY_CONTROL_TOKEN", "control")
	t.Setenv("LC_ALL", "local")
	t.Setenv("COLORTERM", "local-only")

	for _, indiv := range []struct {
		mode   Mode
		suffix []string
	}{
		{Script, []string{"-T", "--", opts.Target.Host, "LC_ALL=C sh -s"}},
		{PTY, []string{"-tt", "-o", "SendEnv=COLORTERM", "--", opts.Target.Host}},
		{SFTP, []string{"-T", "-s", "--", opts.Target.Host, "sftp"}},
		{Command, []string{"-T", "--", opts.Target.Host, opts.Command}},
		{MasterOnly, []string{"-fN", "--", opts.Target.Host}},
	} {
		opts.Mode = indiv.mode
		inv, err := m.Prepare(context.Background(), opts)
		if err != nil {
			t.Fatal(err)
		}
		defer inv.Cleanup()
		if got := inv.Args[len(inv.Args)-len(indiv.suffix):]; !slices.Equal(got, indiv.suffix) {
			t.Fatalf("arguments end with %q, want %q", got, indiv.suffix)
		}
		if !slices.Contains(inv.Args, "-lnot-an-option") || !slices.Contains(inv.Args, "ControlMaster=auto") ||
			!slices.Contains(inv.Args, "GSSAPIDelegateCredentials=no") ||
			!slices.Contains(inv.Args, "ControlPersist=60") ||
			!slices.Contains(inv.Args, "ProxyCommand='/tmp/test'\\''s %% netd' direct-dial %h %p") {
			t.Fatalf("bad options: %q", inv.Args)
		}
		env := inv.Environment("xterm-256color")
		if !slices.Contains(env, "LC_ALL=C") || !slices.Contains(env, "AIRTTY_HELPER_TOKEN=session-only") ||
			slices.Contains(env, "COLORTERM=local-only") ||
			slices.Contains(env, "COLORTERM=truecolor") != (indiv.mode == PTY) ||
			slices.ContainsFunc(env, func(v string) bool { return strings.Contains(v, "CONTROL_TOKEN=") }) {
			t.Fatal("helper, locale, or COLORTERM policy invalid, or control credentials inherited")
		}
		inv.Cleanup()
		if len(inv.ControlSocket)+controlSuffixBytes >= unixSocketPathBytes {
			t.Fatalf("ControlSocket too long: %q", inv.ControlSocket)
		}
	}
	opts.Target.Host = "server;touch file"
	if _, err := m.Prepare(context.Background(), opts); !errors.Is(err, conn.ErrInvalidTarget) {
		t.Fatalf("metacharacter-bearing proxy host accepted: %v", err)
	}
}

func TestExpandedControlPathMatchesOpenSSH(t *testing.T) {
	ssh := testOpenSSH(t)
	m, opts := prepareTestManager(t, ssh)
	for _, mode := range []Mode{Script, PTY, SFTP, Command} {
		opts.Mode = mode
		inv, err := m.Prepare(context.Background(), opts)
		if err != nil {
			t.Fatal(err)
		}
		out, err := exec.Command(ssh, append([]string{"-G"}, inv.Args...)...).CombinedOutput()
		inv.Cleanup()
		if err != nil {
			t.Fatalf("ssh -G (mode %d): %v\n%s", mode, err, out)
		}
		if want := "controlpath " + inv.ControlSocket + "\n"; !strings.Contains(string(out), want) {
			t.Fatalf("ssh expansion did not include %q\n%s", want, out)
		}
	}
}

func TestControlPathSeparatesIdentityFiles(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	prepare := func(path string) Invocation {
		t.Helper()
		opts.Target.IdentityFiles = []string{path}
		inv, err := m.Prepare(context.Background(), opts)
		if err != nil {
			t.Fatal(err)
		}
		inv.Cleanup()
		if !isHex(filepath.Base(inv.ControlSocket), controlHashBytes) ||
			!slices.Contains(inv.Args, "ControlPath="+configLiteral(inv.ControlSocket)) {
			t.Fatalf("invalid explicit ControlPath: %q, args %q", inv.ControlSocket, inv.Args)
		}
		return inv
	}
	first := prepare("/tmp/first.key")
	second := prepare("/tmp/second.key")
	repeated := prepare("/tmp/first.key")
	if first.DeclarationKey == second.DeclarationKey || first.DeclarationKey != repeated.DeclarationKey || first.ControlSocket == repeated.ControlSocket {
		t.Fatalf("control sockets: first %q, second %q, repeated %q",
			first.ControlSocket, second.ControlSocket, repeated.ControlSocket)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	initial, release, err := m.acquire(ctx, ctx, first.ControlSocket, opts.Target.ServerID, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	other, releaseOther, err := m.acquire(ctx, ctx, second.ControlSocket, opts.Target.ServerID, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer releaseOther()
	if initial == other {
		t.Fatal("distinct identity files acquired the same master")
	}
}

func TestMissingJumpPasswordProof(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	opts.Target.AuthMethod = "password"
	opts.Target.JumpChain = []conn.ConnectionHop{
		{ID: "jump", Host: "198.51.100.1", Username: "first", AuthMethod: "password"},
	}
	inv, err := m.Prepare(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	consumer := inv.StderrConsumer(reader, nil)
	defer consumer.FinishOnExit()
	if _, err := writer.WriteString("Authenticated to fixture (via proxy) using \"password\".\r\n"); err != nil {
		t.Fatal(err)
	}
	if inv.Master.verifyPassword() || !consumer.passwordProven {
		t.Fatal("target password proof must not cover a silent jump")
	}
}

func TestPrepareJumpStartsNetdOnlyAtFirstHop(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	opts.Target.JumpChain = []conn.ConnectionHop{
		{ID: "hop-0", Host: "198.51.100.1", Port: 2223, Username: "first"},
		{ID: "hop-1", Host: "198.51.100.2", Username: "second"},
	}
	opts.JumpAliases = []string{"first-alias", "second-alias"}
	inv, err := m.Prepare(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	stages, err := filepath.Glob(filepath.Join(m.dir, "stage-*"))
	if err != nil || len(stages) != 1 {
		t.Fatalf("stages = %q, %v", stages, err)
	}
	first, err := os.ReadFile(filepath.Join(stages[0], "hop-0.sh"))
	if err != nil {
		t.Fatal(err)
	}
	second, err := os.ReadFile(filepath.Join(stages[0], "hop-1.sh"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(first), "direct-dial %h %p") || !strings.Contains(string(first), "'198.51.100.2:22'") ||
		strings.Contains(string(second), "direct-dial") || !strings.Contains(string(second), "'EXAMPLE.com:2222'") ||
		strings.Contains(string(first)+string(second), opts.Helper.Token) {
		t.Fatalf("jump wrappers unexpected:\n%s\n%s", first, second)
	}
	inv.Cleanup()
	if _, err := os.Stat(stages[0]); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("staged jump files remain: %v", err)
	}
}

func TestTempIdentityFilesDeletedImmediatelyOnMasterResolve(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	targetPEM, targetPub, targetCert := generateTestKeyAndCert(t, "target-key")
	hopPEM, hopPub, _ := generateTestKeyAndCert(t, "hop-key")
	opts.Target.InlineIdentity = &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: "ssh-ed25519", PublicKey: targetPub, HasCertificate: true, CertificateFingerprint: testCertificateFingerprint(t, targetCert)}
	opts.Target.JumpChain = []conn.ConnectionHop{
		{ID: "hop-0", Host: "198.51.100.1", Port: 2223, Username: "first", InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: "ssh-ed25519", PublicKey: hopPub}},
	}
	opts.Identity = func(index int) (conn.EndpointCredentials, error) {
		if index == 0 {
			return conn.EndpointCredentials{PrivateKeyPEM: hopPEM}, nil
		}
		return conn.EndpointCredentials{PrivateKeyPEM: targetPEM, CertificatePEM: targetCert}, nil
	}
	inv, err := m.Prepare(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	if len(inv.TempIdentityFiles) != 3 {
		t.Fatalf("TempIdentityFiles = %v, want 3 files", inv.TempIdentityFiles)
	}
	for _, path := range inv.TempIdentityFiles {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("expected temp identity file %q before auth done: %v", path, err)
		}
	}
	// Resolve master (auth finished) WITHOUT calling inv.Cleanup() (process still running).
	fakeSocket, err := os.Stat(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	inv.Master.resolve(fakeSocket)
	for _, path := range inv.TempIdentityFiles {
		if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("temp identity file %q survived Master.resolve: %v", path, err)
		}
	}
}

func testOpenSSH(t *testing.T) string {
	t.Helper()
	binary := conn.NewOpenSSHConfigResolver().Executable()
	if _, err := os.Stat(binary); err != nil {
		t.Skipf("local OpenSSH unavailable: %v", err)
	}
	return binary
}
