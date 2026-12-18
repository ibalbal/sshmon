package sshcore

import (
	"context"
	"crypto/rand"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// Item 6a [P1/R8]: Key/cert path becoming directory, empty key/cert file,
// corrupt cert, expired cert, and not-yet-valid cert MUST classify as ErrAuthRequired
// and satisfy isForwardAuthFailure (stop retry).
func TestP209C1R8KeyCertErrorClassificationStopRetry(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	_, validPub, validPEM := generateTestKey(t, "")
	caSigner, _, _ := generateTestKey(t, "")
	dir := t.TempDir()
	validKeyFile := filepath.Join(dir, "valid_key")
	if err := os.WriteFile(validKeyFile, []byte(validPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	keyAsDir := filepath.Join(dir, "key_is_dir")
	certAsDir := filepath.Join(dir, "cert_is_dir")
	if err := os.Mkdir(keyAsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(certAsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	emptyKey := filepath.Join(dir, "empty_key")
	emptyCert := filepath.Join(dir, "empty_cert")
	corruptCert := filepath.Join(dir, "corrupt_cert")
	if err := os.WriteFile(emptyKey, []byte("   \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(emptyCert, []byte("  \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(corruptCert, []byte("not-an-openssh-cert\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	makeTimedCert := func(after, before uint64) string {
		cert := &ssh.Certificate{
			Key:             validPub,
			CertType:        ssh.UserCert,
			ValidPrincipals: []string{"ops"},
			ValidAfter:      after,
			ValidBefore:     before,
		}
		if err := cert.SignCert(rand.Reader, caSigner); err != nil {
			t.Fatal(err)
		}
		return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(cert)))
	}
	now := uint64(time.Now().Unix())
	expiredCert := filepath.Join(dir, "expired_cert")
	futureCert := filepath.Join(dir, "future_cert")
	if err := os.WriteFile(expiredCert, []byte(makeTimedCert(now-7200, now-60)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(futureCert, []byte(makeTimedCert(now+3600, now+7200)), 0o600); err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name string
		spec authSpec
	}{
		{"key_path_is_directory", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: keyAsDir}},
		{"empty_key_file", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: emptyKey}},
		{"cert_path_is_directory", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: validKeyFile, CertificatePath: certAsDir}},
		{"empty_cert_file", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: validKeyFile, CertificatePath: emptyCert}},
		{"corrupt_cert_file", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: validKeyFile, CertificatePath: corruptCert}},
		{"expired_cert_file", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: validKeyFile, CertificatePath: expiredCert}},
		{"not_yet_valid_cert_file", authSpec{Host: "h", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: validKeyFile, CertificatePath: futureCert}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, cleanup, err := buildAuthScheduler(context.Background(), tc.spec, nil, "", nil)
			if cleanup != nil {
				cleanup()
			}
			if !errors.Is(err, ErrAuthRequired) {
				t.Errorf("%s: err=%v, want ErrAuthRequired", tc.name, err)
			}
			if !isForwardAuthFailure(err) {
				t.Errorf("%s: isForwardAuthFailure(%v)=false, want true (must stop retry)", tc.name, err)
			}
		})
	}
}
