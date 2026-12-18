package sshcore

import (
	"context"
	"fmt"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

// B.18-1: a new authentication may borrow an authenticated jump-hop prefix only
// within the same reuse domain and with the same ordered prefix.
// It is transit only: every target still authenticates itself. A bastion with
// OTP is asked once for two different targets.
func TestP209R1TransitPrefixSharedOnlyWithinReuseDomain(t *testing.T) {
	vnet := newMemNet()
	bastion := startTestSSHServer(t, vnet, "jumpops", "jumppass", "654321", nil)
	bHost, bPort := bastion.addr()
	targetA := startTestSSHServer(t, vnet, "app", "appsecret", "", nil)
	targetB := startTestSSHServer(t, vnet, "app", "appsecret", "", nil)
	targetC := startTestSSHServer(t, vnet, "app", "appsecret", "", nil)

	pool := NewPool()
	defer pool.Close()
	broker := newTestPromptBroker()
	var otpPrompts atomic.Int32
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	go func() {
		for ctx.Err() == nil {
			for _, it := range broker.Poll(ctx, "transit-sess", 50*time.Millisecond) {
				switch it.Kind {
				case PromptHostKeyUnknown:
					broker.Respond(PromptResponse{PromptID: it.PromptID, Accepted: true})
				case PromptOneTimeCode:
					otpPrompts.Add(1)
					broker.Respond(PromptResponse{PromptID: it.PromptID, Accepted: true, Secret: "654321"})
				}
			}
		}
	}()
	khFile := filepath.Join(t.TempDir(), "known_hosts")
	base := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khFile, broker, "transit-sess"),
		Broker:          broker,
		PromptSessionID: "transit-sess",
	}
	request := func(id string, srv *testSSHServer) ConnectionRequest {
		host, port := srv.addr()
		// K1-1: a shared hop record carries one credentialRevision for every target.
		return ConnectionRequest{
			ServerID: id, Host: host, Port: port, Username: "app", AuthMethod: "password",
			KnownHostsPath: khFile, CredentialRevision: "0e1d2c3b-4a59-4687-9a8b-c7d6e5f40312",
			JumpChain: []JumpConfig{{
				ID: "shared-bastion", Host: bHost, Port: bPort, Username: "jumpops", AuthMethod: "password",
				CredentialRevision: "6f5e4d3c-2b1a-4098-8f7e-6d5c4b3a2918",
			}},
		}
	}
	opts1 := base
	opts1.Identity.ReuseDomain = "app"
	a, err := pool.Authenticate(ctx, request("target-a", targetA), fixtureCredentials(opts1, fixturePassword("jumppass"), fixturePassword("appsecret")))
	if err != nil {
		t.Fatalf("target A: %v", err)
	}
	defer a.Release()
	b, err := pool.Authenticate(ctx, request("target-b", targetB), fixtureCredentials(opts1, fixturePassword("jumppass"), fixturePassword("appsecret")))
	if err != nil {
		t.Fatalf("target B: %v", err)
	}
	defer b.Release()
	if got := otpPrompts.Load(); got != 1 {
		t.Errorf("bastion OTP prompts for two targets of one instance = %d, want 1", got)
	}
	if got := bastion.connCount.Load(); got != 1 {
		t.Errorf("bastion connections = %d, want 1 (transit borrowed)", got)
	}
	if targetA.connCount.Load() != 1 || targetB.connCount.Load() != 1 {
		t.Errorf("targets must each authenticate: A=%d B=%d", targetA.connCount.Load(), targetB.connCount.Load())
	}

	// An independent reuse domain authenticates the bastion itself.
	opts2 := base
	opts2.Identity.ReuseDomain = "cli"
	c, err := pool.Authenticate(ctx, request("target-c", targetC), fixtureCredentials(opts2, fixturePassword("jumppass"), fixturePassword("appsecret")))
	if err != nil {
		t.Fatalf("target C: %v", err)
	}
	defer c.Release()
	if got := otpPrompts.Load(); got != 2 {
		t.Errorf("OTP prompts after another instance = %d, want 2", got)
	}

	// Supplied hop material that is not the borrowed hop's identity never
	// borrows it (no A -> B): the hop authenticates afresh and fails here.
	before := bastion.connCount.Load()

	changed := request("target-d", targetA)
	changed.JumpChain[0].CredentialRevision = "other-revision"
	// The new credential revision denotes a different bastion password.
	if pc, err := pool.Authenticate(ctx, changed, fixtureCredentials(opts1, fixturePassword("other-pass"), fixturePassword("appsecret"))); err == nil {
		pc.Release()
		t.Fatal("a different hop password borrowed the authenticated bastion")
	}
	if bastion.connCount.Load() == before {
		t.Fatal("different hop material did not authenticate the bastion itself")
	}
	_ = fmt.Sprint()
}
