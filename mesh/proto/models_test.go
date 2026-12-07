package proto

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net/netip"
	"strings"
	"testing"
	"time"
)

func TestGrantTicketSignAndVerify(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	payload := GrantTicketPayload{
		GrantID:          "grant-1",
		ShareCodeID:      "share-1",
		TargetNodeID:     "node-b",
		OwnerUserID:      "user-b",
		GranteeUserID:    "user-a",
		AllowedPubKeys:   []string{"pk1"},
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		SubnetPolicy:     SubnetPolicy{Mode: SubnetCustomList, AllowedRules: []string{"192.168.1.50:22"}},
		IssuedAt:         now.Unix(),
		ExpiresAt:        now.Add(time.Hour).Unix(),
	}
	ticket, err := SignGrantTicket(payload, priv)
	if err != nil {
		t.Fatal(err)
	}
	got, err := VerifyGrantTicket(ticket, pub, now)
	if err != nil {
		t.Fatal(err)
	}
	if got.GrantID != "grant-1" || !got.AllowHostMetrics || got.AllowHostPTY {
		t.Fatalf("unexpected decoded payload: %+v", got)
	}
	if _, err := VerifyGrantTicket(ticket, pub, now.Add(2*time.Hour)); err == nil {
		t.Fatal("expected expired ticket error")
	}
	if _, err := VerifyGrantTicket(ticket, pub, now.Add(time.Hour)); err == nil {
		t.Fatal("expected ticket at exact expiry timestamp to be rejected")
	}

	// Zero or negative ExpiresAt MUST be rejected (no eternal tickets allowed).
	for _, badExp := range []int64{0, -1, -3600} {
		badPayload := payload
		badPayload.ExpiresAt = badExp
		badTicket, serr := SignGrantTicket(badPayload, priv)
		if serr != nil {
			t.Fatalf("SignGrantTicket(exp=%d): %v", badExp, serr)
		}
		if _, verr := VerifyGrantTicket(badTicket, pub, now); verr == nil {
			t.Fatalf("expected VerifyGrantTicket to reject ExpiresAt=%d", badExp)
		}
		if !GrantTicketNeedsRefresh(badTicket, now, GrantTicketRefreshLeadTime) {
			t.Fatalf("expected GrantTicketNeedsRefresh=true for ExpiresAt=%d", badExp)
		}
	}

	// Proactive refresh trigger: fresh 12h ticket does not need refresh, <2h remaining does.
	freshPayload := payload
	freshPayload.ExpiresAt = now.Add(DefaultGrantTicketTTL).Unix()
	freshTicket, err := SignGrantTicket(freshPayload, priv)
	if err != nil {
		t.Fatal(err)
	}
	if GrantTicketNeedsRefresh(freshTicket, now, GrantTicketRefreshLeadTime) {
		t.Fatal("expected fresh 12h ticket not to require immediate refresh")
	}
	if !GrantTicketNeedsRefresh(freshTicket, now.Add(DefaultGrantTicketTTL-GrantTicketRefreshLeadTime), GrantTicketRefreshLeadTime) {
		t.Fatal("expected ticket inside refresh lead window to require refresh")
	}
	if GrantTicketNeedsRefresh("", now, GrantTicketRefreshLeadTime) {
		t.Fatal("empty ticket should not report needs refresh")
	}

	// RevocationExpiryUnix bounds retention by MaxGrantTicketTTL+skew and earlier grant expiry.
	revAt := time.Unix(1700000000, 0).UTC()
	noGrantExp := RevocationExpiryUnix(revAt, nil)
	wantDefault := revAt.Add(MaxGrantTicketTTL + GrantTicketRevocationSkew).Unix()
	if noGrantExp != wantDefault {
		t.Fatalf("expected RevocationExpiryUnix(nil)=%d, got %d", wantDefault, noGrantExp)
	}
	shortExp := revAt.Add(2 * time.Hour)
	if got := RevocationExpiryUnix(revAt, &shortExp); got != shortExp.Add(GrantTicketRevocationSkew).Unix() {
		t.Fatalf("expected shorter grant expiry to bound revocation horizon, got %d", got)
	}
	longExp := revAt.Add(30 * 24 * time.Hour)
	if got := RevocationExpiryUnix(revAt, &longExp); got != wantDefault {
		t.Fatalf("expected long grant expiry to be capped at MaxGrantTicketTTL+skew (%d), got %d", wantDefault, got)
	}
}

