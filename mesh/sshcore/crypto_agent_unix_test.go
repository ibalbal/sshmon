//go:build unix && !ios

package sshcore

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

func TestSSHUserCertificateCustomIdentityAgent(t *testing.T) {
	req, opts, signUserCert := userCertificateFixture(t)
	pool := NewPool()
	defer pool.Close()

	// Custom `IdentityAgent` Unix socket + explicit `CertificatePEM` bound to the agent key.
	shortDir, err := os.MkdirTemp("/tmp", "smag-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	defer os.RemoveAll(shortDir)
	agentSock := filepath.Join(shortDir, "custom-1p.sock")

	keyring := agent.NewKeyring()
	agPubRaw, agPrivRaw, _ := ed25519.GenerateKey(rand.Reader)
	if err := keyring.Add(agent.AddedKey{PrivateKey: agPrivRaw, Comment: "1p-agent-key"}); err != nil {
		t.Fatalf("keyring add: %v", err)
	}
	agSSHPub, _ := ssh.NewPublicKey(agPubRaw)
	explicitCert := signUserCert(agSSHPub, "bob")

	agLn, err := net.Listen("unix", agentSock)
	if err != nil {
		t.Fatalf("listen agent unix: %v", err)
	}
	defer agLn.Close()
	// Verify DiscoverAgentSockets detects real AF_UNIX sockets
	t.Setenv("SSH_AUTH_SOCK", agentSock)
	discovered := DiscoverAgentSockets()
	foundCustomSock := false
	for _, cand := range discovered {
		if cand.Path == agentSock {
			foundCustomSock = true
			break
		}
	}
	if !foundCustomSock {
		t.Fatalf("expected DiscoverAgentSockets to discover %s, got %+v", agentSock, discovered)
	}

	prevAgentDial := agentDialUnix
	agentDialUnix = func(sock string) (net.Conn, error) {
		if ExpandPath(sock) != agentSock {
			return nil, errors.New("unexpected agent socket: " + sock)
		}
		c1, c2 := newMemConnPair("sshcore-client", agentSock)
		go func() {
			defer c2.Close()
			_ = agent.ServeAgent(keyring, c2)
		}()
		return c1, nil
	}
	defer func() { agentDialUnix = prevAgentDial }()

	req.ServerID = "cert-custom-agent"
	req.Username = "bob"
	req.AuthMethod = "agent"
	req.IdentityAgent = agentSock
	req.RequireInlineCertificate = true
	req.ExpectedCertificateFingerprint = authorizedKeyFP(explicitCert)
	pc2, err := pool.Authenticate(context.Background(), req, fixtureCredentials(opts, CredentialResult{CertificatePEM: explicitCert}))
	if err != nil {
		t.Fatalf("custom IdentityAgent + explicit CertificatePEM failed: %v", err)
	}
	pc2.Release()

	// Verify IdentityAgent="none" strictly disables agent access
	if signers, _, ok := collectAgentSignersWithConfig(context.Background(), "none"); ok || len(signers) != 0 {
		t.Fatalf("expected IdentityAgent=none to return zero signers, got %d", len(signers))
	}
}
