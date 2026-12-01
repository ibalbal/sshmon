package proto

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestHashMachineID_DomainSeparationAndNormalization(t *testing.T) {
	raw := "  550E8400-E29B-41D4-A716-446655440000\x00\n "
	h1 := HashMachineID("Darwin", raw)
	h2 := HashMachineID("darwin", "550e8400-e29b-41d4-a716-446655440000")

	if h1 == "" || h1 != h2 {
		t.Fatalf("expected normalized deterministic hash, got h1=%q h2=%q", h1, h2)
	}
	wantSum := sha256.Sum256([]byte("sshmon-machine-v1:darwin:550e8400-e29b-41d4-a716-446655440000"))
	want := hex.EncodeToString(wantSum[:])
	if h1 != want {
		t.Fatalf("hash mismatch: got %q want %q", h1, want)
	}
	if !IsValidMachineIDHash(h1) {
		t.Fatalf("expected valid 64-char hex hash, got %q", h1)
	}
	if strings.Contains(strings.ToLower(h1), "550e8400") {
		t.Fatalf("raw hardware UUID leaked into machineId hash: %q", h1)
	}

	hIOS := HashMachineID("ios", "550e8400-e29b-41d4-a716-446655440000")
	hLinux := HashMachineID("linux", "550e8400-e29b-41d4-a716-446655440000")
	if hIOS == h1 || hLinux == h1 || hIOS == hLinux {
		t.Fatalf("expected distinct OS domain-separated hashes: darwin=%q ios=%q linux=%q", h1, hIOS, hLinux)
	}

	for _, bogus := range []string{
		"",
		"   ",
		"00000000-0000-0000-0000-000000000000",
		"FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
		"00000000000000000000000000000000",
		"unknown",
		"none",
		"default",
	} {
		if got := HashMachineID("darwin", bogus); got != "" {
			t.Fatalf("expected empty hash for placeholder %q, got %q", bogus, got)
		}
	}
	if got := HashMachineID("", "550e8400-e29b-41d4-a716-446655440000"); got != "" {
		t.Fatalf("expected empty hash for empty os, got %q", got)
	}
}

func TestNormalizeMachineIDHashAndDeterministicNodeID(t *testing.T) {
	if norm, err := NormalizeMachineIDHash("   "); err != nil || norm != "" {
		t.Fatalf("empty machineId should pass: norm=%q err=%v", norm, err)
	}
	if _, err := NormalizeMachineIDHash("550e8400-e29b-41d4-a716-446655440000"); err == nil {
		t.Fatalf("expected raw UUID to be rejected by NormalizeMachineIDHash")
	}

	h := HashMachineID("darwin", "MAC-HW-UUID-01")
	upperNorm, err := NormalizeMachineIDHash(strings.ToUpper(h))
	if err != nil || upperNorm != h {
		t.Fatalf("expected uppercase hex normalization, got norm=%q err=%v", upperNorm, err)
	}

	node1 := DeterministicNodeIDFromMachineID(h)
	node2 := DeterministicNodeIDFromMachineID(strings.ToUpper(h))
	if node1 == "" || node1 != node2 {
		t.Fatalf("expected deterministic nodeId, got %q vs %q", node1, node2)
	}
	parsed, err := uuid.Parse(node1)
	if err != nil {
		t.Fatalf("expected valid RFC-4122 UUID, got %q: %v", node1, err)
	}
	if parsed.Version() != 5 || parsed.Variant() != uuid.RFC4122 {
		t.Fatalf("expected UUIDv5 RFC4122, got version=%d variant=%v", parsed.Version(), parsed.Variant())
	}

	otherNode := DeterministicNodeIDFromMachineID(HashMachineID("darwin", "MAC-HW-UUID-02"))
	if otherNode == node1 {
		t.Fatalf("distinct machineIds produced identical nodeId %q", node1)
	}
	if got := DeterministicNodeIDFromMachineID("not-a-hash"); got != "" {
		t.Fatalf("expected empty nodeId for invalid hash, got %q", got)
	}
}
