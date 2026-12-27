package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
)

func TestNetPreferencesDefaultsLegacyMigrationAndExplicitOptIn(t *testing.T) {
	t.Run("fresh_defaults_disabled", func(t *testing.T) {
		dir := t.TempDir()
		def := defaultNetPreferences()
		if def.EnablePortMap || def.EnablePublicSTUN || def.DirectOnly {
			t.Fatalf("defaultNetPreferences() = %+v, want all false", def)
		}
		loaded := loadNetPreferences(dir)
		if loaded.EnablePortMap || loaded.EnablePublicSTUN || loaded.DirectOnly {
			t.Fatalf("loadNetPreferences(empty dir) = %+v, want all false", loaded)
		}
		if _, err := os.Stat(filepath.Join(dir, netPrefsFile)); !os.IsNotExist(err) {
			t.Fatalf("loadNetPreferences on missing file should not create %s", netPrefsFile)
		}

		d, err := NewDaemon(t.Context(), Config{StateDir: dir})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = d.Close() })
		if got := d.GetNetPreferences(); got.EnablePortMap || got.EnablePublicSTUN {
			t.Fatalf("fresh daemon netPrefs = %+v, want portMap=false publicStun=false", got)
		}
		if d.portMapper.IsEnabled() || d.portMapper.StatusString() != "disabled" {
			t.Fatalf("fresh daemon portMapper enabled=%v status=%q, want disabled", d.portMapper.IsEnabled(), d.portMapper.StatusString())
		}
	})

	t.Run("legacy_unversioned_file_migrates_once_and_preserves_other_fields", func(t *testing.T) {
		dir := t.TempDir()
		legacy := []byte(`{"enablePortMap":true,"enablePublicStun":true,"directOnly":true,"publicStunServers":["stun.example.com:3478"],"bypassTun":false}`)
		prefsPath := filepath.Join(dir, netPrefsFile)
		if err := os.WriteFile(prefsPath, legacy, 0600); err != nil {
			t.Fatal(err)
		}

		prefs := loadNetPreferences(dir)
		if prefs.EnablePortMap || prefs.EnablePublicSTUN {
			t.Fatalf("legacy unversioned defaults must migrate to false, got %+v", prefs)
		}
		if !prefs.DirectOnly || !reflect.DeepEqual(prefs.PublicSTUNServers, []string{"stun.example.com:3478"}) {
			t.Fatalf("legacy migration must preserve directOnly and publicStunServers, got %+v", prefs)
		}

		raw, err := os.ReadFile(prefsPath)
		if err != nil {
			t.Fatal(err)
		}
		var disk map[string]json.RawMessage
		if err := json.Unmarshal(raw, &disk); err != nil {
			t.Fatalf("parse migrated net_prefs.json: %v", err)
		}
		if string(disk["schemaVersion"]) != "2" {
			t.Fatalf("expected schemaVersion=2 on migrated file, got %s", raw)
		}
		if disk["bypassTun"] != nil {
			t.Fatalf("expected legacy bypassTun stripped on migration, got %s", raw)
		}

		optIn := proto.NetPreferences{
			EnablePortMap:     true,
			EnablePublicSTUN:  true,
			DirectOnly:        false,
			PublicSTUNServers: []string{"stun.example.com:3478"},
		}
		if err := saveNetPreferences(dir, optIn); err != nil {
			t.Fatal(err)
		}
		reloaded := loadNetPreferences(dir)
		if !reflect.DeepEqual(reloaded, optIn) {
			t.Fatalf("explicit opt-in not preserved across reload: got %+v want %+v", reloaded, optIn)
		}
	})

	t.Run("legacy_migration_write_failure_fails_closed_and_retries_next_load", func(t *testing.T) {
		realDir := t.TempDir()
		legacy := []byte(`{"enablePortMap":true,"enablePublicStun":true,"directOnly":true}`)
		prefsPath := filepath.Join(realDir, netPrefsFile)
		if err := os.WriteFile(prefsPath, legacy, 0600); err != nil {
			t.Fatal(err)
		}
		// EnsureSecureDir rejects symlinked state directories while ReadFile follows them,
		// deterministically triggering a saveNetPreferences write failure without mutating the file.
		linkDir := filepath.Join(t.TempDir(), "state-link")
		if err := os.Symlink(realDir, linkDir); err != nil {
			t.Fatal(err)
		}

		got := loadNetPreferences(linkDir)
		if got.EnablePortMap || got.EnablePublicSTUN || !got.DirectOnly {
			t.Fatalf("write-failed migration = %+v, want portMap=false publicStun=false directOnly=true", got)
		}
		afterFailRaw, err := os.ReadFile(prefsPath)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(afterFailRaw, legacy) {
			t.Fatalf("original file should remain intact on failed migration write, got %s", afterFailRaw)
		}

		// Next load against the real writable state directory retries migration and persists schemaVersion 2.
		retried := loadNetPreferences(realDir)
		if retried.EnablePortMap || retried.EnablePublicSTUN || !retried.DirectOnly {
			t.Fatalf("retried migration = %+v, want portMap=false publicStun=false directOnly=true", retried)
		}
		migratedRaw, err := os.ReadFile(prefsPath)
		if err != nil {
			t.Fatal(err)
		}
		var disk map[string]json.RawMessage
		if err := json.Unmarshal(migratedRaw, &disk); err != nil || string(disk["schemaVersion"]) != "2" {
			t.Fatalf("expected retried migration to persist schemaVersion=2, got %s (%v)", migratedRaw, err)
		}
	})

	t.Run("unknown_future_schema_fails_closed_and_preserves_file", func(t *testing.T) {
		dir := t.TempDir()
		future := []byte(`{"schemaVersion":99,"enablePortMap":true,"enablePublicStun":true,"directOnly":true,"publicStunServers":["stun.future.example:3478"]}`)
		prefsPath := filepath.Join(dir, netPrefsFile)
		if err := os.WriteFile(prefsPath, future, 0600); err != nil {
			t.Fatal(err)
		}

		prefs := loadNetPreferences(dir)
		if prefs.EnablePortMap || prefs.EnablePublicSTUN {
			t.Fatalf("unknown future schemaVersion must fail closed for portMap/publicStun, got %+v", prefs)
		}
		if !prefs.DirectOnly || !reflect.DeepEqual(prefs.PublicSTUNServers, []string{"stun.future.example:3478"}) {
			t.Fatalf("unknown future schema should preserve safe fields, got %+v", prefs)
		}
		onDisk, err := os.ReadFile(prefsPath)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(onDisk, future) {
			t.Fatalf("unknown future schema file must remain unmodified on disk, got %s", onDisk)
		}
	})

	t.Run("versioned_missing_fields_default_false_and_corrupt_falls_back", func(t *testing.T) {
		dir := t.TempDir()
		prefsPath := filepath.Join(dir, netPrefsFile)
		if err := os.WriteFile(prefsPath, []byte(`{"schemaVersion":2,"directOnly":true}`), 0600); err != nil {
			t.Fatal(err)
		}
		prefs := loadNetPreferences(dir)
		if prefs.EnablePortMap || prefs.EnablePublicSTUN || !prefs.DirectOnly {
			t.Fatalf("schemaVersion=2 missing fields = %+v, want portMap=false publicStun=false directOnly=true", prefs)
		}

		if err := os.WriteFile(prefsPath, []byte(`{not-valid-json`), 0600); err != nil {
			t.Fatal(err)
		}
		corrupt := loadNetPreferences(dir)
		if corrupt.EnablePortMap || corrupt.EnablePublicSTUN || corrupt.DirectOnly {
			t.Fatalf("corrupt net_prefs.json fallback = %+v, want all false", corrupt)
		}
	})
}