func TestSubnetPolicy(t *testing.T) {
	loopback := netip.MustParseAddr("127.0.0.1")
	lanHost := netip.MustParseAddr("192.168.1.50")
	otherHost := netip.MustParseAddr("10.0.0.8")

	autoPolicy := SubnetPolicy{Mode: SubnetLANAuto}
	if err := autoPolicy.AllowsAddrPort(loopback, 22, []string{"127.0.0.0/8", "192.168.1.0/24"}); err == nil {
		t.Fatal("loopback must always be forbidden")
	}
	if err := autoPolicy.AllowsAddrPort(lanHost, 22, []string{"192.168.1.0/24"}); err != nil {
		t.Fatalf("expected lanHost allowed: %v", err)
	}
	if err := autoPolicy.AllowsAddrPort(otherHost, 22, []string{"192.168.1.0/24"}); err == nil {
		t.Fatal("expected otherHost rejected")
	}

	custom := SubnetPolicy{
		Mode:         SubnetCustomList,
		AllowedRules: []string{"192.168.1.50:22", "10.0.0.0/24:80,443"},
	}
	if err := custom.AllowsAddrPort(lanHost, 22, nil); err != nil {
		t.Fatalf("expected 192.168.1.50:22 allowed: %v", err)
	}
	if err := custom.AllowsAddrPort(lanHost, 3306, nil); err == nil {
		t.Fatal("expected port 3306 blocked")
	}
	if err := custom.AllowsAddrPort(otherHost, 443, nil); err != nil {
		t.Fatalf("expected 10.0.0.8:443 allowed: %v", err)
	}
}

func TestEpochMillisAndSignalMetricsCompact(t *testing.T) {
	rawFloatJSON := `{"hostID":"11111111-2222-3333-4444-555555555555","name":"mac-ssh","status":"connected","sampledAt":1731945598123.6,"cpuPercent":23.4}`
	var hs ScalarHostSnapshot
	if err := json.Unmarshal([]byte(rawFloatJSON), &hs); err != nil {
		t.Fatalf("unmarshal float sampledAt failed: %v", err)
	}
	if hs.SampledAt == nil || hs.SampledAt.Int64() != 1731945598124 {
		t.Fatalf("expected rounded int64 ms 1731945598124, got %v", hs.SampledAt)
	}
	outBytes, err := json.Marshal(hs)
	if err != nil {
		t.Fatal(err)
	}
	var rawMap map[string]any
	if err := json.Unmarshal(outBytes, &rawMap); err != nil {
		t.Fatal(err)
	}
	if _, ok := rawMap["hostID"]; !ok {
		t.Fatalf("expected exact key 'hostID' in JSON: %s", string(outBytes))
	}

	cpu := 23.4
	mem := 61.2
	disk := 48.2
	rx := 2400000.0
	tx := 186000.0
	temp := 52.0
	env := SignalEnvelope{
		Type: "metrics",
		Metrics: &NodeMetricsPayload{
			CPUPercent:            &cpu,
			MemoryPercent:         &mem,
			DiskPercent:           &disk,
			ReceiveBytesPerSecond: &rx,
			SendBytesPerSecond:    &tx,
			TemperatureCelsius:    &temp,
		},
	}
	encoded, err := json.Marshal(env)
	if err != nil {
		t.Fatal(err)
	}
	if len(encoded) > 130 {
		t.Fatalf("expected compact ~100 byte metrics envelope, got %d bytes: %s", len(encoded), string(encoded))
	}
}

