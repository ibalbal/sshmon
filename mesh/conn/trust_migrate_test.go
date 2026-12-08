package conn

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestMigrateLegacyJSONAndAutoPromote(t *testing.T) {
	kDirect, _ := genEd25519Key(t)
	kHostSSH, _ := genEd25519Key(t)
	kPeerPriv, _ := genEd25519Key(t)
	kPeerPub, _ := genEd25519Key(t)
	kJumpPriv, _ := genEd25519Key(t)
	kJumpMulti, _ := genEd25519Key(t)
	kJumpV6, _ := genEd25519Key(t)
	kJumpPub, _ := genEd25519Key(t)
	kOther := genECDSAKey(t)

	dir := t.TempDir()
	appPath := filepath.Join(dir, "known_hosts")
	legacyPath := filepath.Join(dir, "known_hosts.json")
	trustedAt := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)

	// Missing legacy JSON is a clean no-op.
	s0, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(""), WithLegacyJSONPath(legacyPath))
	if err != nil {
		t.Fatal(err)
	}
	if rep := s0.MigrationReport(); rep.JSONMigrated || rep.JSONEntriesImported != 0 {
		t.Fatalf("missing json report=%+v", rep)
	}

	entries := []legacyJSONEntry{
		{ScopeKey: "direct:192.0.2.10:22", Target: "192.0.2.10:22", KeyType: kDirect.Type(), Fingerprint: ssh.FingerprintSHA256(kDirect), TrustedAt: trustedAt},
		{ScopeKey: "mesh-host-ssh:Peer-One", Target: "mesh-host-ssh:peer-one", KeyType: kHostSSH.Type(), Fingerprint: ssh.FingerprintSHA256(kHostSSH), TrustedAt: trustedAt},
		{ScopeKey: "peer:Peer-Sub:10.0.0.5:22", Target: "10.0.0.5:22", KeyType: kPeerPriv.Type(), Fingerprint: ssh.FingerprintSHA256(kPeerPriv), TrustedAt: trustedAt},
		{ScopeKey: "peer:Peer-Sub:web.example.com:2222", Target: "web.example.com:2222", KeyType: kPeerPub.Type(), Fingerprint: ssh.FingerprintSHA256(kPeerPub), TrustedAt: trustedAt},
		{ScopeKey: "jump:bastion.example.com:22:10.0.0.6:22", Target: "10.0.0.6:22", KeyType: kJumpPriv.Type(), Fingerprint: ssh.FingerprintSHA256(kJumpPriv), TrustedAt: trustedAt},
		{ScopeKey: "jump:b1.example.com:22->b2.example.com:2222:10.0.0.7:22", Target: "10.0.0.7:22", KeyType: kJumpMulti.Type(), Fingerprint: ssh.FingerprintSHA256(kJumpMulti), TrustedAt: trustedAt},
		{ScopeKey: "jump:[2001:db8::1]:22:[fd00::5]:2222", Target: "[fd00::5]:2222", KeyType: kJumpV6.Type(), Fingerprint: ssh.FingerprintSHA256(kJumpV6), TrustedAt: trustedAt},
		{ScopeKey: "jump:bastion.example.com:22:198.51.100.9:22", Target: "198.51.100.9:22", KeyType: kJumpPub.Type(), Fingerprint: ssh.FingerprintSHA256(kJumpPub), TrustedAt: trustedAt},
		// Incomplete entry must be skipped.
		{ScopeKey: "direct:bad.example:22", KeyType: "", Fingerprint: "SHA256:abc"},
	}
	data, _ := json.Marshal(entries)
	if err := os.WriteFile(legacyPath, data, 0o600); err != nil {
		t.Fatal(err)
	}

	s1, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(""), WithLegacyJSONPath(legacyPath))
	if err != nil {
		t.Fatal(err)
	}
	if rep := s1.MigrationReport(); !rep.JSONMigrated || rep.JSONEntriesImported != 8 {
		t.Fatalf("migration report=%+v want migrated=true imported=8", rep)
	}
	if _, err := os.Stat(legacyPath); !os.IsNotExist(err) {
		t.Fatalf("legacy json should have been renamed, stat err=%v", err)
	}
	if _, err := os.Stat(legacyPath + ".migrated"); err != nil {
		t.Fatalf("missing .migrated file: %v", err)
	}
	pinInfo, err := os.Stat(appPath + ".legacy-pins.json")
	if err != nil || pinInfo.Mode().Perm() != 0o600 {
		t.Fatalf("legacy pins sidecar stat=%v mode=%v", err, pinInfo)
	}

	// Second startup is strictly idempotent and reloads un-promoted pins.
	s2, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(""), WithLegacyJSONPath(legacyPath))
	if err != nil {
		t.Fatal(err)
	}
	if rep := s2.MigrationReport(); rep.JSONMigrated || rep.JSONEntriesImported != 0 {
		t.Fatalf("rerun report=%+v want no-op", rep)
	}

	// Mismatched key returns TrustChanged with legacy algo/fingerprint.
	d, err := s2.CheckDetailed("192.0.2.10", 22, kOther)
	if err != nil || d.Result != TrustChanged || d.Source != TrustSourceApp ||
		d.PreviousAlgorithm != kDirect.Type() || d.PreviousFingerprint != ssh.FingerprintSHA256(kDirect) {
		t.Fatalf("legacy mismatch detail=%+v err=%v", d, err)
	}

	// Matching keys auto-promote into app known_hosts with full PublicKey + scope.
	peerPrivHost, _, peerPrivScope := TrustName(Target{Host: "10.0.0.5", Port: 22, PeerNodeID: "Peer-Sub", PeerService: proto.PeerServiceSubnet})
	jumpPrivHost, _, jumpPrivScope := TrustName(Target{Host: "10.0.0.6", Port: 22, JumpChain: []sshcore.JumpConfig{{Host: "bastion.example.com", Port: 22}}})
	jumpMultiHost, _, _ := TrustName(Target{Host: "10.0.0.7", Port: 22, JumpChain: []sshcore.JumpConfig{{Host: "b1.example.com", Port: 22}, {Host: "b2.example.com", Port: 2222}}})
	jumpV6Host, _, _ := TrustName(Target{Host: "fd00::5", Port: 2222, JumpChain: []sshcore.JumpConfig{{Host: "2001:db8::1", Port: 22}}})

	promoteChecks := []struct {
		host string
		port int
		key  ssh.PublicKey
	}{
		{"192.0.2.10", 22, kDirect},
		{"mesh-host-ssh-peer-one", 22, kHostSSH},
		{peerPrivHost, 22, kPeerPriv},
		{"web.example.com", 2222, kPeerPub},
		{jumpPrivHost, 22, kJumpPriv},
		{jumpMultiHost, 22, kJumpMulti},
	}
	for _, pc := range promoteChecks {
		if d, err := s2.CheckDetailed(pc.host, pc.port, pc.key); err != nil || d.Result != TrustKnown || d.Source != TrustSourceApp {
			t.Fatalf("auto-promote %s:%d: %+v err=%v", pc.host, pc.port, d, err)
		}
	}
	list, err := s2.List()
	if err != nil || len(list) != len(promoteChecks) {
		t.Fatalf("promoted List len=%d err=%v", len(list), err)
	}
	for _, e := range list {
		if e.Host == peerPrivHost && (e.Scope != peerPrivScope || !e.AddedAt.Equal(trustedAt)) {
			t.Fatalf("promoted peer scope/time mismatch: %+v", e)
		}
		if e.Host == jumpPrivHost && e.Scope != jumpPrivScope {
			t.Fatalf("promoted jump scope mismatch: %+v", e)
		}
	}

	// Accept(replace=true) replaces un-promoted legacy pin for jumpV6Host.
	if err := s2.Accept(jumpV6Host, 2222, kOther, true); err != nil {
		t.Fatalf("replace legacy pin: %v", err)
	}
	if res, _ := s2.Check(jumpV6Host, 2222, kOther); res != TrustKnown {
		t.Fatalf("replaced legacy v6 check=%v", res)
	}

	// Reset removes final un-promoted legacy pin (kJumpPub) and removes sidecar file.
	if n, err := s2.ResetWithCount("198.51.100.9", 22); err != nil || n != 1 {
		t.Fatalf("reset un-promoted legacy pin: n=%d err=%v", n, err)
	}
	if res, _ := s2.Check("198.51.100.9", 22, kJumpPub); res != TrustUnknown {
		t.Fatalf("after reset legacy pin: %v", res)
	}
	if _, err := os.Stat(appPath + ".legacy-pins.json"); !os.IsNotExist(err) {
		t.Fatalf("expected empty sidecar file removed, err=%v", err)
	}
}

