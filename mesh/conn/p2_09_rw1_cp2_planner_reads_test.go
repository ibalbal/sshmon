package conn

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// Every file the planner opens for engine selection is a plain .pub; no
// private key, certificate or passphrase-bearing file is read (K2-3).
func TestP209RW1PlannerReadsOnlyPublicKeyFiles(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	for _, name := range []string{"plain", "plain.pub", "token_sk", "token_sk.pub", "deploy-cert.pub", "deploy.pub"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(skPublicLine), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	var mu sync.Mutex
	var reads []string
	orig := readPublicKeyFile
	readPublicKeyFile = func(path string) string {
		mu.Lock()
		reads = append(reads, path)
		mu.Unlock()
		return orig(path)
	}
	t.Cleanup(func() { readPublicKeyFile = orig })
	rw1PlanEngine(t, ConnectionTarget{
		Host: "203.0.113.1", Username: "u", IdentityAgent: "none",
		PrivateKeyPath:  filepath.Join(dir, "plain"),
		CertificatePath: filepath.Join(dir, "deploy-cert.pub"),
		IdentityFiles:   []string{filepath.Join(dir, "token_sk"), filepath.Join(dir, "plain.pub")},
	})
	mu.Lock()
	defer mu.Unlock()
	if len(reads) == 0 {
		t.Fatal("planner consulted no public key")
	}
	for _, p := range reads {
		if !strings.HasSuffix(p, ".pub") || strings.HasSuffix(p, "-cert.pub") {
			t.Fatalf("planner read %q (reads=%v)", p, reads)
		}
	}
}