func TestHostSSHPolicySigningBackwardCompatAndAntiTamper(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	nowUnix := now.Unix()

	// 1. Backward compatibility: AllowHostSSH=false with port 0 or 22 yields byte-identical v1 sign bytes without "hs"/"hsp".
	legacyPol := NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		ActAsConnector:   false,
		SubnetPolicy:     SubnetPolicy{Mode: SubnetNone},
	}
	bZero, err := buildSelfPolicySignBytes("node-1", legacyPol, nowUnix)
	if err != nil {
		t.Fatalf("buildSelfPolicySignBytes legacy: %v", err)
	}
	withPort22 := legacyPol
	withPort22.HostSSHPort = 22
	b22, err := buildSelfPolicySignBytes("node-1", withPort22, nowUnix)
	if err != nil {
		t.Fatalf("buildSelfPolicySignBytes port 22: %v", err)
	}
	if string(bZero) != string(b22) {
		t.Fatalf("expected identical sign bytes for disabled port 0 and 22:\n  0:  %s\n  22: %s", bZero, b22)
	}
	if json.Valid(bZero[len("sshmon-self-policy-v1:"):]) {
		var m map[string]any
		_ = json.Unmarshal(bZero[len("sshmon-self-policy-v1:"):], &m)
		if _, hasHS := m["hs"]; hasHS {
			t.Fatalf("expected legacy v1 canonical payload to omit hs: %s", bZero)
		}
		if _, hasHSP := m["hsp"]; hasHSP {
			t.Fatalf("expected legacy v1 canonical payload to omit hsp: %s", bZero)
		}
	}

	// Legacy signature cannot be replayed to escalate AllowHostSSH=true!
	signedLegacy, err := SignNodeSelfPolicy("node-1", legacyPol, nowUnix, priv)
	if err != nil {
		t.Fatal(err)
	}
	if err := VerifyNodeSelfPolicy("node-1", signedLegacy, pub, now); err != nil {
		t.Fatalf("expected legacy signature to verify: %v", err)
	}
	tamperedEnable := signedLegacy
	tamperedEnable.AllowHostSSH = true
	if err := VerifyNodeSelfPolicy("node-1", tamperedEnable, pub, now); err == nil {
		t.Fatal("SECURITY FAILURE: legacy signature verified after tampering AllowHostSSH=true")
	}

	// 2. Signed AllowHostSSH=true binds effective port (0 and 22 canonicalize to 22; changing to 2222 or 6379 fails!).
	enabledPol, err := SignNodeSelfPolicy("node-1", NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      0,
		SubnetPolicy:     SubnetPolicy{Mode: SubnetNone},
	}, nowUnix, priv)
	if err != nil {
		t.Fatal(err)
	}
	enabledAs22 := enabledPol
	enabledAs22.HostSSHPort = 22
	if err := VerifyNodeSelfPolicy("node-1", enabledAs22, pub, now); err != nil {
		t.Fatalf("expected port 0 and 22 to verify identically when enabled: %v", err)
	}
	tamperedPort := enabledPol
	tamperedPort.HostSSHPort = 6379
	if err := VerifyNodeSelfPolicy("node-1", tamperedPort, pub, now); err == nil {
		t.Fatal("SECURITY FAILURE: signature verified after tampering HostSSHPort to 6379")
	}

	// 3. Disabled policy with custom port binds custom port against tampering.
	disabledCustom, err := SignNodeSelfPolicy("node-1", NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     false,
		HostSSHPort:      2222,
		SubnetPolicy:     SubnetPolicy{Mode: SubnetNone},
	}, nowUnix, priv)
	if err != nil {
		t.Fatal(err)
	}
	if err := VerifyNodeSelfPolicy("node-1", disabledCustom, pub, now); err != nil {
		t.Fatalf("expected disabled custom port policy to verify: %v", err)
	}
	disabledCustomTampered := disabledCustom
	disabledCustomTampered.HostSSHPort = 6379
	if err := VerifyNodeSelfPolicy("node-1", disabledCustomTampered, pub, now); err == nil {
		t.Fatal("SECURITY FAILURE: disabled custom port signature verified after tampering to 6379")
	}

	// 4. Out-of-range HostSSHPort rejected by signing and validation.
	for _, badPort := range []int{-1, 65536, 99999} {
		if _, err := ValidateHostSSHPort(badPort); err == nil {
			t.Fatalf("expected ValidateHostSSHPort(%d) to fail", badPort)
		}
		badPol := NodeSelfPolicy{AllowHostSSH: true, HostSSHPort: badPort}
		if _, err := SignNodeSelfPolicy("node-1", badPol, nowUnix, priv); err == nil {
			t.Fatalf("expected SignNodeSelfPolicy with port %d to fail", badPort)
		}
	}

	// 5. Escalation predicate matrix.
	if HostSSHPolicyEscalates(false, 22, false, 0) {
		t.Fatal("disabled(22)->disabled(0) must not escalate")
	}
	if !HostSSHPolicyEscalates(false, 22, true, 22) {
		t.Fatal("disabled->enabled must escalate")
	}
	if !HostSSHPolicyEscalates(true, 22, true, 2222) {
		t.Fatal("enabled port change must escalate")
	}
	if !HostSSHPolicyEscalates(true, 2222, true, 0) {
		t.Fatal("enabled port change 2222->0(22) must escalate")
	}
	if HostSSHPolicyEscalates(true, 2222, false, 0) {
		t.Fatal("emergency kill-switch true(2222)->false(0) must NOT escalate")
	}
	if HostSSHPolicyEscalates(true, 2222, false, 2222) {
		t.Fatal("emergency kill-switch true(2222)->false(2222) must NOT escalate")
	}
	if !HostSSHPolicyEscalates(true, 2222, false, 6379) {
		t.Fatal("port poisoning while disabling true(2222)->false(6379) MUST escalate")
	}
	if !HostSSHPolicyEscalates(false, 22, false, 6379) {
		t.Fatal("port poisoning while disabled false(22)->false(6379) MUST escalate")
	}

	// 6. SanitizeHostSSHUser strict validation.
	for _, good := range []string{"alice", "bob_1.2-mac", "_service", "User01"} {
		if got := SanitizeHostSSHUser(good); got != good {
			t.Fatalf("expected %q to be valid hostSSHUser, got %q", good, got)
		}
	}
	for _, bad := range []string{"", "-evil", "alice bob", "alice\nbob", "root:0", "a/b", "a@b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"} {
		if got := SanitizeHostSSHUser(bad); got != "" {
			t.Fatalf("expected %q to be rejected by SanitizeHostSSHUser, got %q", bad, got)
		}
	}

	// 7. GrantTicketPayload AllowHostSSH + HostSSHPort round-trip.
	ticket, err := SignGrantTicket(GrantTicketPayload{
		GrantID:      "g-hostssh",
		TargetNodeID: "node-mac",
		AllowHostSSH: true,
		HostSSHPort:  2222,
		IssuedAt:     nowUnix,
		ExpiresAt:    now.Add(time.Hour).Unix(),
	}, priv)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := VerifyGrantTicket(ticket, pub, now)
	if err != nil || !decoded.AllowHostSSH || decoded.HostSSHPort != 2222 {
		t.Fatalf("unexpected decoded HOST_SSH grant ticket: %+v err=%v", decoded, err)
	}

	// 8. IsForbiddenTarget must remain strictly enforced for loopback and link-local addresses.
	for _, forbidden := range []string{"127.0.0.1", "::1", "::ffff:127.0.0.1", "0.0.0.0", "169.254.169.254"} {
		if !IsForbiddenTarget(netip.MustParseAddr(forbidden)) {
			t.Fatalf("SECURITY FAILURE: IsForbiddenTarget must reject %s", forbidden)
		}
	}
}

