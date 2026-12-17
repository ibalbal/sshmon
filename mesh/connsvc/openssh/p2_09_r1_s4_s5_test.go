//go:build (darwin && !ios) || linux

package openssh

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"io"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func generateTestKeyAndCert(t *testing.T, comment string) (pemStr, pubLine, certLine string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	blk, err := ssh.MarshalPrivateKey(priv, comment)
	if err != nil {
		t.Fatal(err)
	}
	_, caPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caSigner, err := ssh.NewSignerFromKey(caPriv)
	if err != nil {
		t.Fatal(err)
	}
	cert := &ssh.Certificate{
		Key:             sshPub,
		CertType:        ssh.UserCert,
		ValidPrincipals: []string{"fixture"},
		ValidAfter:      uint64(time.Now().Add(-time.Minute).Unix()),
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := cert.SignCert(rand.Reader, caSigner); err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(blk)), strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sshPub))), strings.TrimSpace(string(ssh.MarshalAuthorizedKey(cert)))
}

func TestP209R1S4StderrBufferSanitizeZeroesTail(t *testing.T) {
	const secret = "OPENSSH_STDERR_SECRET_CANARY_9876543210_TAIL_CHECK"
	var buf StderrBuffer
	_, _ = buf.Write([]byte("Permission denied: " + secret + " end"))
	origCap := cap(buf.data)
	buf.Sanitize(secret)
	if strings.Contains(buf.String(), secret) {
		t.Fatalf("Sanitize did not redact visible stderr")
	}
	// Check backing array beyond len(buf.data) up to cap(buf.data) for tail remnants.
	full := buf.data[:origCap]
	if bytes.Contains(full, []byte("TAIL_CHECK")) || bytes.Contains(full, []byte("9876543210")) {
		t.Fatalf("StderrBuffer.Sanitize left unzeroed secret tail bytes in backing array")
	}
}

func TestP209R1S4ProcessStderrSanitizedBeforeCleanupClearsSecrets(t *testing.T) {
	const secret = "OPENSSH_PROC_EXIT255_SECRET_55443322"
	var mu sync.Mutex
	activeSecrets := []string{secret}
	getSecrets := func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), activeSecrets...)
	}
	inv := Invocation{
		Executable: "/bin/sh",
		Args:       []string{"-c", "echo 'Permission denied: " + secret + "' >&2; exit 255"},
		Env:        map[string]string{},
		Cleanup: func() {
			// Mirrors openssh_runtime.go:95 where inv.Cleanup calls revokeHelper -> clearAuthAll!
			mu.Lock()
			activeSecrets = nil
			mu.Unlock()
		},
	}
	inv.Owner = testProcessOwner(t)
	proc, err := inv.Start(context.Background(), getSecrets)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	// Deliberately DO NOT read proc.Stderr() before Wait() (delayed read / early exit 255).
	code, waitErr := proc.Wait()
	if code != 255 || waitErr == nil {
		t.Fatalf("Wait = (%d, %v), want (255, non-nil)", code, waitErr)
	}
	if strings.Contains(waitErr.Error(), secret) {
		t.Fatalf("S4 VIOLATION: exit 255 error leaked auth secret because cleanup cleared secrets before stderr sanitization")
	}
	stderrBytes, _ := io.ReadAll(proc.Stderr())
	if strings.Contains(string(stderrBytes), secret) {
		t.Fatalf("S4 VIOLATION: delayed Stderr() read leaked raw auth secret")
	}
	if !strings.Contains(string(stderrBytes), "[REDACTED]") {
		t.Fatalf("expected sanitized [REDACTED] marker in stderr, got %q", string(stderrBytes))
	}
}

func TestP209R1S4ProcessAuthPhaseVsPostAuthAndCancelTimeout(t *testing.T) {
	const authSecret = "OPENSSH_AUTH_PHASE_SECRET_7744"
	t.Run("auth_success_transitions_to_post_auth", func(t *testing.T) {
		var mu sync.Mutex
		secrets := []string{authSecret}
		getSecrets := func() []string {
			mu.Lock()
			defer mu.Unlock()
			return append([]string(nil), secrets...)
		}
		inv := Invocation{
			Executable: "/bin/sh",
			Args:       []string{"-c", "echo 'auth err " + authSecret + "' >&2; read line; echo 'post-auth ok' >&2; exit 0"},
			Env:        map[string]string{},
			Cleanup: func() {
				mu.Lock()
				secrets = nil
				mu.Unlock()
			},
		}
		inv.Owner = testProcessOwner(t)
		proc, err := inv.Start(context.Background(), getSecrets)
		if err != nil {
			t.Fatal(err)
		}
		time.Sleep(40 * time.Millisecond)
		// Auth completes: FinishAuthPhase MUST drain & sanitize auth-phase stderr BEFORE secrets are cleared.
		proc.FinishAuthPhase()
		mu.Lock()
		secrets = nil
		mu.Unlock()

		_, _ = io.WriteString(proc.Stdin(), "go\n")
		_ = proc.Stdin().Close()
		code, waitErr := proc.Wait()
		if code != 0 || waitErr != nil {
			t.Fatalf("Wait = (%d, %v)", code, waitErr)
		}
		out, _ := io.ReadAll(proc.Stderr())
		if strings.Contains(string(out), authSecret) {
			t.Fatalf("auth-phase stderr leaked secret after transition")
		}
		if !strings.Contains(string(out), "[REDACTED]") || !strings.Contains(string(out), "post-auth ok") {
			t.Fatalf("unexpected stderr output: %q", string(out))
		}
	})

	t.Run("cancel_and_timeout_sanitize_before_cleanup", func(t *testing.T) {
		var mu sync.Mutex
		secrets := []string{authSecret}
		getSecrets := func() []string {
			mu.Lock()
			defer mu.Unlock()
			return append([]string(nil), secrets...)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 120*time.Millisecond)
		defer cancel()
		inv := Invocation{
			Executable: "/bin/sh",
			Args:       []string{"-c", "echo 'auth timeout " + authSecret + "' >&2; sleep 5"},
			Env:        map[string]string{},
			Cleanup: func() {
				mu.Lock()
				secrets = nil
				mu.Unlock()
			},
		}
		inv.Owner = testProcessOwner(t)
		proc, err := inv.Start(ctx, getSecrets)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = proc.Wait()
		out, _ := io.ReadAll(proc.Stderr())
		if strings.Contains(string(out), authSecret) {
			t.Fatalf("timeout path leaked auth secret in stderr")
		}
	})
}

