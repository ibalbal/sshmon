//go:build unix && !ios

package conn

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"sshmon/mesh/proto"
)

type testSKAgent struct {
	agent.Agent
	key *agent.Key
}

func (a testSKAgent) List() ([]*agent.Key, error) { return []*agent.Key{a.key}, nil }

func TestPlannerSkKeyAlreadyInAgent(t *testing.T) {
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	blob := ssh.Marshal(struct {
		Algorithm   string
		PublicKey   []byte
		Application string
	}{ssh.KeyAlgoSKED25519, pub, "ssh:"})
	key, err := ssh.ParsePublicKey(blob)
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("/tmp", "airtty-sk-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	keyPath := filepath.Join(dir, "identity_sk.pub")
	if err := os.WriteFile(keyPath, ssh.MarshalAuthorizedKey(key), 0600); err != nil {
		t.Fatal(err)
	}
	sockPath := filepath.Join(dir, "agent")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		_ = agent.ServeAgent(testSKAgent{
			Agent: agent.NewKeyring(), key: &agent.Key{Format: ssh.KeyAlgoSKED25519, Blob: blob},
		}, c)
	}()
	defer func() { _ = ln.Close(); <-done }()
	planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}})
	target := ConnectionTarget{Host: "192.0.2.8", Username: "guest", IdentityFiles: []string{keyPath}, IdentityAgent: sockPath}
	plan, err := planner.Plan(context.Background(), target)
	if err != nil || plan.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("loaded security key fell back to OpenSSH: %+v, %v", plan, err)
	}
	target.IdentityAgent = "none"
	plan, err = planner.Plan(context.Background(), target)
	if err != nil || plan.Candidates[0].Engine != proto.EngineOpenSSH {
		t.Fatalf("unavailable security key skipped OpenSSH fallback: %+v, %v", plan, err)
	}
}
