package conn

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

func TestP209RW1CP3RouteProbeZeroPrivateReads(t *testing.T) {
	path := filepath.Join(t.TempDir(), "unknown")
	if err := os.WriteFile(path, []byte("private key"), 0600); err != nil {
		t.Fatal(err)
	}
	original := readPublicKeyFile
	defer func() { readPublicKeyFile = original }()
	readPublicKeyFile = func(candidate string) string {
		if path == candidate {
			t.Fatal("route probe opened private material")
		}
		return original(candidate)
	}
	p := NewPlanner(PlannerConfig{Caps: PlatformCaps{OpenSSH: true}, PeerLookup: func(string) (PeerRouteState, bool) {
		return PeerRouteState{Online: true, SupportsPeerMetrics: true, SupportsPeerPTY: true}, true
	}})
	target := ConnectionTarget{PeerNodeID: "host", PeerService: proto.PeerServiceHostSSH, Username: "ops", PrivateKeyPath: path}
	var probe fido2Probe
	probe.inspect(path, false)
	if len(probe.unresolved) == 0 || strings.Contains(fmt.Sprint(probe.unresolved), path) {
		t.Fatal("engine uncertainty must not schedule private file reads")
	}
	for _, kind := range []StreamKind{StreamKindMonitor, StreamKindSFTP} {
		plan, err := p.PlanFor(t.Context(), target, kind)
		if err != nil || plan.Candidates[0].Engine == proto.EngineNetd {
			t.Fatalf("%s: plan=%+v err=%v", kind, plan, err)
		}
	}
}

// Explicit private-key and certificate fields describe sensitive files
// regardless of their extensions. An ssh_config IdentityFile may instead
// explicitly name a public key for an agent.
func TestP209RW1CP3ProbeNeverReadsDeclaredSecretsNamedPub(t *testing.T) {
	dir := t.TempDir()
	key, cert := filepath.Join(dir, "private.pub"), filepath.Join(dir, "certificate.pub")
	for _, path := range []string{key, cert} {
		if err := os.WriteFile(path, []byte("sensitive"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	alias := filepath.Join(dir, "alias.pub")
	if err := os.Link(key, alias); err != nil {
		t.Fatal(err)
	}
	original := readPublicKeyFile
	defer func() { readPublicKeyFile = original }()
	readPublicKeyFile = func(path string) string {
		if path == key || path == cert || path == alias {
			t.Error("public probe opened a declared private key or certificate")
		}
		return original(path)
	}
	rw1PlanEngine(t, ConnectionTarget{Host: "203.0.113.1", Username: "ops", PrivateKeyPath: key, CertificatePath: cert, IdentityFiles: []string{alias}})
}
