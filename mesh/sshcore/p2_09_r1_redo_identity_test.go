package sshcore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"
)

// I04–I09: every declared field separates identities; nothing outside the
// identity definition does; the identity never serializes or prints.
func TestP209R1IdentityFieldSensitivity(t *testing.T) {
	base := ConnectionRequest{
		ServerID: "srv-i", Host: "Example.COM", Port: 22, Username: "ops", AuthMethod: "privateKey",
		PrivateKeyPath: "/k/id", IdentityAgent: "none", SSHConfigAlias: "ex",
		ExpectedPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl",
		JumpChain:         []JumpConfig{{ID: "j1", Host: "bastion", Port: 22, Username: "jump", AuthMethod: "password"}},
	}
	ref := declaredIdentity(t, base)
	differ := map[string]func(*ConnectionRequest){
		"serverID":          func(r *ConnectionRequest) { r.ServerID = "srv-other" },
		"host":              func(r *ConnectionRequest) { r.Host = "other.example" },
		"port":              func(r *ConnectionRequest) { r.Port = 2222 },
		"user":              func(r *ConnectionRequest) { r.Username = "root" },
		"alias":             func(r *ConnectionRequest) { r.SSHConfigAlias = "other" },
		"authMethod":        func(r *ConnectionRequest) { r.AuthMethod = "agent" },
		"keyPath":           func(r *ConnectionRequest) { r.PrivateKeyPath = "/k/other" },
		"identityAgent":     func(r *ConnectionRequest) { r.IdentityAgent = "/tmp/agent.sock" },
		"expectedPublicKey": func(r *ConnectionRequest) { r.ExpectedPublicKey = "" },
		"requireCert":       func(r *ConnectionRequest) { r.RequireInlineCertificate = true },
		"certFingerprint":   func(r *ConnectionRequest) { r.ExpectedCertificateFingerprint = "SHA256:abc" },
		"peer":              func(r *ConnectionRequest) { r.PeerNodeID = "peer-a" },
		"dialCommand":       func(r *ConnectionRequest) { r.DialCommand = "nc %h %p" },
		"knownHosts":        func(r *ConnectionRequest) { r.KnownHostsPath = "/kh" },
		"hopID": func(r *ConnectionRequest) {
			r.JumpChain = []JumpConfig{{ID: "j2", Host: "bastion", Port: 22, Username: "jump", AuthMethod: "password"}}
		},
		"hopUser": func(r *ConnectionRequest) {
			r.JumpChain = []JumpConfig{{ID: "j1", Host: "bastion", Port: 22, Username: "x", AuthMethod: "password"}}
		},
		"noHop": func(r *ConnectionRequest) { r.JumpChain = nil },
		"externalKeyCert": func(r *ConnectionRequest) {
			r.ExternalKeys = []ExternalKeySpec{{KeyRef: "se", CertificateFingerprint: "SHA256:c"}}
		},
	}
	for name, mutate := range differ {
		req := base
		req.JumpChain = append([]JumpConfig(nil), base.JumpChain...)
		mutate(&req)
		if declaredIdentity(t, req).Equal(ref) {
			t.Errorf("%s change did not change the identity", name)
		}
	}
	same := map[string]func(*ConnectionRequest){
		"timeout":    func(r *ConnectionRequest) { r.TimeoutSeconds = 99 },
		"bypassTUN":  func(r *ConnectionRequest) { r.BypassTUN = true },
		"locale":     func(r *ConnectionRequest) { r.PreferredLocale = "zh_CN.UTF-8" },
		"persistent": func(r *ConnectionRequest) { r.PersistentSessionMode, r.PersistentSessionName = "tmux", "main" },
		"hostCase":   func(r *ConnectionRequest) { r.Host = "example.com" },
		"portZero":   func(r *ConnectionRequest) { r.Port = 0 },
	}
	for name, mutate := range same {
		req := base
		mutate(&req)
		if !declaredIdentity(t, req).Equal(ref) {
			t.Errorf("%s (outside the identity definition) changed the identity", name)
		}
	}
	// Account scope / generation and trust revision are part of the identity.
	declare := func(ictx IdentityContext) AuthIdentity {
		d, err := DeclareAuth(base, ictx)
		if err != nil {
			t.Fatal(err)
		}
		return newAuthIdentity(d.header, d.endpoints)
	}
	a1 := declare(IdentityContext{AccountScope: "user-a", AccountGeneration: 1})
	if declare(IdentityContext{AccountScope: "user-a", AccountGeneration: 2}).Equal(a1) {
		t.Error("account generation change did not change the identity")
	}
	if declare(IdentityContext{AccountScope: "user-a", AccountGeneration: 1, Trust: func(int) TrustIdentity {
		return TrustIdentity{Name: "example.com", Port: 22, Revision: 7}
	}}).Equal(a1) {
		t.Error("trust revision change did not change the identity")
	}
	// Transit prefix of a hop is never the same identity as that host as a target.
	prefix, _ := ref.prefix(0)
	direct := declaredIdentity(t, ConnectionRequest{ServerID: "j1", Host: "bastion", Port: 22, Username: "jump", AuthMethod: "password"})
	if prefix.Equal(direct) || !prefix.IsTransit() || direct.IsTransit() {
		t.Error("transit prefix and direct target identities must differ (G09)")
	}
	if _, err := json.Marshal(ref); err == nil {
		t.Error("AuthIdentity serialized to JSON")
	}
	if s := fmt.Sprintf("%v %+v %#v %s", ref, ref, ref, ref); strings.Contains(s, "Example") || strings.Contains(s, "ops") {
		t.Errorf("AuthIdentity formatting leaked fields: %s", s)
	}
}