func TestP209R1S5TempIdentityCleanupRetriesAfterRemoveError(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	targetPEM, targetPub, targetCert := generateTestKeyAndCert(t, "s5-target")
	hopPEM, hopPub, _ := generateTestKeyAndCert(t, "s5-hop")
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

	// Inject transient os.Remove failure on first attempt (non-NotExist error).
	var failRemoves atomic.Bool
	failRemoves.Store(true)
	m.removeFile = func(path string) error {
		if failRemoves.Load() {
			return errors.New("injected EACCES on temp key remove")
		}
		return os.Remove(path)
	}

	inv, err := m.Prepare(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	if len(inv.TempIdentityFiles) != 3 {
		t.Fatalf("TempIdentityFiles = %v, want 3", inv.TempIdentityFiles)
	}

	// First auth-done trigger fails removal -> files must still be tracked (NOT swallowed!).
	inv.Master.resolve(nil)
	if rem := inv.TempFilesRemaining(); len(rem) != 3 {
		t.Fatalf("expected 3 remaining temp files after injected remove failure, got %v", rem)
	}
	if err := inv.CleanupAuthErr(); err == nil {
		t.Fatalf("expected CleanupAuthErr to report non-NotExist removal error")
	}

	// Lift fault injection -> retry via CleanupAuth MUST remove all 3 files!
	failRemoves.Store(false)
	if err := inv.CleanupAuthErr(); err != nil {
		t.Fatalf("retry CleanupAuthErr failed: %v", err)
	}
	if rem := inv.TempFilesRemaining(); len(rem) != 0 {
		t.Fatalf("expected 0 remaining temp files after retry, got %v", rem)
	}
	for _, p := range inv.TempIdentityFiles {
		if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("S5 VIOLATION: temp identity file %q survived retry after initial os.Remove failure", p)
		}
	}
}

func TestP209R1S5RealSubprocessLifecycleDeletesTempFiles(t *testing.T) {
	for _, mode := range []string{"failure_exit255", "cancel", "timeout"} {
		t.Run(mode, func(t *testing.T) {
			m, opts := prepareTestManager(t, "/bin/sh")
			targetPEM, targetPub, targetCert := generateTestKeyAndCert(t, "s5-life-target")
			hopPEM, hopPub, _ := generateTestKeyAndCert(t, "s5-life-hop")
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
			// Override Args to run a real /bin/sh subprocess simulating each master exit mode.
			ctx := context.Background()
			var cancel context.CancelFunc
			switch mode {
			case "failure_exit255":
				inv.Args = []string{"-c", "echo 'Permission denied' >&2; exit 255"}
			case "cancel":
				inv.Args = []string{"-c", "sleep 5"}
				ctx, cancel = context.WithCancel(ctx)
				go func() { time.Sleep(40 * time.Millisecond); cancel() }()
			case "timeout":
				inv.Args = []string{"-c", "sleep 5"}
				ctx, cancel = context.WithTimeout(ctx, 50*time.Millisecond)
			}
			if cancel != nil {
				defer cancel()
			}
			inv.Owner = testProcessOwner(t)
			proc, err := inv.Start(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			_, _ = proc.Wait()
			for _, p := range inv.TempIdentityFiles {
				if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("%s: temp identity file %q survived subprocess termination", mode, p)
				}
			}
		})
	}
}

// testCertificateFingerprint is the frozen B.5 certificateFingerprint of a fixture certificate.
func testCertificateFingerprint(t *testing.T, certLine string) string {
	t.Helper()
	pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(certLine))
	if err != nil {
		t.Fatalf("parse certificate: %v", err)
	}
	return ssh.FingerprintSHA256(pub)
}

func TestUndeclaredAuthDiagnosticNotForwarded(t *testing.T) {
	inv := Invocation{Executable: "/bin/sh", Args: []string{"-c", "echo 'Permission denied: unknown-canary' >&2; exit 255"}}
	inv.Owner = testProcessOwner(t)
	proc, err := inv.Start(t.Context(), func() []string { return nil })
	if err != nil {
		t.Fatal(err)
	}
	defer proc.Close()
	_, exitErr := proc.Wait()
	data, _ := io.ReadAll(proc.Stderr())
	if strings.Contains(string(data), "unknown-canary") || exitErr == nil || strings.Contains(exitErr.Error(), "unknown-canary") {
		t.Fatal("disclosed untrusted auth diagnostic")
	}
}

func testProcessOwner(t *testing.T) *sshcore.BusinessOwner {
	t.Helper()
	pool := sshcore.NewPool()
	t.Cleanup(pool.Close)
	owner, err := pool.BeginBusiness(sshcore.ConnectionRequest{ServerID: "cmd", Host: "example.org", Port: 22, Username: "user"}, sshcore.DialOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return owner
}