func TestLocalForwardPolicySigningAndDualACL(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	nowUnix := now.Unix()

	// Unordered duplicate ports canonicalize identically and bind cryptographically.
	polA, err := SignNodeSelfPolicy("node-dev", NodeSelfPolicy{
		AllowHostMetrics:   true,
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{5173, 3000, 5173},
		SubnetPolicy:       SubnetPolicy{Mode: SubnetNone},
	}, nowUnix, priv)
	if err != nil {
		t.Fatalf("SignNodeSelfPolicy: %v", err)
	}
	polSorted := polA
	polSorted.LocalForwardPorts = []int{3000, 5173}
	if err := VerifyNodeSelfPolicy("node-dev", polSorted, pub, now); err != nil {
		t.Fatalf("expected canonicalized ports to verify: %v", err)
	}

	// Tampering by adding an unapproved port (e.g. Redis 6379) MUST fail verification.
	tampered := polSorted
	tampered.LocalForwardPorts = []int{3000, 5173, 6379}
	if err := VerifyNodeSelfPolicy("node-dev", tampered, pub, now); err == nil {
		t.Fatal("SECURITY FAILURE: signature verified after injecting port 6379 into LocalForwardPorts")
	}

	// Escalation matrix: emergency kill-switch never escalates; adding ports or enabling always escalates.
	if !LocalForwardPolicyEscalates(false, []int{3000}, true, []int{3000}) {
		t.Fatal("enabling AllowLocalForwards must escalate")
	}
	if !LocalForwardPolicyEscalates(true, []int{3000}, true, []int{3000, 5173}) {
		t.Fatal("adding port 5173 must escalate")
	}
	if LocalForwardPolicyEscalates(true, []int{3000, 5173}, false, nil) {
		t.Fatal("unsigned kill-switch true->false(nil) must NOT escalate")
	}
	if LocalForwardPolicyEscalates(true, []int{3000, 5173}, false, []int{3000, 5173}) {
		t.Fatal("unsigned kill-switch true->false(same ports) must NOT escalate")
	}
	if !LocalForwardPolicyEscalates(true, []int{3000}, false, []int{6379}) {
		t.Fatal("port poisoning while disabling MUST escalate")
	}

	// Dual-ACL check on STREAM_LOCAL_PORT (isolated from SUBNET_TCP's IsForbiddenTarget).
	if err := CheckLocalForwardPortAllowed(polSorted, nil, 5173); err != nil {
		t.Fatalf("expected port 5173 allowed: %v", err)
	}
	if err := CheckLocalForwardPortAllowed(polSorted, nil, 6379); err == nil {
		t.Fatal("expected unallowlisted port 6379 rejected")
	}
	grantTicket := &GrantTicketPayload{
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{3000},
	}
	if err := CheckLocalForwardPortAllowed(polSorted, grantTicket, 3000); err != nil {
		t.Fatalf("expected Dual-ACL port 3000 allowed: %v", err)
	}
	if err := CheckLocalForwardPortAllowed(polSorted, grantTicket, 5173); err == nil {
		t.Fatal("expected port 5173 blocked by narrower GrantTicket allowlist")
	}
}

