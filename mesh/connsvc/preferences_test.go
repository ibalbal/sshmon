package connsvc

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestPreferencesMigrateOnce(t *testing.T) {
	dir := t.TempDir()
	netPath := filepath.Join(dir, legacyNetPreferencesFile)
	hostPath := filepath.Join(dir, legacyHostPreferencesFile)
	path := filepath.Join(dir, preferencesFile)
	writeLegacy := func(global string) {
		t.Helper()
		if err := os.WriteFile(netPath, []byte(`{"bypassTun":`+global+`,"directOnly":true,"other":[1,2]}`), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(hostPath, []byte(`{"perHost":{" legacy ":"on"," ":"off","inherit":"inherit","invalid":7}}`), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	assertClean := func() {
		t.Helper()
		var net map[string]json.RawMessage
		if _, err := readPreferenceJSON(netPath, &net); err != nil {
			t.Fatal(err)
		}
		if _, exists := net[legacyNetBypassKey]; exists || string(net["directOnly"]) != "true" {
			t.Fatalf("old net preferences = %v", net)
		}
		var other []int
		if err := json.Unmarshal(net["other"], &other); err != nil || len(other) != 2 || other[0] != 1 || other[1] != 2 {
			t.Fatalf("other legacy net key changed: %s (%v)", net["other"], err)
		}
		if _, err := os.Stat(hostPath); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("legacy host file still exists: %v", err)
		}
	}
	hooks := Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}}
	writeLegacy("false")
	first := newHTTPContractService(t, hooks)
	if prefs := first.Preferences(); prefs.BypassTUN || !prefs.BypassTUNSupported || len(prefs.PerHost) != 1 || prefs.PerHost["legacy"] != proto.BypassOn {
		t.Fatalf("migrated preferences = %+v", prefs)
	}
	assertClean()
	put := requestHTTP(t, first, http.MethodPut, "preferences", []byte(`{"bypassTUN":false,"perHost":{"new":"off"}}`))
	if put.Code != http.StatusOK {
		t.Fatalf("PUT preferences: %d %s", put.Code, put.Body)
	}
	first.Close()

	var disk map[string]json.RawMessage
	if _, err := readPreferenceJSON(path, &disk); err != nil || len(disk) != 2 || string(disk["bypassTUN"]) != "false" || disk["perHost"] == nil {
		t.Fatalf("persisted preferences = %s (%v)", disk, err)
	}
	if info, err := os.Stat(path); err != nil || runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("persisted preferences permissions = %v (%v)", info, err)
	}

	// Simulate startup after the new file was committed and legacy cleanup interrupted.
	writeLegacy("true")
	second := newHTTPContractService(t, hooks)
	if prefs := second.Preferences(); prefs.BypassTUN || len(prefs.PerHost) != 1 || prefs.PerHost["new"] != proto.BypassOff {
		t.Fatalf("restart re-imported legacy preferences: %+v", prefs)
	}
	assertClean()
}

func TestPreferencesKeepCanonicalWithMalformedLegacyNetFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, preferencesFile)
	if err := writeConnectionPreferences(path, conn.Preferences{
		PerHost: map[string]proto.BypassOverride{"host": proto.BypassOff},
	}); err != nil {
		t.Fatal(err)
	}
	legacyPath := filepath.Join(dir, legacyNetPreferencesFile)
	const malformed = `{"directOnly":`
	if err := os.WriteFile(legacyPath, []byte(malformed), 0o600); err != nil {
		t.Fatal(err)
	}
	s := newHTTPContractService(t, Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}})
	if prefs := s.Preferences(); prefs.BypassTUN || prefs.PerHost["host"] != proto.BypassOff {
		t.Fatalf("malformed legacy net file changed canonical preferences: %+v", prefs)
	}
	if raw, err := os.ReadFile(legacyPath); err != nil || string(raw) != malformed {
		t.Fatalf("malformed legacy net file overwritten: %q (%v)", raw, err)
	}
}

func TestPreferenceWriteFailureDoesNotPublish(t *testing.T) {
	s := newHTTPContractService(t, Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	path := filepath.Join(s.hooks.StateDir, preferencesFile)
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	updates := 0
	cancel := s.OnPreferencesChanged(func(conn.Preferences) { updates++ })
	defer cancel()
	response := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{"bypassTUN":false,"perHost":{"host":"on"}}`))
	api := decodeHTTPContract[conn.APIError](t, response.Body.Bytes())
	if response.Code != http.StatusInternalServerError || api.Code != conn.ErrCodeInternal {
		t.Fatalf("failed write returned %d %+v", response.Code, api)
	}
	if prefs := s.Preferences(); !prefs.BypassTUN || len(prefs.PerHost) != 0 || updates != 1 {
		t.Fatalf("failed write published %+v after %d notifications", prefs, updates)
	}
	if paths, _ := filepath.Glob(filepath.Join(filepath.Dir(path), ".conn-preferences-*")); len(paths) != 0 {
		t.Fatalf("failed write left staged files: %v", paths)
	}
}

func TestPreferencesInMemoryPublishOrderedSnapshots(t *testing.T) {
	s, err := New(Hooks{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	observed := make(chan proto.BypassOverride, 4)
	cancel := s.OnPreferencesChanged(func(prefs conn.Preferences) {
		observed <- prefs.PerHost["host"]
		prefs.PerHost["host"] = proto.BypassInherit
	})
	defer cancel()
	if initial := <-observed; initial != "" || s.Preferences().PerHost["host"] != "" {
		t.Fatalf("initial preferences or callback ownership differs: %q, %+v", initial, s.Preferences())
	}
	for _, override := range []proto.BypassOverride{proto.BypassOn, proto.BypassOff} {
		input := conn.Preferences{BypassTUNSupported: true, PerHost: map[string]proto.BypassOverride{"host": override}}
		result, err := s.prefs.update(context.Background(), input)
		if err != nil {
			t.Fatal(err)
		}
		result.PerHost["host"] = proto.BypassInherit
		input.PerHost["host"] = proto.BypassInherit
		if got := s.Preferences(); got.PerHost["host"] != override || got.BypassTUNSupported {
			t.Fatalf("stored preferences = %+v", got)
		}
	}
	cancel()
	if _, err := s.prefs.update(context.Background(), conn.Preferences{}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []proto.BypassOverride{proto.BypassOn, proto.BypassOff} {
		select {
		case got := <-observed:
			if got != want {
				t.Fatalf("observed %q, want %q", got, want)
			}
		case <-time.After(time.Second):
			t.Fatalf("missing update %q", want)
		}
	}
	if len(observed) != 0 || s.prefs.path != "" {
		t.Fatal("cancelled observer received a write or used disk")
	}
}
