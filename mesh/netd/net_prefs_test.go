package netd

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLoadNetPreferencesInheritsBypassTUNDefault(t *testing.T) {
	dir := t.TempDir()
	// Legacy JSON saved before bypassTun existed must default to true.
	legacy := []byte(`{"enablePortMap":true,"enablePublicStun":false,"directOnly":true}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), legacy, 0600); err != nil {
		t.Fatal(err)
	}
	got := loadNetPreferences(dir)
	if !got.BypassTUN || !got.EnablePortMap || got.EnablePublicSTUN || !got.DirectOnly {
		t.Fatalf("unexpected legacy NetPreferences load: %+v", got)
	}

	// Explicit bypassTun=false must be respected.
	explicitOff := []byte(`{"enablePortMap":true,"enablePublicStun":true,"directOnly":false,"bypassTun":false}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), explicitOff, 0600); err != nil {
		t.Fatal(err)
	}
	gotOff := loadNetPreferences(dir)
	if gotOff.BypassTUN {
		t.Fatalf("expected explicit bypassTun=false to be preserved, got %+v", gotOff)
	}
}