func TestMigrateLegacyJSONInvalidPreservesFile(t *testing.T) {
	dir := t.TempDir()
	appPath := filepath.Join(dir, "known_hosts")
	badPath := filepath.Join(dir, "known_hosts.json")
	_ = os.WriteFile(badPath, []byte("{not-an-array"), 0o600)

	if _, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(""), WithLegacyJSONPath(badPath)); err == nil {
		t.Fatalf("expected error on invalid legacy JSON")
	}
	if _, err := os.Stat(badPath); err != nil {
		t.Fatalf("invalid legacy JSON should remain in place: %v", err)
	}
}

func TestLegacySSHMonAliasMatchesSwiftFormula(t *testing.T) {
	wantHash := func(components ...string) string {
		sum := sha256.Sum256([]byte(strings.Join(components, "\x00")))
		return fmt.Sprintf("sshmon-%x", sum)
	}

	if got := LegacySSHMonAlias(Target{ServerID: "srv-1", Host: "192.0.2.10", Port: 22}); got != "" {
		t.Fatalf("direct target alias=%q want empty", got)
	}
	tSubnet := Target{ServerID: "srv-1", Host: "10.0.0.5", Port: 0, PeerNodeID: "Peer-1", PeerService: proto.PeerServiceSubnet}
	if got, want := LegacySSHMonAlias(tSubnet), wantHash("peer:Peer-1", "srv-1", "10.0.0.5", "22"); got != want {
		t.Fatalf("subnet alias=%q want %q", got, want)
	}
	tHostSSH := Target{ServerID: "srv-2", Host: "127.0.0.1", Port: 22, PeerNodeID: "Peer-2", PeerService: proto.PeerServiceHostSSH}
	if got, want := LegacySSHMonAlias(tHostSSH), wantHash("mesh-host-ssh:Peer-2", "srv-2", "127.0.0.1", "22"); got != want {
		t.Fatalf("hostSSH alias=%q want %q", got, want)
	}
	tMultiJump := Target{
		ServerID: "srv-3", Host: "10.0.0.9", Port: 2222,
		PeerNodeID: "Peer-3", PeerService: proto.PeerServiceSubnet,
		JumpChain: []sshcore.JumpConfig{
			{ID: "11111111-1111-1111-1111-111111111111", Host: "b1.example.com", Port: 22},
			{ID: "22222222-2222-2222-2222-222222222222", Host: "b2.example.com", Port: 2222},
		},
	}
	wantMulti := wantHash("peer:Peer-3", "jumps:11111111-1111-1111-1111-111111111111->22222222-2222-2222-2222-222222222222", "srv-3", "10.0.0.9", "2222")
	if got := LegacySSHMonAlias(tMultiJump); got != wantMulti {
		t.Fatalf("multi-jump alias=%q want %q", got, wantMulti)
	}
	tJumpPrefix := Target{ServerID: "jump:ABC", Host: "bastion.example.com", Port: 22}
	if got, want := LegacySSHMonAlias(tJumpPrefix), wantHash("jump", "jump:ABC", "bastion.example.com", "22"); got != want {
		t.Fatalf("jump prefix alias=%q want %q", got, want)
	}
}

