package conn

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestRemoveTrustEntryPreservesOtherKeysAndAliases(t *testing.T) {
	path := filepath.Join(t.TempDir(), "known_hosts")
	store, err := NewFileTrustStore(path, WithUserKnownHostsPath(""))
	if err != nil {
		t.Fatal(err)
	}
	key, _ := genEd25519Key(t)
	keyText := formatAuthorizedKey(key)
	otherKey := formatAuthorizedKey(genECDSAKey(t))
	const host = "orphan.example"
	const alias = "other.example"
	metadata := "# airtty-meta orphan.example 2026-12-08T00:00:00Z jump: example"
	shared := host + "," + alias + " " + keyText + " # both hosts"
	other := host + " " + otherKey
	hashed := makeHashedToken(host) + " " + keyText
	ca := "@cert-authority *.example " + keyText
	raw := strings.Join([]string{metadata, shared, other, hashed, ca, host + " " + keyText}, "\n") + "\n"
	if err := os.WriteFile(path, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	entries, err := store.List()
	if err != nil || len(entries) != 4 {
		t.Fatalf("expected four distinct pins, got %+v, %v", entries, err)
	}
	index := slices.IndexFunc(entries, func(entry TrustEntry) bool { return entry.Host == host && entry.PublicKey == keyText })
	if index < 0 {
		t.Fatalf("missing orphan pin in %+v", entries)
	}
	if _, err := store.Remove(entries[index].ID); err != nil {
		t.Fatal(err)
	}
	contents, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	want := strings.Join([]string{metadata, alias + " " + keyText + " # both hosts", other, hashed, ca}, "\n") + "\n"
	if string(contents) != want {
		t.Fatalf("known_hosts after removal:\n%s\nwant:\n%s", contents, want)
	}
	remaining, err := store.List()
	if err != nil || len(remaining) != 3 {
		t.Fatalf("expected three surviving pins, got %+v, %v", remaining, err)
	}
	for _, entry := range remaining {
		if !slices.ContainsFunc(entries, func(before TrustEntry) bool { return before.ID == entry.ID }) {
			t.Fatalf("surviving pin changed ID: %+v", entry)
		}
		if entry.Hashed {
			if _, err := store.Remove(entry.ID); !errors.Is(err, ErrTrustHashed) {
				t.Fatalf("remove hashed pin returned %v, want %v", err, ErrTrustHashed)
			}
		}
	}
}
