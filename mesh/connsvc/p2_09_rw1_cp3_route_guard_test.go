package connsvc

import (
	"os"
	"path/filepath"
	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sync/atomic"
	"testing"
)

func TestP209RW1CP3FIDO2OnOpenSSHPlatform(t *testing.T) {
	s := newHTTPContractService(t, Hooks{Caps: conn.PlatformCaps{OpenSSH: true}, Executable: "/usr/bin/ssh", ControlSocket: "/tmp/airtty-fixture"})
	target := conn.ConnectionTarget{Host: "198.51.100.25", Username: "u", PrivateKeyPath: filepath.Join(t.TempDir(), "token"), CredentialRevision: testTargetRevision}
	if err := os.WriteFile(target.PrivateKeyPath, []byte(cp3SKPrivateKey(t)), 0600); err != nil {
		t.Fatal(err)
	}
	issued := issuePullTicket(t, s, conn.TicketRequest{Target: target, Kind: conn.StreamKindSFTP})
	if step := issued.Plan.Candidates[0]; step.Engine != proto.EngineSSHCore {
		t.Fatalf("planning inferred the private key type without a public companion: %+v", step)
	}
	const sk = "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo="
	if err := os.WriteFile(target.PrivateKeyPath+".pub", []byte(sk), 0600); err != nil {
		t.Fatal(err)
	}
	issued = issuePullTicket(t, s, conn.TicketRequest{Target: target, Kind: conn.StreamKindSFTP})
	if step := issued.Plan.Candidates[0]; step.Engine != proto.EngineOpenSSH {
		t.Fatalf("public FIDO2 key: %+v", step)
	}

	target.Engine = conn.EnginePreferSSHCore
	if _, err := s.planner.PlanFor(t.Context(), target, conn.StreamKindSFTP); err == nil {
		t.Fatal("explicit SSHCore silently switched engine")
	}
}

func TestP209RW1CP3HostSSHJumpNoPeerLookup(t *testing.T) {
	var lookups atomic.Int32
	s := newHTTPContractService(t, Hooks{PeerLookup: func(string) (conn.PeerRouteState, bool) {
		lookups.Add(1)
		return conn.PeerRouteState{Online: true, SupportsPeerMetrics: true, SupportsPeerPTY: true}, true
	}})
	target := conn.ConnectionTarget{PeerNodeID: cp3Peer, PeerService: proto.PeerServiceHostSSH, Host: "198.51.100.90", Username: "u",
		JumpChain: []conn.ConnectionHop{{ID: "jump", Username: "ops"}}}
	for _, kind := range []conn.StreamKind{conn.StreamKindMonitor, conn.StreamKindSFTP} {
		issued := issuePullTicket(t, s, conn.TicketRequest{Target: target, Kind: kind})
		if step := issued.Plan.Candidates[0]; step.Kind != proto.RouteJump || step.Engine != proto.EngineSSHCore || lookups.Load() != 0 {
			t.Fatalf("jump route = %+v with %d peer probes", step, lookups.Load())
		}
	}
}