func TestMigrateLegacySSHMonAliases(t *testing.T) {
	k1, _ := genEd25519Key(t)
	k2 := genECDSAKey(t)
	k3, _ := genEd25519Key(t)
	fixed := time.Date(2026, 12, 8, 8, 0, 0, 0, time.UTC)
	oldTS := time.Date(2026, 6, 1, 0, 0, 0, 0, time.UTC)

	tScoped := Target{
		ServerID: "srv-a", Host: "10.0.0.5", Port: 22,
		JumpChain: []sshcore.JumpConfig{{ID: "J-1", Host: "bastion.example.com", Port: 22}},
	}
	tPublic2222 := Target{
		ServerID: "srv-b", Host: "198.51.100.20", Port: 2222,
		PeerNodeID: "Peer-B", PeerService: proto.PeerServiceSubnet,
	}
	tHostSSH := Target{
		ServerID: "srv-c", Host: "", Port: 22,
		PeerNodeID: "Peer-C", PeerService: proto.PeerServiceHostSSH,
	}
	aliasA := LegacySSHMonAlias(tScoped)
	aliasB := LegacySSHMonAlias(tPublic2222)
	aliasC := LegacySSHMonAlias(tHostSSH)
	unmatchedAlias := "sshmon-" + strings.Repeat("a", 64)
	hashed := makeHashedToken("keep.example")

	appPath := filepath.Join(t.TempDir(), "known_hosts")
	initial := strings.Join([]string{
		"# user comment preserved",
		formatMetaLine(aliasA, oldTS, ""),
		aliasA + ",sibling.example " + formatAuthorizedKey(k1) + " keep-comment",
		fmt.Sprintf("[%s]:2222 %s", aliasB, formatAuthorizedKey(k2)),
		aliasC + " " + formatAuthorizedKey(k3),
		unmatchedAlias + " " + formatAuthorizedKey(k1),
		hashed + " " + formatAuthorizedKey(k1),
		"@revoked " + aliasA + " " + formatAuthorizedKey(k2),
		"@cert-authority *.example " + formatAuthorizedKey(k3),
	}, "\n") + "\n"
	_ = os.WriteFile(appPath, []byte(initial), 0o600)

	targets := []Target{tScoped, tPublic2222, tHostSSH}
	s, err := NewFileTrustStore(appPath, WithUserKnownHostsPath(""), WithLegacyAliasTargets(targets), WithClock(func() time.Time { return fixed }))
	if err != nil {
		t.Fatal(err)
	}
	if rep := s.MigrationReport(); rep.AliasesRewritten != 3 {
		t.Fatalf("AliasesRewritten=%d want 3", rep.AliasesRewritten)
	}

	after, _ := os.ReadFile(appPath)
	text := string(after)
	newA, _, scopeA := TrustName(tScoped)
	for _, mustKeep := range []string{
		"# user comment preserved",
		newA + ",sibling.example " + formatAuthorizedKey(k1) + " keep-comment",
		"[198.51.100.20]:2222 " + formatAuthorizedKey(k2),
		"mesh-host-ssh-peer-c " + formatAuthorizedKey(k3),
		unmatchedAlias + " " + formatAuthorizedKey(k1),
		hashed + " " + formatAuthorizedKey(k1),
		"@revoked " + aliasA + " " + formatAuthorizedKey(k2),
		"@cert-authority *.example " + formatAuthorizedKey(k3),
		formatMetaLine(newA, oldTS, scopeA),
		formatMetaLine("mesh-host-ssh-peer-c", fixed, "hostSSH: peer-c"),
	} {
		if !strings.Contains(text, mustKeep) {
			t.Fatalf("missing expected line %q in:\n%s", mustKeep, text)
		}
	}
	if strings.Contains(text, "# airtty-meta "+aliasA) {
		t.Fatalf("stale meta for replaced alias was not removed:\n%s", text)
	}

	// Strictly idempotent second run.
	n, err := s.MigrateLegacySSHMonAliases(targets)
	if err != nil || n != 0 {
		t.Fatalf("second migration run: n=%d err=%v", n, err)
	}
	after2, _ := os.ReadFile(appPath)
	if string(after2) != text {
		t.Fatalf("second migration modified file")
	}
}

