package sshcore

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"slices"
	"strings"
	"testing"
)

func TestSSHConnectionFingerprintIdentity(t *testing.T) {
	base := ConnectionRequest{
		ServerID: "terminal", Host: "target.example", Username: "ops",
		IdentityAgent: "none", Password: "first-password",
		PeerNodeID: "peer-one", PeerRoute: PeerRouteSubnetTCP,
		DialCommand: "proxy first",
		JumpChain: []JumpConfig{
			{Host: "first.example", Username: "bastion", Password: "first-hop-password"},
			{Host: "second.example", Username: "bastion"},
		},
	}
	want := ConnectionFingerprint(base)
	for _, scenario := range []struct {
		name   string
		update func(*ConnectionRequest)
		same   bool
	}{
		{"PTY settings", func(r *ConnectionRequest) {
			r.PreferredLocale, r.PersistentSessionName = "en_US.UTF-8", "terminal"
		}, true},
		{"SFTP without PTY settings", func(r *ConnectionRequest) { r.ServerID = "files" }, true},
		{"route preference", func(r *ConnectionRequest) { r.BypassTUN = true }, true},
		{"normalized endpoint", func(r *ConnectionRequest) { r.Host, r.Port = "TARGET.EXAMPLE", 22 }, true},
		{"endpoint", func(r *ConnectionRequest) { r.Port = 2222 }, false},
		{"config alias", func(r *ConnectionRequest) { r.SSHConfigAlias = "other" }, false},
		{"jump order", func(r *ConnectionRequest) { slices.Reverse(r.JumpChain) }, false},
		{"jump credentials", func(r *ConnectionRequest) { r.JumpChain[0].Password = "hop-password" }, false},
		{"password", func(r *ConnectionRequest) { r.Password = "new-password" }, false},
		{"passphrase", func(r *ConnectionRequest) { r.Passphrase = "new-passphrase" }, false},
		{"external key", func(r *ConnectionRequest) { r.ExternalKeys = []ExternalKeySpec{{KeyRef: "another-key"}} }, false},
		{"peer", func(r *ConnectionRequest) { r.PeerNodeID = "peer-two" }, false},
		{"service", func(r *ConnectionRequest) { r.PeerRoute = PeerRouteHostSSH }, false},
		{"dial command", func(r *ConnectionRequest) { r.DialCommand = "proxy second" }, false},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			req := base
			req.JumpChain = slices.Clone(base.JumpChain)
			scenario.update(&req)
			if same := ConnectionFingerprint(req) == want; same != scenario.same {
				t.Fatalf("same transport identity = %t, want %t", same, scenario.same)
			}
		})
	}
}

func TestSSHConnectionFingerprintKeysCredentials(t *testing.T) {
	base := ConnectionRequest{Host: "target.example", Username: "ops", IdentityAgent: "none"}
	for _, scenario := range []struct {
		name       string
		credential *string
	}{
		{"password", &base.Password},
		{"passphrase", &base.Passphrase},
		{"private key", &base.PrivateKeyPEM},
		{"certificate", &base.CertificatePEM},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			secret := "first " + scenario.name
			*scenario.credential = secret
			first := ConnectionFingerprint(base)
			if got := ConnectionFingerprint(base); got != first {
				t.Fatal("fingerprint changed for identical credentials")
			}

			*scenario.credential = "second " + scenario.name
			if got := ConnectionFingerprint(base); got == first {
				t.Fatal("different credentials returned the same fingerprint")
			}
			*scenario.credential = ""

			sum := sha256.Sum256([]byte(secret))
			if strings.Contains(first, secret) || strings.Contains(first, hex.EncodeToString(sum[:])) {
				t.Fatal("fingerprint contains plaintext or an unkeyed digest")
			}
			mac := hmac.New(sha256.New, connectionFingerprintKey[:])
			_, _ = mac.Write([]byte(secret))
			if got := fingerprintDigest([]byte(secret)); !hmac.Equal(got[:], mac.Sum(nil)) {
				t.Fatal("credential digest does not use HMAC-SHA256")
			}
		})
	}
}
