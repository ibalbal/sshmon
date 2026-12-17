package conn

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/sshcore"
)

func genEd25519Key(t *testing.T) (ssh.PublicKey, ssh.Signer) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return sshPub, signer
}

func genECDSAKey(t *testing.T) ssh.PublicKey {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pub, err := ssh.NewPublicKey(&priv.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	return pub
}

func makeHashedToken(hostname string) string {
	salt := []byte("abcdefghijklmnopqrst")
	mac := hmac.New(sha1.New, salt)
	_, _ = mac.Write([]byte(hostname))
	return "|1|" + base64.StdEncoding.EncodeToString(salt) + "|" + base64.StdEncoding.EncodeToString(mac.Sum(nil))
}

func TestTrustStoreKnownHostsFilesMatchAppName(t *testing.T) {
	dir := t.TempDir()
	app, user := filepath.Join(dir, "app"), filepath.Join(dir, "user")
	store, err := NewFileTrustStore(app, WithUserKnownHostsPath(user))
	if err != nil {
		t.Fatal(err)
	}
	key, _ := genEd25519Key(t)
	raw := makeHashedToken("[private.example]:2222") + " " + formatAuthorizedKey(key) + "\n" +
		"@cert-authority *.test.example,!outside.test.example " + formatAuthorizedKey(key) + "\n"
	if err := os.WriteFile(app, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		host string
		port int
		want []string
	}{
		{"private.example", 2222, []string{app}},
		{"private.example", 22, []string{app, user}},
		{"inside.test.example", 22, []string{app}},
		{"outside.test.example", 22, []string{app, user}},
	} {
		got, err := store.KnownHostsFiles(test.host, test.port)
		if err != nil || !slices.Equal(got, test.want) {
			t.Errorf("%s:%d got %q (%v), want %q", test.host, test.port, got, err, test.want)
		}
	}
}

type stubPromptBroker struct {
	calls   int
	prompts []Prompt
	reply   func(Prompt) (PromptAnswer, error)
}

func (b *stubPromptBroker) Ask(_ context.Context, p Prompt) (PromptAnswer, error) {
	b.calls++
	b.prompts = append(b.prompts, p)
	if b.reply != nil {
		return b.reply(p)
	}
	return PromptAnswer{Accepted: true}, nil
}

func (b *stubPromptBroker) Respond(string, PromptAnswer) error { return nil }

func TestTrustStoreVerifyAcceptAndReset(t *testing.T) {
	key1, _ := genEd25519Key(t)
	key2 := genECDSAKey(t)
	khPath := filepath.Join(t.TempDir(), "known_hosts")
	fixed := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)

	s, err := NewFileTrustStore(khPath, WithUserKnownHostsPath(""), WithClock(func() time.Time { return fixed }))
	if err != nil {
		t.Fatal(err)
	}
	if s.Path() != khPath {
		t.Fatalf("Path()=%q want %q", s.Path(), khPath)
	}
	if res, err := s.Check("10.0.0.1", 22, key1); err != nil || res != TrustUnknown {
		t.Fatalf("missing file: res=%v err=%v", res, err)
	}
	for _, port := range []int{22, 2222} {
		if err := s.Accept("10.0.0.1", port, key1, false); err != nil {
			t.Fatalf("accept port %d: %v", port, err)
		}
		if res, err := s.Check("10.0.0.1", port, key1); err != nil || res != TrustKnown {
			t.Fatalf("check port %d: res=%v err=%v", port, res, err)
		}
	}
	d, err := s.CheckDetailed("10.0.0.1", 22, key2)
	if err != nil || d.Result != TrustChanged || d.Source != TrustSourceApp ||
		d.PreviousAlgorithm != key1.Type() || d.PreviousFingerprint != ssh.FingerprintSHA256(key1) {
		t.Fatalf("changed detail mismatch: %+v err=%v", d, err)
	}
	if err := s.Accept("10.0.0.1", 22, key2, false); !errors.Is(err, ErrTrustHostChanged) {
		t.Fatalf("replace=false should reject changed key, got %v", err)
	}

	// Append comma-separated entry + hashed |1| entry for [10.0.0.1]:2222.
	hashed2222 := makeHashedToken("[10.0.0.1]:2222")
	raw, _ := os.ReadFile(khPath)
	raw = append(raw, []byte(
		knownhosts.Line([]string{"10.0.0.1", "alias.example.com"}, key1)+"\n"+
			hashed2222+" "+formatAuthorizedKey(key1)+"\n",
	)...)
	if err := os.WriteFile(khPath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	// §8 Q14: Reset removes only plain [10.0.0.1]:2222 and preserves hashed |1| line.
	removed, err := s.ResetWithCount("10.0.0.1", 2222)
	if err != nil || removed != 1 {
		t.Fatalf("ResetWithCount 2222: removed=%d err=%v", removed, err)
	}
	if res, err := s.Check("10.0.0.1", 2222, key1); err != nil || res != TrustKnown {
		t.Fatalf("hashed 2222 pin should remain active: res=%v err=%v", res, err)
	}
	if err := s.Reset("10.0.0.1", 2222); !errors.Is(err, ErrTrustHashed) {
		t.Fatalf("second Reset on hashed pin: got %v want ErrTrustHashed", err)
	}
	if err := s.Reset("(hashed)", 22); !errors.Is(err, ErrTrustHashed) {
		t.Fatalf("Reset((hashed)): got %v want ErrTrustHashed", err)
	}

	// Reset port 22 removes standalone + comma entry, preserving alias.example.com and hashed 2222.
	removed, err = s.ResetWithCount("10.0.0.1", 22)
	if err != nil || removed != 2 {
		t.Fatalf("ResetWithCount 22: removed=%d err=%v", removed, err)
	}
	after, _ := os.ReadFile(khPath)
	if strings.Contains(string(after), "10.0.0.1") {
		t.Fatalf("expected plain 10.0.0.1 and meta removed, got:\n%s", after)
	}
	if !strings.Contains(string(after), "alias.example.com") || !strings.Contains(string(after), hashed2222) {
		t.Fatalf("expected sibling alias and hashed line preserved, got:\n%s", after)
	}

	// mesh-host-ssh:<id> <-> mesh-host-ssh-<id> matching.
	if err := s.Accept("mesh-host-ssh-node1", 22, key1, false); err != nil {
		t.Fatal(err)
	}
	if res, err := s.Check("mesh-host-ssh:Node1", 22, key1); err != nil || res != TrustKnown {
		t.Fatalf("mesh-host-ssh colon lookup: res=%v err=%v", res, err)
	}
	if removed, err := s.ResetWithCount("mesh-host-ssh:NODE1", 22); err != nil || removed != 1 {
		t.Fatalf("mesh-host-ssh colon reset: removed=%d err=%v", removed, err)
	}
}

func TestTrustStorePolicyErrorsAndCertificates(t *testing.T) {
	key, _ := genEd25519Key(t)
	dir := t.TempDir()
	appPath := filepath.Join(dir, "app_known_hosts")
	userPath := filepath.Join(dir, "user_known_hosts")
	const host = "server.example"

	line := knownhosts.Line([]string{host}, key)
	policy := "@revoked " + line + "\n@cert-authority " + line + "\n"
	if err := os.WriteFile(appPath, []byte(line+"\n"+policy), 0o600); err != nil {
		t.Fatal(err)
	}
	s, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(userPath))
	if err != nil {
		t.Fatal(err)
	}
	if res, err := s.Check(host, 22, key); err != nil || res != TrustRevoked {
		t.Fatalf("expected TrustRevoked, got res=%v err=%v", res, err)
	}
	if err := s.Accept(host, 22, key, true); !errors.Is(err, ErrHostKeyRevoked) {
		t.Fatalf("accept revoked: got %v want ErrHostKeyRevoked", err)
	}
	if removed, err := s.ResetWithCount(host, 22); err != nil || removed != 1 {
		t.Fatalf("reset should remove only plain pin: removed=%d err=%v", removed, err)
	}
	if got, _ := os.ReadFile(appPath); string(got) != policy {
		t.Fatalf("policy rows mutated: got %q want %q", got, policy)
	}
	if _, err := s.Check(host, 22, nil); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("nil key: got %v", err)
	}

	// Malformed file and directory fail closed.
	_ = os.WriteFile(appPath, []byte("invalid known_hosts entry\n"), 0o600)
	if _, err := s.Check(host, 22, key); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("malformed file: got %v", err)
	}
	dirStore, _ := NewFileTrustStore(dir, WithUserKnownHostsPath(""))
	if _, err := dirStore.Check(host, 22, key); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("directory known_hosts: got %v", err)
	}

	// Host certificate authority + cert key / CA key / cert blob revocation.
	_, caSigner := genEd25519Key(t)
	hostPub, _ := genEd25519Key(t)
	now := time.Now()
	cert := &ssh.Certificate{
		Key: hostPub, CertType: ssh.HostCert, ValidPrincipals: []string{host},
		ValidAfter: uint64(now.Add(-time.Minute).Unix()), ValidBefore: uint64(now.Add(time.Minute).Unix()),
	}
	if err := cert.SignCert(rand.Reader, caSigner); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(appPath)
	if _, err := s.Check(host, 22, cert); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("cert without CA: got %v", err)
	}
	if err := s.Accept(host, 22, cert, false); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("accept cert without CA should fail: got %v", err)
	}

	caLine := "@cert-authority " + knownhosts.Line([]string{host}, caSigner.PublicKey()) + "\n"
	_ = os.WriteFile(appPath, []byte(caLine), 0o600)
	if d, err := s.CheckDetailed(host, 22, cert); err != nil || d.Result != TrustKnown || d.Source != TrustSourceApp {
		t.Fatalf("valid cert via app CA: %+v err=%v", d, err)
	}
	for _, tc := range []struct {
		name string
		rev  ssh.PublicKey
	}{
		{"cert.Key", hostPub},
		{"cert.SignatureKey", caSigner.PublicKey()},
		{"cert blob", cert},
	} {
		_ = os.WriteFile(userPath, []byte("@revoked * "+formatAuthorizedKey(tc.rev)+"\n"), 0o600)
		if res, err := s.Check(host, 22, cert); err != nil || res != TrustRevoked {
			t.Fatalf("revoked %s in user file: res=%v err=%v", tc.name, res, err)
		}
	}
}

