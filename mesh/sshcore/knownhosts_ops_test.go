package sshcore

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func TestPureGoKnownHostsCheckUpsertAndRemove(t *testing.T) {
	pub1, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pub2, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	key1, _ := ssh.NewPublicKey(pub1)
	key2, _ := ssh.NewPublicKey(pub2)

	khPath := filepath.Join(t.TempDir(), "known_hosts")

	// Missing file -> not matched, not changed
	if matched, changed := CheckKnownHostsFile(khPath, "10.0.0.1", 22, nil, key1); matched || changed {
		t.Fatalf("expected (false,false) for missing file, got (%v,%v)", matched, changed)
	}

	// Upsert port 22 and non-default port 2222
	if err := UpsertKnownHostLine(khPath, "10.0.0.1", 22, key1, false); err != nil {
		t.Fatalf("UpsertKnownHostLine port 22: %v", err)
	}
	if err := UpsertKnownHostLine(khPath, "10.0.0.1", 2222, key1, false); err != nil {
		t.Fatalf("UpsertKnownHostLine port 2222: %v", err)
	}
	if matched, changed := CheckKnownHostsFile(khPath, "10.0.0.1", 22, nil, key1); !matched || changed {
		t.Fatalf("expected key1 matched on port 22, got (%v,%v)", matched, changed)
	}
	if matched, changed := CheckKnownHostsFile(khPath, "10.0.0.1", 22, nil, key2); matched || !changed {
		t.Fatalf("expected key2 changed on port 22, got (%v,%v)", matched, changed)
	}
	if matched, changed := CheckKnownHostsFile(khPath, "10.0.0.1", 2222, nil, key1); !matched || changed {
		t.Fatalf("expected key1 matched on port 2222, got (%v,%v)", matched, changed)
	}

	// Append comma-separated entry + hashed |1| entry for [10.0.0.1]:2222
	salt := []byte("abcdefghijklmnopqrst")
	mac := hmac.New(sha1.New, salt)
	_, _ = mac.Write([]byte("[10.0.0.1]:2222"))
	hashed2222 := "|1|" + base64.StdEncoding.EncodeToString(salt) + "|" + base64.StdEncoding.EncodeToString(mac.Sum(nil))
	raw, _ := os.ReadFile(khPath)
	raw = append(raw, []byte(
		knownhosts.Line([]string{"10.0.0.1", "alias.example.com"}, key1)+"\n"+
			knownhosts.Line([]string{hashed2222}, key1)+"\n",
	)...)
	if err := os.WriteFile(khPath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	// Remove port 2222 -> removes both plain [10.0.0.1]:2222 and hashed |1| line, preserves port 22 and alias.example.com!
	removed, err := RemoveKnownHost(khPath, "10.0.0.1", 2222)
	if err != nil || removed != 2 {
		t.Fatalf("RemoveKnownHost port 2222: removed=%d err=%v", removed, err)
	}
	if matched, changed := CheckKnownHostsFile(khPath, "10.0.0.1", 2222, nil, key1); matched || changed {
		t.Fatalf("expected port 2222 removed, got (%v,%v)", matched, changed)
	}
	if matched, _ := CheckKnownHostsFile(khPath, "10.0.0.1", 22, nil, key1); !matched {
		t.Fatal("expected port 22 to survive removal of port 2222")
	}

	// Remove port 22 -> removes standalone 10.0.0.1 line and strips 10.0.0.1 from comma-separated line while preserving alias.example.com!
	removed, err = RemoveKnownHost(khPath, "10.0.0.1", 22)
	if err != nil || removed != 2 {
		t.Fatalf("RemoveKnownHost port 22: removed=%d err=%v", removed, err)
	}
	after, _ := os.ReadFile(khPath)
	if strings.Contains(string(after), "10.0.0.1") {
		t.Fatalf("expected 10.0.0.1 completely removed, got:\n%s", string(after))
	}
	if !strings.Contains(string(after), "alias.example.com") {
		t.Fatalf("expected alias.example.com preserved, got:\n%s", string(after))
	}
}
