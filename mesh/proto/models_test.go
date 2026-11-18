package proto

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net/netip"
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