func TestNodeSelfPolicyAllowReadOnlyTriageAgentDefaultAndSignature(t *testing.T) {
	var def NodeSelfPolicy
	if def.AllowReadOnlyTriageAgent {
		t.Fatal("AllowReadOnlyTriageAgent must default to false")
	}
	rawDef, err := json.Marshal(def)
	if err != nil {
		t.Fatalf("marshal default NodeSelfPolicy: %v", err)
	}
	if strings.Contains(string(rawDef), "allowReadOnlyTriageAgent") {
		t.Fatalf("expected allowReadOnlyTriageAgent omitted when false, got %s", string(rawDef))
	}

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	now := time.Now().UTC()
	signedFalse, err := SignNodeSelfPolicy("node-triage", NodeSelfPolicy{
		AllowHostMetrics: true,
		SubnetPolicy:     SubnetPolicy{Mode: SubnetNone},
	}, now.Unix(), priv)
	if err != nil {
		t.Fatalf("sign default policy: %v", err)
	}
	tampered := signedFalse
	tampered.AllowReadOnlyTriageAgent = true
	if err := VerifyNodeSelfPolicy("node-triage", tampered, pub, now); err == nil {
		t.Fatal("SECURITY FAILURE: signature verified after flipping AllowReadOnlyTriageAgent to true")
	}

	signedTrue, err := SignNodeSelfPolicy("node-triage", NodeSelfPolicy{
		AllowHostMetrics:         true,
		AllowReadOnlyTriageAgent: true,
		SubnetPolicy:             SubnetPolicy{Mode: SubnetNone},
	}, now.Unix(), priv)
	if err != nil {
		t.Fatalf("sign triage-enabled policy: %v", err)
	}
	if err := VerifyNodeSelfPolicy("node-triage", signedTrue, pub, now); err != nil {
		t.Fatalf("expected triage-enabled policy signature valid: %v", err)
	}
	rawTrue, err := json.Marshal(signedTrue)
	if err != nil {
		t.Fatalf("marshal triage-enabled policy: %v", err)
	}
	if !strings.Contains(string(rawTrue), `"allowReadOnlyTriageAgent":true`) {
		t.Fatalf("expected allowReadOnlyTriageAgent:true in JSON, got %s", string(rawTrue))
	}
}
