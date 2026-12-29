package connsvc

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestPreferencesPersistAcrossRestart(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, preferencesFile)
	hooks := Hooks{StateDir: dir, Caps: conn.PlatformCaps{BypassTUN: true}}
	first := newHTTPContractService(t, hooks)
	if prefs := first.Preferences(); prefs.BypassTUN || !prefs.BypassTUNSupported || prefs.MeshBypassTUN || prefs.StrictEgress || prefs.AllowPublicDNSFallback || len(prefs.PerHost) != 0 {
		t.Fatalf("default preferences = %+v", prefs)
	}
	put := requestHTTP(t, first, http.MethodPut, "preferences", []byte(`{"bypassTUN":true,"perHost":{"new":"off"},"meshBypassTUN":true,"strictEgress":true,"allowPublicDNSFallback":true}`))
	if put.Code != http.StatusOK {
		t.Fatalf("PUT preferences: %d %s", put.Code, put.Body)
	}
	first.Close()

	var disk map[string]json.RawMessage
	if exists, err := readPreferenceJSON(path, &disk); err != nil || !exists || string(disk["schemaVersion"]) != "2" || string(disk["bypassTUN"]) != "true" || string(disk["meshBypassTUN"]) != "true" || string(disk["strictEgress"]) != "true" || string(disk["allowPublicDNSFallback"]) != "true" || disk["perHost"] == nil {
		t.Fatalf("persisted preferences = %s (%v)", disk, err)
	}
	if info, err := os.Stat(path); err != nil || runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("persisted preferences permissions = %v (%v)", info, err)
	}
	second := newHTTPContractService(t, hooks)
	if prefs := second.Preferences(); !prefs.BypassTUN || !prefs.MeshBypassTUN || !prefs.StrictEgress || !prefs.AllowPublicDNSFallback || len(prefs.PerHost) != 1 || prefs.PerHost["new"] != proto.BypassOff {
		t.Fatalf("reloaded preferences: %+v", prefs)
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
	response := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{"bypassTUN":true,"perHost":{"host":"on"}}`))
	api := decodeHTTPContract[conn.APIError](t, response.Body.Bytes())
	if response.Code != http.StatusInternalServerError || api.Code != conn.ErrCodeInternal {
		t.Fatalf("failed write returned %d %+v", response.Code, api)
	}
	if prefs := s.Preferences(); prefs.BypassTUN || len(prefs.PerHost) != 0 || updates != 1 {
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
