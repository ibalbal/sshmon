package proto

import (
	"crypto/ed25519"
	"crypto/rand"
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
