package connsvc

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

type rw1SSHConfig map[string]conn.SSHConfigResult

func (c rw1SSHConfig) Resolve(_ context.Context, host, _ string) (conn.SSHConfigResult, error) {
	return c[host], nil
}

func rw1Plan(t *testing.T, cfg rw1SSHConfig) conn.RoutePlan {
	t.Helper()
	planner := conn.NewPlanner(conn.PlannerConfig{
		Caps: conn.PlatformCaps{OpenSSH: true}, SSHConfig: cfg,
		ManagedHosts: func(string) bool { return true },
	})
	plan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
		ServerID: "rw1-app", SSHConfigAlias: "app", Username: "ops", AuthMethod: "automatic",
		Engine: conn.EnginePreferSSHCore,
	})
	if err != nil {
		t.Fatalf("plan: %v", err)
	}
	return plan
}

func TestP209RW1DeclarationCoversProxyAndProxyJump(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	dir := t.TempDir()
	key := filepath.Join(dir, "id_jump")
	if err := os.WriteFile(key, []byte("original key bytes"), 0o600); err != nil {
		t.Fatal(err)
	}
	withProxy := func(cmd string) rw1SSHConfig {
		return rw1SSHConfig{"app": {Hostname: "192.0.2.50", User: "ops", ProxyCommand: cmd}}
	}
	withJump := func(alias string) rw1SSHConfig {
		return rw1SSHConfig{
			"app": {Hostname: "192.0.2.50", User: "ops", ProxyJump: alias},
			alias: {Hostname: "198.51.100.9", User: "jump", IdentityFiles: []string{key}},
		}
	}
	declaration := func(plan conn.RoutePlan) sshcore.AuthDeclaration {
		t.Helper()
		account, _, err := s.requestAccount()
		if err != nil {
			t.Fatal(err)
		}
		req := conn.BuildConnectionRequest(plan, plan.Candidates[0])
		d, err := sshcore.DeclareAuth(req, s.identityContext(account, plan.Target))
		if err != nil {
			t.Fatal(err)
		}
		return d
	}
	differ := func(name string, a, b conn.RoutePlan) {
		t.Helper()
		if declaration(a).Equal(declaration(b)) {
			t.Errorf("%s: auth declaration unchanged", name)
		}
	}
	same := func(name string, a, b conn.RoutePlan) {
		t.Helper()
		if !declaration(a).Equal(declaration(b)) {
			t.Errorf("%s: auth declaration changed for an unchanged configuration", name)
		}
	}

	same("same proxy command", rw1Plan(t, withProxy("nc relay-a %h %p")), rw1Plan(t, withProxy("nc relay-a %h %p")))
	differ("effective ProxyCommand changed", rw1Plan(t, withProxy("nc relay-a %h %p")), rw1Plan(t, withProxy("nc relay-b %h %p")))

	jumpA := rw1Plan(t, withJump("jump-a"))
	same("same ProxyJump", jumpA, rw1Plan(t, withJump("jump-a")))
	differ("ProxyJump alias changed (same host, port, user)", jumpA, rw1Plan(t, withJump("jump-b")))

	// The identity file a Go-resolved hop authenticates with is replaced in
	// place: same path, new content.
	original := declaration(jumpA)
	later := time.Now().Add(2 * time.Second)
	if err := os.WriteFile(key, []byte("replaced key bytes, different size"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(key, later, later)
	if original.Equal(declaration(rw1Plan(t, withJump("jump-a")))) {
		t.Fatal("replacing the ProxyJump identity file preserved the old auth declaration")
	}

	// Go-resolved hops carry a stable source identity, never their position.
	hops := jumpA.Target.JumpChain
	if len(hops) != 1 || strings.HasPrefix(hops[0].ID, "proxyjump-") {
		t.Fatalf("Go-resolved ProxyJump hops = %+v, want a stable source identity", hops)
	}
}