func TestMeshNetPreferencesExcludeConnectionBypass(t *testing.T) {
	dir := t.TempDir()
	legacy := []byte(`{"enablePortMap":true,"enablePublicStun":false,"directOnly":true,"bypassTun":false}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), legacy, 0600); err != nil {
		t.Fatal(err)
	}
	prefs := loadNetPreferences(dir)
	if prefs.EnablePortMap || prefs.EnablePublicSTUN || !prefs.DirectOnly {
		t.Fatalf("unexpected migrated Mesh preferences: %+v", prefs)
	}
	d, err := NewDaemon(t.Context(), Config{StateDir: dir})
	if err != nil {
		t.Fatal(err)
	}
	// Keep port-mapping probes local so tests never contact a physical LAN router.
	d.portMapper.gatewayOverride = netip.MustParseAddr("192.0.2.1")
	d.portMapper.dialUDPFunc = func(netip.Addr, netip.Addr, int) (net.Conn, error) { return nil, errors.New("disabled in test") }
	d.portMapper.ssdpScanFunc = func(context.Context) ([]ssdpDiscovery, error) { return nil, nil }
	t.Cleanup(func() { _ = d.Close() })
	handler := d.ControlHandler()
	if prefs := d.Service.Preferences(); prefs.BypassTUN || prefs.MeshBypassTUN || prefs.StrictEgress || prefs.AllowPublicDNSFallback {
		t.Fatalf("old Mesh bypassTun field changed default connection preferences (want all false): %+v", prefs)
	}
	connControlJSON(t, handler, http.MethodPut, "preferences", conn.Preferences{BypassTUN: false}, http.StatusOK, nil)
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, controlTestRequest(http.MethodPut, "/v1/net-prefs", bytes.NewBufferString(`{"bypassTun":true,"enablePortMap":true,"enablePublicStun":true}`)))
	if res.Code != http.StatusOK || d.Service.Preferences().BypassTUN {
		t.Fatalf("Mesh route changed connection bypass: %d %s", res.Code, res.Body)
	}
	res = httptest.NewRecorder()
	handler.ServeHTTP(res, controlTestRequest(http.MethodGet, "/v1/net-prefs", nil))
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(res.Body.Bytes(), &keys); err != nil || keys["bypassTun"] != nil || keys["bypassTUN"] != nil || keys["schemaVersion"] != nil {
		t.Fatalf("Mesh route exposed connection bypass or internal schemaVersion: %s (%v)", res.Body, err)
	}
	reloaded := loadNetPreferences(dir)
	if !reloaded.EnablePortMap || !reloaded.EnablePublicSTUN || !reloaded.DirectOnly {
		t.Fatalf("explicit opt-in via /v1/net-prefs did not persist: %+v", reloaded)
	}
}

func TestMeshTransportSubscribesToInjectedConnectionPreferences(t *testing.T) {
	svc, err := connsvc.New(connsvc.Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)
	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), ConnService: svc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	if d.Service != svc {
		t.Fatal("daemon replaced the injected Service")
	}
	d.stateMu.Lock()
	d.session.ServerURL = "https://192.0.2.1"
	d.stateMu.Unlock()
	d.refreshMeshBypass()
	// Direct-SSH BypassTUN is decoupled from MeshBypassTUN: enabling BypassTUN alone must NOT enable Mesh socket bypass.
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{BypassTUN: true}, http.StatusOK, nil)
	if d.magicsock.BypassTUNEnabled() {
		t.Fatal("Direct-SSH BypassTUN unexpectedly enabled Mesh socket bypass")
	}
	for _, enabled := range []bool{false, true} {
		connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{MeshBypassTUN: enabled}, http.StatusOK, nil)
		if got := d.magicsock.BypassTUNEnabled(); got != enabled {
			t.Fatalf("Mesh socket bypass = %t, want %t", got, enabled)
		}
	}
	_ = d.Close()
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{}, http.StatusOK, nil)
	if !d.magicsock.BypassTUNEnabled() {
		t.Fatal("closed daemon is still subscribed")
	}
}

func connControlJSON(t *testing.T, handler http.Handler, method, path string, body any, status int, out any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatal(err)
		}
	}
	req := controlTestRequest(method, "/v1/conn/"+path, &buf)
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, req)
	if res.Code != status {
		t.Fatalf("%s %s = %d, want %d (%s)", method, path, res.Code, status, res.Body)
	}
	if out != nil {
		if err := json.Unmarshal(res.Body.Bytes(), out); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
	}
}