func TestTrustNameAllQ14Variants(t *testing.T) {
	hash12 := func(sc string) string {
		sum := sha256.Sum256([]byte(sc))
		return fmt.Sprintf("%x", sum[:6])
	}
	bastion := sshcore.JumpConfig{Host: "Bastion.Example.COM", Port: 22}
	inner := sshcore.JumpConfig{Host: "10.0.0.2", Port: 2222}

	tests := []struct {
		name      string
		target    Target
		wantHost  string
		wantPort  int
		wantScope string
	}{
		{"hostSSH", Target{PeerNodeID: "Node-A", PeerService: proto.PeerServiceHostSSH}, "mesh-host-ssh-node-a", 22, "hostSSH: node-a"},
		{"public direct", Target{Host: "192.0.2.10", Port: 22}, "192.0.2.10", 22, ""},
		{"public jump", Target{Host: "192.0.2.10", Port: 2222, JumpChain: []sshcore.JumpConfig{bastion}}, "192.0.2.10", 2222, ""},
		{"public subnet", Target{Host: "2001:db8::1", PeerNodeID: "p1", PeerService: proto.PeerServiceSubnet}, "2001:db8::1", 22, ""},
		{"dns jump", Target{Host: "db.internal", JumpChain: []sshcore.JumpConfig{bastion}}, "db.internal", 22, ""},
		{"private direct", Target{Host: "10.0.0.5", Port: 22}, "10.0.0.5", 22, ""},
		{"private single jump", Target{Host: "10.0.0.5", Port: 22, JumpChain: []sshcore.JumpConfig{bastion}}, "airtty-scope-" + hash12("jump: bastion.example.com:22") + "-10.0.0.5:22", 22, "jump: bastion.example.com:22"},
		{"private multi jump", Target{Host: "10.0.0.5", Port: 2222, JumpChain: []sshcore.JumpConfig{bastion, inner}}, "airtty-scope-" + hash12("jump: bastion.example.com:22 -> 10.0.0.2:2222") + "-10.0.0.5:2222", 2222, "jump: bastion.example.com:22 -> 10.0.0.2:2222"},
		{"private subnet", Target{Host: "172.16.1.5", PeerNodeID: "Peer-1", PeerService: proto.PeerServiceSubnet}, "airtty-scope-" + hash12("subnet: peer-1") + "-172.16.1.5:22", 22, "subnet: peer-1"},
		{"subnet + jump", Target{Host: "192.168.1.9", PeerNodeID: "Peer-1", PeerService: proto.PeerServiceSubnet, JumpChain: []sshcore.JumpConfig{bastion}}, "airtty-scope-" + hash12("subnet: peer-1 | jump: bastion.example.com:22") + "-192.168.1.9:22", 22, "subnet: peer-1 | jump: bastion.example.com:22"},
		{"link-local v4 jump", Target{Host: "169.254.1.2", JumpChain: []sshcore.JumpConfig{bastion}}, "airtty-scope-" + hash12("jump: bastion.example.com:22") + "-169.254.1.2:22", 22, "jump: bastion.example.com:22"},
		{"link-local v6 zone", Target{Host: "[fe80::1%en0]", JumpChain: []sshcore.JumpConfig{bastion}}, "airtty-scope-" + hash12("jump: bastion.example.com:22") + "-[fe80::1]:22", 22, "jump: bastion.example.com:22"},
		{"ipv6 ULA subnet", Target{Host: "FD00::5", PeerNodeID: "p1", PeerService: proto.PeerServiceSubnet}, "airtty-scope-" + hash12("subnet: p1") + "-[fd00::5]:22", 22, "subnet: p1"},
		{"loopback jump", Target{Host: "127.0.0.1", JumpChain: []sshcore.JumpConfig{bastion}}, "airtty-scope-" + hash12("jump: bastion.example.com:22") + "-127.0.0.1:22", 22, "jump: bastion.example.com:22"},
		{"hostSSH hop0 jump", Target{Host: "10.0.0.5", PeerNodeID: "Peer-X", PeerService: proto.PeerServiceHostSSH, JumpChain: []sshcore.JumpConfig{{Host: ""}}}, "airtty-scope-" + hash12("jump: mesh-host-ssh-peer-x") + "-10.0.0.5:22", 22, "jump: mesh-host-ssh-peer-x"},
	}
	for _, tc := range tests {
		h, p, sc := TrustName(tc.target)
		if h != tc.wantHost || p != tc.wantPort || sc != tc.wantScope {
			t.Errorf("%s: got (%q,%d,%q) want (%q,%d,%q)", tc.name, h, p, sc, tc.wantHost, tc.wantPort, tc.wantScope)
		}
	}

	chainTarget := Target{Host: "10.0.0.5", PeerNodeID: "Peer-X", PeerService: proto.PeerServiceHostSSH, JumpChain: []sshcore.JumpConfig{{Host: ""}, inner}}
	if h, p, _ := TrustNameForHop(chainTarget, -1); h != "" || p != 22 {
		t.Fatalf("out-of-range -1: (%q,%d)", h, p)
	}
	if h, _, sc := TrustNameForHop(chainTarget, 0); h != "mesh-host-ssh-peer-x" || sc != "hostSSH: peer-x" {
		t.Fatalf("hop 0: (%q,%q)", h, sc)
	}
	if h, p, sc := TrustNameForHop(chainTarget, 1); p != 2222 || sc != "jump: mesh-host-ssh-peer-x" || !strings.HasSuffix(h, "-10.0.0.2:2222") {
		t.Fatalf("hop 1: (%q,%d,%q)", h, p, sc)
	}

	req := sshcore.ConnectionRequest{Host: "10.0.0.5", Port: 22, Jump: &bastion}
	if _, _, sc := TrustNameForRequest(req); sc != "jump: bastion.example.com:22" {
		t.Fatalf("TrustNameForRequest scope=%q", sc)
	}
	if h, _, _ := TrustNameForRequestHop(req, 0); h != "Bastion.Example.COM" {
		t.Fatalf("TrustNameForRequestHop(0)=%q", h)
	}
}