func TestTrustStoreAppBeforeUserPrecedence(t *testing.T) {
	appKey, _ := genEd25519Key(t)
	userKey := genECDSAKey(t)
	dir := t.TempDir()
	appPath := filepath.Join(dir, "app_kh")
	userPath := filepath.Join(dir, "user_kh")
	hashedUser := makeHashedToken("secret.example")
	userOrig := fmt.Sprintf("both.example %s\nuseronly.example %s\n%s %s\n",
		formatAuthorizedKey(userKey), formatAuthorizedKey(userKey), hashedUser, formatAuthorizedKey(userKey))
	_ = os.WriteFile(userPath, []byte(userOrig), 0o600)

	s, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(userPath))
	if err != nil {
		t.Fatal(err)
	}
	// Replace user key for both.example into app store without touching user file.
	if err := s.Accept("both.example", 22, appKey, false); !errors.Is(err, ErrTrustHostChanged) {
		t.Fatalf("expected ErrTrustHostChanged against user pin, got %v", err)
	}
	if err := s.Accept("both.example", 22, appKey, true); err != nil {
		t.Fatal(err)
	}
	// App matches while user differs -> TrustKnown (app).
	if d, err := s.CheckDetailed("both.example", 22, appKey); err != nil || d.Result != TrustKnown || d.Source != TrustSourceApp {
		t.Fatalf("app match shadowing user: %+v err=%v", d, err)
	}
	// Presenting user key when app differs -> TrustChanged (app), must NOT fall through to user!
	d, err := s.CheckDetailed("both.example", 22, userKey)
	if err != nil || d.Result != TrustChanged || d.Source != TrustSourceApp || d.PreviousAlgorithm != appKey.Type() {
		t.Fatalf("expected app shadowing user key: %+v err=%v", d, err)
	}
	// User-only entry check + Reset errors.
	if d, err := s.CheckDetailed("useronly.example", 22, userKey); err != nil || d.Result != TrustKnown || d.Source != TrustSourceUser {
		t.Fatalf("useronly check: %+v err=%v", d, err)
	}
	if err := s.Reset("useronly.example", 22); !errors.Is(err, ErrTrustReadOnly) {
		t.Fatalf("reset useronly: got %v want ErrTrustReadOnly", err)
	}
	if err := s.Reset("secret.example", 22); !errors.Is(err, ErrTrustHashed) {
		t.Fatalf("reset user hashed: got %v want ErrTrustHashed", err)
	}
	if got, _ := os.ReadFile(userPath); string(got) != userOrig {
		t.Fatalf("user known_hosts was modified!")
	}
	// User @revoked still overrides app pin.
	_ = os.WriteFile(userPath, []byte(userOrig+"@revoked * "+formatAuthorizedKey(appKey)+"\n"), 0o600)
	if res, err := s.Check("both.example", 22, appKey); err != nil || res != TrustRevoked {
		t.Fatalf("user @revoked must override app pin: res=%v err=%v", res, err)
	}
}