// B.11: password tags are domain separated, scoped to the endpoint and keyed per process.
func TestP209R1PasswordTagScopeAndSeparation(t *testing.T) {
	a := passwordTag("srv|h|22|ops", []byte("pw"))
	if a != passwordTag("srv|h|22|ops", []byte("pw")) {
		t.Fatal("password tag is not deterministic within an epoch")
	}
	if a == passwordTag("srv|h|22|root", []byte("pw")) || a == passwordTag("srv|h|22|ops", []byte("pw2")) {
		t.Fatal("password tag does not separate endpoint scope / password")
	}
	if a == identityTag("airtty/auth/password/v1", "pw") {
		t.Fatal("password tag collides with another domain")
	}
}

// A06: an attempt aborted after the handshake but before publication publishes
// no transport.
func TestP209R1AbortAfterHandshakeBeforePublish(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := r1PasswordServer(t, vnet, "pw-a")
	pool := NewPool()
	defer pool.Close()
	opts := r1Opts(vnet, nil, "")
	refused := ErrScopeInvalidated
	var committed atomic.Int32
	opts.HostKeyCallback = func(context.Context, HostKeyCheckInfo) error {
		committed.Add(1)
		pool.Disconnect("srv-a06")
		return nil
	}
	pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID: "srv-a06", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "password",
	}, fixtureCredentials(opts, fixturePassword("pw-a")))
	if pc != nil || !errors.Is(err, refused) {
		t.Fatalf("pc=%v err=%v, want refused with no transport", pc, err)
	}
	if committed.Load() != 1 || pool.ActiveCount() != 0 {
		t.Fatalf("commit hook calls=%d pool=%d, want 1 and 0", committed.Load(), pool.ActiveCount())
	}
}

// A09: a published live transport retains no signer, password or callback.
func TestP209R1LiveTransportRetainsNoAuthCallbacksOrKeys(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")
	vnet := newMemNet()
	srv := r1PasswordServer(t, vnet, "pw-a")
	pool := NewPool()
	defer pool.Close()
	opts := r1Opts(vnet, nil, "")

	pc, err := pool.Authenticate(context.Background(), ConnectionRequest{
		ServerID: "srv-a09", Host: srv.host, Port: srv.port, Username: "ops", AuthMethod: "password",
	}, fixtureCredentials(opts, fixturePassword("pw-a")))
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	if pc.entry.dialed.authMethods == nil {
		t.Fatal("observer did not record methods")
	}
	if strings.Contains(fmt.Sprintf("%+v", *pc.entry.dialed), "pw-a") {
		t.Fatal("live transport retains the password")
	}
}
