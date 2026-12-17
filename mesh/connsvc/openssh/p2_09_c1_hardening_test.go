//go:build (darwin && !ios) || linux

package openssh

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
)

// Item 4c [P1/R4]: stderrStream MUST enforce a bounded memory cap and zero discarded bytes.
func TestP209C1Item4StderrStreamBoundedMemory(t *testing.T) {
	s := newStderrStream()
	defer s.Close()

	const marker = "C1_EARLY_DISCARDED_MARKER_9911"
	_, _ = s.Write([]byte(marker + "\n"))
	chunk := bytes.Repeat([]byte("A"), 4096)
	for i := 0; i < 64; i++ { // 256 KiB total
		if _, err := s.Write(chunk); err != nil {
			t.Fatalf("Write: %v", err)
		}
	}
	s.Close()
	data, err := io.ReadAll(s)
	if err != nil {
		t.Fatalf("ReadAll: %v", err)
	}
	if len(data) > 64*1024 {
		t.Fatalf("stderrStream grew unboundedly to %d bytes, want <= %d", len(data), 64*1024)
	}
	if strings.Contains(string(data), marker) {
		t.Fatalf("expected early marker to be evicted once stderrStream exceeded cap")
	}
}

// Item 4d [P1]: Race between FinishAuthPhase() and cmd.Wait() exit deadline MUST NOT
// hang Wait()/Close() when a detached child inherits stderr.
func TestP209C1Item4ProcessExitDeadlineRaceWithInheritedStderr(t *testing.T) {
	for iter := 0; iter < 15; iter++ {
		inv := Invocation{
			Owner:      testProcessOwner(t),
			Executable: "/bin/sh",
			Args:       []string{"-c", "echo auth-line >&2; (sleep 30) & exit 0"},
			Env:        map[string]string{},
			Cleanup:    func() {},
		}
		proc, err := inv.Start(context.Background(), func() []string { return []string{"dummy-secret"} })
		if err != nil {
			t.Fatalf("iter %d Start: %v", iter, err)
		}
		// Trigger FinishAuthPhase right around child exit to expose the SetReadDeadline(time.Time{}) race!
		go func() {
			time.Sleep(time.Duration(iter%5) * time.Millisecond)
			proc.FinishAuthPhase()
		}()

		done := make(chan struct{})
		go func() {
			_, _ = proc.Wait()
			_ = proc.Close()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(1500 * time.Millisecond):
			_ = proc.stderr.Close()
			t.Fatalf("iter %d: Process Wait/Close hung when FinishAuthPhase raced exit deadline with inherited stderr", iter)
		}
	}
}

// Item 4e [P1/R4]: Temp identity file removal MUST perform bounded immediate retries
// at auth end instead of waiting silently until process exit.
func TestP209C1Item4TempIdentityBoundedImmediateRetryAtAuthEnd(t *testing.T) {
	m, opts := prepareTestManager(t, "/usr/bin/ssh")
	targetPEM, targetPub, _ := generateTestKeyAndCert(t, "c1-retry-target")
	opts.Target.InlineIdentity = &conn.InlineIdentity{
		Kind: conn.InlineIdentityPrivateKey, KeyType: "ssh-ed25519", PublicKey: targetPub,
	}
	opts.Identity = func(index int) (conn.EndpointCredentials, error) {
		return conn.EndpointCredentials{PrivateKeyPEM: targetPEM}, nil
	}

	var calls atomic.Int32
	m.removeFile = func(path string) error {
		if calls.Add(1) <= 2 {
			return errors.New("transient EBUSY on temp key remove")
		}
		return os.Remove(path)
	}

	inv, err := m.Prepare(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	if len(inv.TempIdentityFiles) != 1 {
		t.Fatalf("TempIdentityFiles = %d, want 1", len(inv.TempIdentityFiles))
	}

	// Single auth-end trigger MUST perform bounded immediate retries and delete the file NOW!
	inv.Master.resolve(nil)
	if rem := inv.TempFilesRemaining(); len(rem) != 0 {
		t.Fatalf("temp identity file survived auth-end after 2 transient errors (remaining=%d calls=%d); expected immediate bounded retry", len(rem), calls.Load())
	}
	if _, err := os.Stat(inv.TempIdentityFiles[0]); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("temp identity file still exists on disk after auth-end bounded retry: %v", err)
	}
}
