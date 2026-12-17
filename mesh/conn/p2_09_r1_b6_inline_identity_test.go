//go:build unix && !ios

package conn

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"sshmon/mesh/proto"
)

func TestP209R1B6InlineIdentityPublicKeyValidation(t *testing.T) {
	pubA, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sshPubA, err := ssh.NewPublicKey(pubA)
	if err != nil {
		t.Fatal(err)
	}
	pubLineA := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sshPubA)))

	pubB, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sshPubB, err := ssh.NewPublicKey(pubB)
	if err != nil {
		t.Fatal(err)
	}
	_, caPriv, _ := ed25519.GenerateKey(rand.Reader)
	caSigner, _ := ssh.NewSignerFromKey(caPriv)
	certForB := &ssh.Certificate{
		Key:             sshPubB,
		CertType:        ssh.UserCert,
		ValidPrincipals: []string{"ops"},
		ValidAfter:      uint64(time.Now().Add(-time.Minute).Unix()),
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := certForB.SignCert(rand.Reader, caSigner); err != nil {
		t.Fatal(err)
	}
	certLineB := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(certForB)))

	// 1. kind=="privateKey" MUST require non-empty publicKey.
	if err := (&InlineIdentity{Kind: InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519}).Validate(); !errors.Is(err, ErrInvalidTarget) {
		t.Fatalf("privateKey without publicKey: err = %v, want ErrInvalidTarget", err)
	}
	// 2. kind=="none" && !hasCertificate MUST forbid publicKey.
	if err := (&InlineIdentity{Kind: InlineIdentityNone, PublicKey: pubLineA}).Validate(); !errors.Is(err, ErrInvalidTarget) {
		t.Fatalf("none without cert with publicKey: err = %v, want ErrInvalidTarget", err)
	}
	// 3. publicKey MUST reject a certificate.
	if err := (&InlineIdentity{Kind: InlineIdentityPrivateKey, PublicKey: certLineB}).Validate(); !errors.Is(err, ErrInvalidTarget) {
		t.Fatalf("certificate in inlineIdentity.publicKey: err = %v, want ErrInvalidTarget", err)
	}
	// Public declarations are bound to the expected identity at the dial boundary.
	target := ConnectionTarget{InlineIdentity: &InlineIdentity{Kind: InlineIdentityPrivateKey, PublicKey: pubLineA}}
	req := BuildConnectionRequest(RoutePlan{Target: target}, RouteStep{})
	if req.ExpectedPublicKey != pubLineA || !req.RequireInlinePrivateKey {
		t.Fatal("builder lost the declared identity")
	}
}

func TestP209R1B6InlineFIDO2AgentMatchAndHopLevelFIDO2(t *testing.T) {
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	blob := ssh.Marshal(struct {
		Algorithm   string
		PublicKey   []byte
		Application string
	}{ssh.KeyAlgoSKED25519, pub, "ssh:"})
	skKey, err := ssh.ParsePublicKey(blob)
	if err != nil {
		t.Fatal(err)
	}
	skPubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(skKey)))

	dir, err := os.MkdirTemp("/tmp", "airtty-r1-sk-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	sockPath := filepath.Join(dir, "agent")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_ = agent.ServeAgent(testSKAgent{
					Agent: agent.NewKeyring(),
					key:   &agent.Key{Format: ssh.KeyAlgoSKED25519, Blob: blob},
				}, conn)
			}(c)
		}
	}()
	defer func() { _ = ln.Close(); <-done }()

	planner := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}})

	// 1. Target inline FIDO2 key IS in IdentityAgent -> MUST stay on sshcore (pre-refactor parity)!
	planInAgent, err := planner.Plan(context.Background(), ConnectionTarget{
		Host:          "192.0.2.8",
		Username:      "guest",
		IdentityAgent: sockPath,
		InlineIdentity: &InlineIdentity{
			Kind:      InlineIdentityPrivateKey,
			KeyType:   ssh.KeyAlgoSKED25519,
			PublicKey: skPubLine,
		},
	})
	if err != nil {
		t.Fatalf("plan inline FIDO2 in agent: %v", err)
	}
	if planInAgent.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("inline FIDO2 key loaded in agent fell back to %s (reasons=%v), want sshcore",
			planInAgent.Candidates[0].Engine, planInAgent.EngineReasons)
	}

	// 2. Hop-level inline FIDO2 key NOT in agent -> MUST fall back to openssh with reason fido2!
	planHopFIDO2, err := planner.Plan(context.Background(), ConnectionTarget{
		Host:     "192.0.2.9",
		Username: "guest",
		JumpChain: []ConnectionHop{{
			ID:            "hop-sk",
			Host:          "198.51.100.1",
			Port:          22,
			Username:      "bastion",
			IdentityAgent: "none",
			InlineIdentity: &InlineIdentity{
				Kind:      InlineIdentityPrivateKey,
				KeyType:   ssh.KeyAlgoSKED25519,
				PublicKey: skPubLine,
			},
		}},
	})
	if err != nil {
		t.Fatalf("plan hop FIDO2: %v", err)
	}
	if planHopFIDO2.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(planHopFIDO2.EngineReasons, []EngineReason{EngineReasonFIDO2}) {
		t.Fatalf("hop-level FIDO2 skipped OpenSSH fallback: engine=%s reasons=%v",
			planHopFIDO2.Candidates[0].Engine, planHopFIDO2.EngineReasons)
	}
}