func TestTrustStoreScopedIPv6AndListRoundTrip(t *testing.T) {
	k1, _ := genEd25519Key(t)
	k2, _ := genEd25519Key(t)
	dir := t.TempDir()
	appPath := filepath.Join(dir, "app_kh")
	userPath := filepath.Join(dir, "user_kh")
	fixed := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)
	hashed := makeHashedToken("hidden.example")
	_ = os.WriteFile(userPath, []byte(
		"[198.51.100.20]:2222 "+formatAuthorizedKey(k2)+"\n"+
			hashed+" "+formatAuthorizedKey(k2)+"\n"+
			"@revoked * "+formatAuthorizedKey(genECDSAKey(t))+"\n",
	), 0o600)

	s, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(userPath), WithClock(func() time.Time { return fixed }))
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		host  string
		port  int
		scope string
	}{
		{"airtty-scope-3f2a9c1b7d4e-10.0.0.5:22", 22, "jump: bastion.example.com:22"},
		{"airtty-scope-3f2a9c1b7d4e-10.0.0.5:2222", 2222, "jump: bastion.example.com:22"},
		{"airtty-scope-3f2a9c1b7d4e-[fd00::5]:22", 22, "subnet: peer-1"},
		{"airtty-scope-3f2a9c1b7d4e-[fd00::5]:2222", 2222, "subnet: peer-1"},
		{"mesh-host-ssh-peer1", 22, "hostSSH: peer1"},
		{"192.0.2.10", 22, ""},
		{"host.example.com", 2222, ""},
		{"2001:db8::1", 22, ""},
		{"2001:db8::1", 2222, ""},
	}
	for _, tc := range cases {
		if err := s.AcceptWithScope(tc.host, tc.port, k1, false, tc.scope); err != nil {
			t.Fatalf("AcceptWithScope(%s:%d): %v", tc.host, tc.port, err)
		}
	}
	// File must stay 100% parseable by x/crypto knownhosts.New and directly match IPv4 scoped tokens.
	khCB, err := knownhosts.New(appPath)
	if err != nil {
		t.Fatalf("knownhosts.New(appPath) failed: %v", err)
	}
	for _, scAddr := range []string{"airtty-scope-3f2a9c1b7d4e-10.0.0.5:22", "airtty-scope-3f2a9c1b7d4e-10.0.0.5:2222"} {
		if err := khCB(scAddr, knownHostAddr(scAddr), k1); err != nil {
			t.Fatalf("knownhosts.New direct match %s: %v", scAddr, err)
		}
	}
	for _, tc := range cases {
		if res, err := s.Check(tc.host, tc.port, k1); err != nil || res != TrustKnown {
			t.Fatalf("Check(%s:%d) k1: res=%v err=%v", tc.host, tc.port, res, err)
		}
		if res, err := s.Check(tc.host, tc.port, k2); err != nil || res != TrustChanged {
			t.Fatalf("Check(%s:%d) k2: res=%v err=%v", tc.host, tc.port, res, err)
		}
	}
	entries, err := s.List()
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != len(cases)+2 {
		t.Fatalf("List count=%d want %d", len(entries), len(cases)+2)
	}
	if entries[0].Source != TrustSourceApp || entries[len(entries)-1].Source != TrustSourceUser {
		t.Fatalf("expected app entries before user entries")
	}
	foundScoped, foundHashed := false, false
	for _, e := range entries {
		if _, _, _, _, err := ssh.ParseAuthorizedKey([]byte(e.PublicKey)); err != nil {
			t.Fatalf("entry %+v invalid PublicKey: %v", e, err)
		}
		if e.Host == "airtty-scope-3f2a9c1b7d4e-10.0.0.5:22" && e.Port == 22 && e.Scope == "jump: bastion.example.com:22" && e.AddedAt.Equal(fixed) {
			foundScoped = true
		}
		if e.Hashed && e.Host == "(hashed)" && e.Port == 22 && e.Source == TrustSourceUser {
			foundHashed = true
		}
	}
	if !foundScoped || !foundHashed {
		t.Fatalf("foundScoped=%v foundHashed=%v", foundScoped, foundHashed)
	}
	// Removing :2222 must not disturb :22 for both IPv4 and IPv6 scoped hosts.
	for i := len(cases) - 1; i >= 0; i-- {
		tc := cases[i]
		if err := s.Reset(tc.host, tc.port); err != nil {
			t.Fatalf("Reset(%s:%d): %v", tc.host, tc.port, err)
		}
		if res, err := s.Check(tc.host, tc.port, k1); err != nil || res != TrustUnknown {
			t.Fatalf("after Reset(%s:%d): res=%v err=%v", tc.host, tc.port, res, err)
		}
		if tc.port == 2222 && strings.HasPrefix(tc.host, scopedHostPrefix) {
			peer22 := strings.TrimSuffix(tc.host, ":2222") + ":22"
			if res, err := s.Check(peer22, 22, k1); err != nil || res != TrustKnown {
				t.Fatalf("resetting %s disturbed %s: res=%v err=%v", tc.host, peer22, res, err)
			}
		}
	}

	// In-memory store (appPath == "").
	mem, err := NewFileTrustStore("", WithUserKnownHostsPath(""), WithClock(func() time.Time { return fixed }))
	if err != nil || mem.Path() != "" {
		t.Fatalf("in-memory init: path=%q err=%v", mem.Path(), err)
	}
	_ = mem.AcceptWithScope("10.0.0.9", 2222, k1, false, "test")
	if res, _ := mem.Check("10.0.0.9", 2222, k1); res != TrustKnown {
		t.Fatalf("in-memory check=%v", res)
	}
	if list, _ := mem.List(); len(list) != 1 || list[0].Scope != "test" {
		t.Fatalf("in-memory list=%+v", list)
	}
	_ = mem.Reset("10.0.0.9", 2222)
	if res, _ := mem.Check("10.0.0.9", 2222, k1); res != TrustUnknown {
		t.Fatalf("in-memory after reset=%v", res)
	}
}

