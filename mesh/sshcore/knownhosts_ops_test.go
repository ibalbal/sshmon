package sshcore

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func TestPureGoKnownHostsVerifyAcceptAndRemove(t *testing.T) {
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

	if err := VerifyKnownHost("10.0.0.1", 22, nil, key1, khPath); !errors.Is(err, ErrHostKeyUnknown) {
		t.Fatalf("expected unknown key for a missing file, got %v", err)
	}
	for _, port := range []int{22, 2222} {
		if err := AcceptKnownHost("10.0.0.1", port, nil, key1, false, khPath); err != nil {
			t.Fatalf("accept known host on port %d: %v", port, err)
		}
		if err := VerifyKnownHost("10.0.0.1", port, nil, key1, khPath); err != nil {
			t.Fatalf("expected key1 matched on port %d, got %v", port, err)
		}
	}
	if err := VerifyKnownHost("10.0.0.1", 22, nil, key2, khPath); !errors.Is(err, ErrHostKeyChanged) {
		t.Fatalf("expected key2 changed on port 22, got %v", err)
	}
	if err := AcceptKnownHost("10.0.0.1", 22, nil, key2, false, khPath); !errors.Is(err, ErrHostKeyChanged) {
		t.Fatalf("first-use approval replaced a trusted key: %v", err)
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
	if err := VerifyKnownHost("10.0.0.1", 2222, nil, key1, khPath); !errors.Is(err, ErrHostKeyUnknown) {
		t.Fatalf("expected port 2222 removed, got %v", err)
	}
	if err := VerifyKnownHost("10.0.0.1", 22, nil, key1, khPath); err != nil {
		t.Fatalf("expected port 22 to survive removal of port 2222, got %v", err)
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

func TestKnownHostsPolicyErrorsAreDistinctFromUnknown(t *testing.T) {
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	key, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}

	const host = "server.example"
	const port = 22
	dir := t.TempDir()
	knownHosts := filepath.Join(dir, "known_hosts")
	line := knownhosts.Line([]string{host}, key)
	policy := "@revoked " + line + "\n" + "@cert-authority " + line + "\n"
	if err := os.WriteFile(knownHosts, []byte(line+"\n"+policy), 0o600); err != nil {
		t.Fatal(err)
	}
	err = VerifyKnownHost(host, port, nil, key, knownHosts)
	var revoked *knownhosts.RevokedError
	if !errors.Is(err, ErrHostTrustRejected) || !errors.As(err, &revoked) {
		t.Fatalf("expected a hard trust error carrying the revocation, got %v", err)
	}
	if removed, err := RemoveKnownHost(knownHosts, host, port); err != nil || removed != 1 {
		t.Fatalf("expected only the ordinary pin to be removed: removed=%d err=%v", removed, err)
	}
	content, err := os.ReadFile(knownHosts)
	if err != nil || string(content) != policy {
		t.Fatalf("expected trust reset to preserve policy rows: %q err=%v", content, err)
	}

	if err := os.WriteFile(knownHosts, []byte("invalid known_hosts entry\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := VerifyKnownHost(host, port, nil, key, knownHosts); !errors.Is(err, ErrHostTrustRejected) {
		t.Fatalf("expected a hard trust error for malformed records, got %v", err)
	}
	if err := VerifyKnownHost(host, port, nil, key, dir); !errors.Is(err, ErrHostTrustRejected) {
		t.Fatalf("expected a hard trust error for a directory, got %v", err)
	}
}

func TestKnownHostsCertificateUsesConfiguredAuthority(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	authority, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	hostKey, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}

	const host = "server.example"
	now := time.Now()
	cert := &ssh.Certificate{
		Key:             hostKey,
		CertType:        ssh.HostCert,
		ValidPrincipals: []string{host},
		ValidAfter:      uint64(now.Add(-time.Minute).Unix()),
		ValidBefore:     uint64(now.Add(time.Minute).Unix()),
	}
	if err := cert.SignCert(rand.Reader, authority); err != nil {
		t.Fatal(err)
	}
	if err := VerifyKnownHost(host, 22, nil, cert); !errors.Is(err, ErrHostTrustRejected) {
		t.Fatalf("expected certificate without an authority to fail policy, got %v", err)
	}

	knownHosts := filepath.Join(t.TempDir(), "known_hosts")
	policy := "@cert-authority " + knownhosts.Line([]string{host}, authority.PublicKey()) + "\n"
	if err := os.WriteFile(knownHosts, []byte(policy), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := VerifyKnownHost(host, 22, nil, cert, knownHosts); err != nil {
		t.Fatalf("expected a valid certificate from the configured authority, got %v", err)
	}
}
