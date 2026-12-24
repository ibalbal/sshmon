package netd

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
)

func TestMeshNetPreferencesExcludeConnectionBypass(t *testing.T) {
	dir := t.TempDir()
	legacy := []byte(`{"enablePortMap":true,"enablePublicStun":false,"directOnly":true,"bypassTun":false}`)
	if err := os.WriteFile(filepath.Join(dir, netPrefsFile), legacy, 0600); err != nil {
		t.Fatal(err)
	}
	prefs := loadNetPreferences(dir)
	if !prefs.EnablePortMap || prefs.EnablePublicSTUN || !prefs.DirectOnly {
		t.Fatalf("unexpected Mesh preferences: %+v", prefs)
	}
	d, err := NewDaemon(t.Context(), Config{StateDir: dir})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	handler := d.ControlHandler()
	if prefs := d.Service.Preferences(); prefs.BypassTUN != prefs.BypassTUNSupported {
		t.Fatalf("old Mesh bypassTun field changed default connection preferences: %+v", prefs)
	}
	connControlJSON(t, handler, http.MethodPut, "preferences", conn.Preferences{BypassTUN: false}, http.StatusOK, nil)
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, controlTestRequest(http.MethodPut, "/v1/net-prefs", bytes.NewBufferString(`{"bypassTun":true,"enablePortMap":false}`)))
	if res.Code != http.StatusOK || d.Service.Preferences().BypassTUN {
		t.Fatalf("Mesh route changed connection bypass: %d %s", res.Code, res.Body)
	}
	res = httptest.NewRecorder()
	handler.ServeHTTP(res, controlTestRequest(http.MethodGet, "/v1/net-prefs", nil))
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(res.Body.Bytes(), &keys); err != nil || keys["bypassTun"] != nil || keys["bypassTUN"] != nil {
		t.Fatalf("Mesh route exposed connection bypass: %s (%v)", res.Body, err)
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
	for _, enabled := range []bool{false, true} {
		connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{BypassTUN: enabled}, http.StatusOK, nil)
		if got := d.magicsock.bypassTUN.Load(); got != enabled {
			t.Fatalf("Mesh socket bypass = %t, want %t", got, enabled)
		}
	}
	_ = d.Close()
	connControlJSON(t, svc.Handler(), http.MethodPut, "preferences", conn.Preferences{}, http.StatusOK, nil)
	if !d.magicsock.bypassTUN.Load() {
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
