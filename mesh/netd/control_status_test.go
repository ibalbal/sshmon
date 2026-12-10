package netd

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/ptyhost"
	"testing"
)

func TestControlStatusIncludesActivePTYCount(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	handler := d.ControlHandler()

	// 1. Nil ptyManager must safely report activePTYCount: 0.
	d.ptyManager = nil
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for nil ptyManager status, got %d: %s", rec.Code, rec.Body.String())
	}
	var raw map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &raw); err != nil {
		t.Fatalf("unmarshal status JSON: %v", err)
	}
	val, exists := raw["activePTYCount"]
	if !exists {
		t.Fatalf("expected activePTYCount key in /v1/status payload, got %s", rec.Body.String())
	}
	if got := int(val.(float64)); got != 0 {
		t.Fatalf("expected activePTYCount=0 for nil ptyManager, got %d", got)
	}

	// 2. Populated ptyManager must report exact active session count alongside DaemonStatus fields.
	mgr := ptyhost.NewHost()
	mgr.InjectForTest(ptyhost.InjectSpec{ID: "pty-1", Handle: testkit.NewFakePTYHandle(), RingCap: 1024})
	mgr.InjectForTest(ptyhost.InjectSpec{ID: "pty-2", Handle: testkit.NewFakePTYHandle(), RingCap: 1024})
	d.ptyManager = mgr
	t.Cleanup(mgr.CloseAll)

	rec2 := httptest.NewRecorder()
	req2 := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
	handler.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("expected 200 for populated ptyManager status, got %d: %s", rec2.Code, rec2.Body.String())
	}
	var decoded struct {
		Running        bool   `json:"running"`
		Version        string `json:"version"`
		SelfNodeID     string `json:"selfNodeId"`
		ActivePTYCount int    `json:"activePTYCount"`
	}
	if err := json.Unmarshal(rec2.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("unmarshal populated status JSON: %v", err)
	}
	if !decoded.Running || decoded.Version != DaemonVersion || decoded.SelfNodeID == "" {
		t.Fatalf("expected embedded DaemonStatus fields intact, got %+v", decoded)
	}
	if decoded.ActivePTYCount != 2 {
		t.Fatalf("expected activePTYCount=2, got %d", decoded.ActivePTYCount)
	}
}

func TestControlStatusRejectsNonGET(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "/v1/status", nil)
	d.ControlHandler().ServeHTTP(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for POST /v1/status, got %d", rec.Code)
	}
}

func TestControlHibernateAndWakeIncludeActivePTYCount(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	mgr := ptyhost.NewHost()
	mgr.InjectForTest(ptyhost.InjectSpec{ID: "pty-h1", Handle: testkit.NewFakePTYHandle(), RingCap: 1024})
	mgr.InjectForTest(ptyhost.InjectSpec{ID: "pty-h2", Handle: testkit.NewFakePTYHandle(), RingCap: 1024})
	mgr.InjectForTest(ptyhost.InjectSpec{ID: "pty-h3", Handle: testkit.NewFakePTYHandle(), RingCap: 1024})
	d.ptyManager = mgr
	t.Cleanup(mgr.CloseAll)

	handler := d.ControlHandler()
	for _, tc := range []struct {
		path           string
		wantHibernated bool
	}{
		{path: "/v1/hibernate", wantHibernated: true},
		{path: "/v1/wake", wantHibernated: false},
	} {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodPost, tc.path, nil)
		handler.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: expected 200, got %d: %s", tc.path, rec.Code, rec.Body.String())
		}
		var env struct {
			OK         bool `json:"ok"`
			Hibernated bool `json:"hibernated"`
			Status     struct {
				Running        bool `json:"running"`
				ActivePTYCount int  `json:"activePTYCount"`
			} `json:"status"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
			t.Fatalf("%s: unmarshal response: %v", tc.path, err)
		}
		if !env.OK || env.Hibernated != tc.wantHibernated || !env.Status.Running {
			t.Fatalf("%s: unexpected envelope %+v", tc.path, env)
		}
		if env.Status.ActivePTYCount != 3 {
			t.Fatalf("%s: expected status.activePTYCount=3, got %d (body=%s)", tc.path, env.Status.ActivePTYCount, rec.Body.String())
		}
	}
}
