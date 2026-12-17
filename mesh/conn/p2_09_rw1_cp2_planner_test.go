package conn

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"sshmon/mesh/proto"
)

// skPublicLine is a well-formed sk-ssh-ed25519 public key (planner_test.go).
const skPublicLine = "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo= u@h\n"

func rw1PlanEngine(t *testing.T, target ConnectionTarget) RoutePlan {
	t.Helper()
	p := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true, BypassTUN: true}})
	plan, err := p.Plan(context.Background(), target)
	if err != nil || len(plan.Candidates) == 0 {
		t.Fatalf("plan=%+v err=%v", plan, err)
	}
	return plan
}

// P2-11 B.21 K2-3: planning decides the engine from non-sensitive material
// only. A security-key marker that is visible only inside the private key or
// certificate body must not influence the plan, because reading that body is
// exactly what the planner may not do.
func TestP209RW1PlannerIgnoresPrivateAndCertificateBodies(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	private := filepath.Join(dir, "work_key")
	if err := os.WriteFile(private, []byte("-----BEGIN OPENSSH PRIVATE KEY-----\n"+skPublicLine+"-----END OPENSSH PRIVATE KEY-----\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cert := filepath.Join(dir, "deploy-cert.pub")
	if err := os.WriteFile(cert, []byte("sk-ssh-ed25519-cert-v01@openssh.com AAAA u@h\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, target := range map[string]ConnectionTarget{
		"private key body":      {Host: "203.0.113.1", Username: "u", IdentityAgent: "none", PrivateKeyPath: private},
		"identity file body":    {Host: "203.0.113.1", Username: "u", IdentityAgent: "none", IdentityFiles: []string{private}},
		"certificate body only": {Host: "203.0.113.1", Username: "u", IdentityAgent: "none", CertificatePath: cert},
	} {
		t.Run(name, func(t *testing.T) {
			plan := rw1PlanEngine(t, target)
			if plan.Candidates[0].Engine != proto.EngineSSHCore || len(plan.EngineReasons) != 0 {
				t.Fatalf("plan read a private/certificate body: engine=%s reasons=%v", plan.Candidates[0].Engine, plan.EngineReasons)
			}
		})
	}
}

// The public half still decides FIDO2 (the frozen FIDO2 priority is kept):
// key.pub next to a private key, and key.pub next to a key-cert.pub.
func TestP209RW1PlannerUsesPublicHalfForFIDO2(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SSH_AUTH_SOCK", "")
	base := filepath.Join(dir, "token")
	if err := os.WriteFile(base+".pub", []byte(skPublicLine), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, target := range map[string]ConnectionTarget{
		"private key sidecar": {Host: "203.0.113.1", Username: "u", IdentityAgent: "none", PrivateKeyPath: base},
		"certificate sidecar": {Host: "203.0.113.1", Username: "u", IdentityAgent: "none", CertificatePath: base + "-cert.pub"},
	} {
		t.Run(name, func(t *testing.T) {
			plan := rw1PlanEngine(t, target)
			if plan.Candidates[0].Engine != proto.EngineOpenSSH || len(plan.EngineReasons) != 1 || plan.EngineReasons[0] != EngineReasonFIDO2 {
				t.Fatalf("engine=%s reasons=%v, want openssh/fido2", plan.Candidates[0].Engine, plan.EngineReasons)
			}
		})
	}
}
