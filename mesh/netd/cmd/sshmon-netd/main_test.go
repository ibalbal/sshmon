package main

import (
	"strings"
	"testing"
)

func TestResolveDarwinControlSocketPathBoundaries(t *testing.T) {
	// Fixed primary overhead for /Users/<user>/Library/Application Support/AirTTY/run/c.sock is 53 bytes.
	user46 := strings.Repeat("a", 46)
	got46 := resolveDarwinControlSocketPath("/Users/"+user46, 501)
	if len(got46) != 99 || !strings.HasSuffix(got46, "/Library/Application Support/AirTTY/run/c.sock") {
		t.Fatalf("46B username should stay on primary (99B), got %q (%dB)", got46, len(got46))
	}

	user47 := strings.Repeat("a", 47)
	got47 := resolveDarwinControlSocketPath("/Users/"+user47, 501)
	if !strings.HasSuffix(got47, "/Library/Caches/AirTTY/c.sock") || len(got47) != 83 {
		t.Fatalf("47B username (100B primary) should fall back to Caches (83B), got %q (%dB)", got47, len(got47))
	}

	// 50B ASCII username -> 103B primary (exact sun_path - 1) must trigger < 100 fallback.
	user50 := strings.Repeat("u", 50)
	got50 := resolveDarwinControlSocketPath("/Users/"+user50, 501)
	if !strings.HasSuffix(got50, "/Library/Caches/AirTTY/c.sock") || len(got50) != 86 {
		t.Fatalf("50B username (103B primary) should fall back to Caches (86B), got %q (%dB)", got50, len(got50))
	}

	// Fixed Caches overhead is 36 bytes: 63B -> 99B stays in Caches, 64B -> 100B falls back to /tmp/at-<uid>/c.sock.
	user63 := strings.Repeat("c", 63)
	got63 := resolveDarwinControlSocketPath("/Users/"+user63, 501)
	if !strings.HasSuffix(got63, "/Library/Caches/AirTTY/c.sock") || len(got63) != 99 {
		t.Fatalf("63B username should stay in Caches (99B), got %q (%dB)", got63, len(got63))
	}

	user64 := strings.Repeat("c", 64)
	got64 := resolveDarwinControlSocketPath("/Users/"+user64, 501)
	if got64 != "/tmp/at-501/c.sock" {
		t.Fatalf("64B username should fall back to /tmp/at-501/c.sock, got %q", got64)
	}

	// 16 CJK characters = 48 UTF-8 bytes -> 53 + 48 = 101B >= 100B -> Caches fallback.
	cjk16 := strings.Repeat("测", 16)
	gotCJK := resolveDarwinControlSocketPath("/Users/"+cjk16, 501)
	if !strings.HasSuffix(gotCJK, "/Library/Caches/AirTTY/c.sock") {
		t.Fatalf("16 CJK rune username (48 UTF-8B, 101B primary) should fall back to Caches, got %q (%dB)", gotCJK, len(gotCJK))
	}

	// Embedded NUL byte must be rejected and fall back to /tmp/at-<uid>/c.sock.
	if gotNul := resolveDarwinControlSocketPath("/Users/bad\x00user", 501); gotNul != "/tmp/at-501/c.sock" {
		t.Fatalf("NUL byte home dir must fall back to /tmp/at-501/c.sock, got %q", gotNul)
	}
}