func TestTrustStoreHostKeyCallback(t *testing.T) {
	k1, _ := genEd25519Key(t)
	k2 := genECDSAKey(t)
	dir := t.TempDir()
	appPath := filepath.Join(dir, "app_kh")
	s, _ := NewFileTrustStore(appPath, WithUserKnownHostsPath(""))
	target := ConnectionTarget{
		ServerID: "srv-1", Host: "10.0.0.5", Port: 22, Username: "alice",
		JumpChain: []ConnectionHop{{ID: "hop-1", Host: "bastion.example.com", Port: 22, Username: "jumpuser"}},
	}

	// Non-interactive fails closed without calling broker.
	broker := &stubPromptBroker{}
	cbOff := s.HostKeyCallback(target, broker, "sess-1", false)
	if err := cbOff(context.Background(), sshcore.HostKeyCheckInfo{Host: "10.0.0.5", Port: 22, Key: k1}); !errors.Is(err, sshcore.ErrHostKeyUnknown) || broker.calls != 0 {
		t.Fatalf("non-interactive unknown: err=%v calls=%d", err, broker.calls)
	}

	// Cancelled prompt returns ErrPromptCancelled.
	broker.reply = func(Prompt) (PromptAnswer, error) { return PromptAnswer{Accepted: false, Reason: "cancelled"}, nil }
	cb := s.HostKeyCallback(target, broker, "sess-1", true)
	if err := cb(context.Background(), sshcore.HostKeyCheckInfo{Host: "10.0.0.5", Port: 22, Key: k1}); !errors.Is(err, sshcore.ErrPromptCancelled) {
		t.Fatalf("cancelled: got %v", err)
	}

	// Rejected unknown -> ErrHostTrustRejected.
	broker.reply = func(Prompt) (PromptAnswer, error) { return PromptAnswer{Accepted: false}, nil }
	if err := cb(context.Background(), sshcore.HostKeyCheckInfo{Host: "10.0.0.5", Port: 22, Key: k1}); !errors.Is(err, sshcore.ErrHostTrustRejected) {
		t.Fatalf("rejected unknown: got %v", err)
	}

	// Accepted unknown persists scoped pin.
	broker.reply = func(Prompt) (PromptAnswer, error) { return PromptAnswer{Accepted: true}, nil }
	if err := cb(context.Background(), sshcore.HostKeyCheckInfo{Host: "10.0.0.5", Port: 22, Key: k1}); err != nil {
		t.Fatalf("accept unknown: %v", err)
	}
	last := broker.prompts[len(broker.prompts)-1]
	if last.Kind != sshcore.PromptHostKeyUnknown || last.SessionID != "sess-1" || last.ServerID != "srv-1" ||
		last.Username != "alice" || last.Echo || last.PublicKey != formatAuthorizedKey(k1) || last.JumpHop != nil {
		t.Fatalf("unexpected unknown prompt: %+v", last)
	}

	// Jump hop 0: pin k1, then present k2 -> verify hostKeyChanged Q3 fields & cloned JumpHop.
	_ = s.Accept("bastion.example.com", 22, k1, false)
	hop := 0
	broker.reply = func(Prompt) (PromptAnswer, error) { return PromptAnswer{Accepted: false}, nil }
	if err := cb(context.Background(), sshcore.HostKeyCheckInfo{IsJump: true, JumpHop: &hop, Host: "bastion.example.com", Port: 22, Key: k2}); !errors.Is(err, sshcore.ErrHostKeyChanged) {
		t.Fatalf("rejected changed: got %v", err)
	}
	hop = 99 // Mutating caller's int must not affect captured prompt.
	cp := broker.prompts[len(broker.prompts)-1]
	if cp.Kind != sshcore.PromptHostKeyChanged || cp.JumpHop == nil || *cp.JumpHop != 0 ||
		cp.PreviousAlgorithm != k1.Type() || cp.PreviousFingerprint != ssh.FingerprintSHA256(k1) ||
		cp.PublicKey != formatAuthorizedKey(k2) || cp.Username != "jumpuser" || cp.ServerID != "srv-1" || cp.Echo {
		t.Fatalf("unexpected changed prompt: %+v", cp)
	}
	hop = 0
	broker.reply = func(Prompt) (PromptAnswer, error) { return PromptAnswer{Accepted: true}, nil }
	if err := cb(context.Background(), sshcore.HostKeyCheckInfo{IsJump: true, JumpHop: &hop, Host: "bastion.example.com", Port: 22, Key: k2}); err != nil {
		t.Fatalf("accept changed: %v", err)
	}
	if res, _ := s.Check("bastion.example.com", 22, k2); res != TrustKnown {
		t.Fatalf("expected replaced key known, got %v", res)
	}

	// TOCTOU: competing pin recorded while hostKeyUnknown prompt is open must fail with ErrTrustHostChanged.
	toctouTarget := ConnectionTarget{ServerID: "srv-race", Host: "race.example.com", Port: 22}
	broker.reply = func(Prompt) (PromptAnswer, error) {
		_ = s.Accept("race.example.com", 22, k2, false)
		return PromptAnswer{Accepted: true}, nil
	}
	if err := s.HostKeyCallback(toctouTarget, broker, "sess-race", true)(context.Background(), sshcore.HostKeyCheckInfo{Host: "race.example.com", Port: 22, Key: k1}); !errors.Is(err, ErrTrustHostChanged) {
		t.Fatalf("TOCTOU accept unknown: got %v want ErrTrustHostChanged", err)
	}

	// Revoked key NEVER invokes broker and matches both ErrHostKeyRevoked and ErrHostTrustRejected.
	raw, _ := os.ReadFile(appPath)
	_ = os.WriteFile(appPath, append(raw, []byte("@revoked * "+formatAuthorizedKey(k2)+"\n")...), 0o600)
	beforeCalls := broker.calls
	reqCB := s.HostKeyCallbackForRequest(sshcore.ConnectionRequest{Host: "bastion.example.com", Port: 22}, broker, "sess-2", true)
	err := reqCB(context.Background(), sshcore.HostKeyCheckInfo{Host: "bastion.example.com", Port: 22, Key: k2})
	if !errors.Is(err, ErrHostKeyRevoked) || !errors.Is(err, sshcore.ErrHostTrustRejected) || broker.calls != beforeCalls {
		t.Fatalf("revoked callback: err=%v calls=%d/%d", err, broker.calls, beforeCalls)
	}
}
