//go:build unix && !ios

package sshcore

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

// An agent connection kept for later signatures must survive idle time longer than the
// per-operation timeout: the deadline bounds one request, not the connection's lifetime.
// (x/crypto >= v0.5x pipelines through a background reader when the transport has Close; a
// per-read deadline there expired while idle and killed the client.)
func TestAgentConnIdleLongerThanPerOpTimeoutStillSigns(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "smdl-*") // short path: unix socket names are length-limited
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sock := filepath.Join(dir, "agent.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	keyring := agent.NewKeyring()
	if err := keyring.Add(agent.AddedKey{PrivateKey: priv}); err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { _ = agent.ServeAgent(keyring, c); _ = c.Close() }()
		}
	}()

	conn, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	const perOp = 150 * time.Millisecond
	wrapped := newDeadlineAgentConn(context.Background(), conn, perOp)
	signers, err := agent.NewClient(wrapped).Signers()
	if err != nil || len(signers) != 1 {
		t.Fatalf("list signers: %v (%d)", err, len(signers))
	}

	idle := time.NewTimer(3 * perOp)
	<-idle.C

	sig, err := signers[0].Sign(rand.Reader, []byte("payload"))
	if err != nil {
		t.Fatalf("sign after idle period longer than the per-op timeout: %v", err)
	}
	if err := signers[0].PublicKey().Verify([]byte("payload"), sig); err != nil {
		t.Fatalf("verify: %v", err)
	}
	var _ ssh.Signer = signers[0]
}
