//go:build unix

package mobile

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"runtime"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

func TestRuntimeKeepsConnectionServiceAcrossMeshLoginAndLogout(t *testing.T) {
	target, fingerprint := startRuntimeSSHFixture(t)
	afterTarget, afterFingerprint := startRuntimeSSHFixture(t)
	meshServer := newRuntimeMeshServer(t)
	rt := newTestRuntime(t)
	client := runtimeHTTPClient(t, rt)
	var prefs conn.Preferences
	runtimeJSON(t, client, http.MethodGet, "preferences", nil, http.StatusOK, &prefs)
	if prefs.BypassTUN || prefs.BypassTUNSupported != (runtime.GOOS == "darwin") || len(prefs.PerHost) != 0 || rt.engine.currentDaemon() != nil {
		t.Fatalf("initial preferences = %+v, daemon = %p", prefs, rt.engine.currentDaemon())
	}
	wantPrefs := conn.Preferences{PerHost: map[string]proto.BypassOverride{target.ServerID: proto.BypassOff}}
	runtimeJSON(t, client, http.MethodPut, "preferences", wantPrefs, http.StatusOK, &prefs)
	if rt.engine.currentDaemon() != nil {
		t.Fatal("PUT preferences started Mesh")
	}
	beforeLogin, err := rt.engine.EnsureDaemon()
	if err != nil {
		t.Fatal(err)
	}
	assertRuntimeSharedService(t, rt, beforeLogin)
	assertRuntimeHostPreferences(t, client, target.ServerID)

	events := runtimeEvents(t, client)
	ticket := runtimeExecTicket(t, client, target)
	stream := openRuntimeStream(t, client, conn.StreamKindExec, ticket.Ticket)
	prompt := runtimeEvent[runtimeHostPrompt](t, events, string(conn.SSEEventPrompt))
	if prompt.SessionID != ticket.SessionID || prompt.Fingerprint != fingerprint || prompt.PromptID == "" {
		t.Fatalf("SSH prompt before Mesh login = %+v", prompt)
	}

	login := sendRuntimeMeshCall(t, rt, meshCallEnvelope{
		Action: "login", ServerURL: meshServer.URL,
		Username: "mesh-fixture", Password: "test-password", DeviceName: "Test",
	})
	if !login.OK || !login.Bundle.Status.LoggedIn {
		t.Fatalf("Mesh login response = %+v", login)
	}
	assertRuntimeDaemonStopped(t, beforeLogin)
	afterLogin := rt.engine.currentDaemon()
	assertRuntimeSharedService(t, rt, afterLogin)
	if afterLogin == beforeLogin {
		t.Fatal("login reused the prelogin daemon")
	}
	assertRuntimeHostPreferences(t, client, target.ServerID)
	if reply := sendRuntimeMeshCall(t, rt, meshCallEnvelope{Action: "logout"}); !reply.OK {
		t.Fatalf("Mesh logout response = %+v", reply)
	}
	assertRuntimeDaemonStopped(t, afterLogin)
	if rt.engine.currentDaemon() != nil {
		t.Fatal("logout left the Mesh daemon running")
	}
	afterLogout, err := rt.engine.EnsureDaemon()
	if err != nil {
		t.Fatal(err)
	}
	if afterLogout == afterLogin || afterLogout == beforeLogin || afterLogout.BuildStatus().LoggedIn {
		t.Fatal("expected a fresh logged-out Mesh daemon")
	}
	assertRuntimeSharedService(t, rt, afterLogout)
	assertRuntimeHostPreferences(t, client, target.ServerID)

	// The service and preferences survive daemon replacement, but the
	// pre-login prompt belongs to the generation that login invalidated.
	cancelled := runtimeEvent[conn.PromptClosedEvent](t, events, string(conn.SSEEventPromptClosed))
	if cancelled.PromptID != prompt.PromptID || cancelled.SessionID != ticket.SessionID || cancelled.Reason != conn.PromptClosedCancelled {
		t.Fatalf("pre-login prompt was not cancelled: %+v", cancelled)
	}
	runtimeJSON(t, client, http.MethodPost, "prompts/"+url.PathEscape(prompt.PromptID), conn.PromptRespondRequest{Accepted: true, Remember: true}, http.StatusConflict, nil)
	stream.Close()

	// A new provider and business in the signed-out generation can still run.
	events = runtimeEvents(t, client)
	ticket = runtimeExecTicket(t, client, afterTarget)
	stream = openRuntimeStream(t, client, conn.StreamKindExec, ticket.Ticket)
	prompt = runtimeEvent[runtimeHostPrompt](t, events, string(conn.SSEEventPrompt))
	if prompt.SessionID != ticket.SessionID || prompt.Fingerprint != afterFingerprint || prompt.PromptID == cancelled.PromptID {
		t.Fatalf("SSH prompt after logout = %+v", prompt)
	}
	runtimeJSON(t, client, http.MethodPost, "prompts/"+url.PathEscape(prompt.PromptID),
		conn.PromptRespondRequest{Accepted: true, Remember: true}, http.StatusNoContent, nil)
	closed := runtimeEvent[conn.PromptClosedEvent](t, events, string(conn.SSEEventPromptClosed))
	if closed.PromptID != prompt.PromptID || closed.SessionID != ticket.SessionID || closed.Reason != conn.PromptClosedAnswered {
		t.Fatalf("new SSH prompt was not answered: %+v", closed)
	}
	answerRuntimeCredential(t, client, events)
	assertRuntimeExecFrames(t, stream)
}

func TestRuntimeMeshCallRejectsOldConnectionControl(t *testing.T) {
	rt := newTestRuntime(t)
	actions := []string{
		"generateSSHKey", "pollSSHPrompts", "respondSSHPrompt", "testSSH", "deploySSHKey",
		"measureSSHRTT", "disconnectSSH", "resetKnownHost", "listKnownHosts", "detachTerminal",
		"probeSSHCWD", "discoverSSHAgents", "syncPortForwards", "listPortForwards",
		"listHostKeys", "resetHostKey", "trustHostKey",
	}
	for _, action := range actions {
		reply := sendRuntimeMeshCall(t, rt, meshCallEnvelope{Action: action})
		if reply.OK || reply.Error == "" {
			t.Errorf("retired Mesh action %q returned %+v", action, reply)
		}
	}
	for _, path := range []string{
		"/v1/conn/", "/v1/conn/plan?ticket=fixture", "/v1/%63onn/events",
		"/v1/status/../conn/ticket", "/v1//conn/trust",
	} {
		reply := sendRuntimeMeshCall(t, rt, meshCallEnvelope{Action: "meshControl", Method: http.MethodGet, Path: path})
		if reply.OK || !strings.Contains(reply.Error, "SMConn_Connect") {
			t.Errorf("meshControl path %q returned %+v", path, reply)
		}
	}
	if rt.engine.currentDaemon() != nil {
		t.Fatal("rejecting old connection operations started the Mesh daemon")
	}
}

func assertRuntimeSharedService(t *testing.T, rt *Runtime, d *netd.Daemon) {
	t.Helper()
	if d == nil {
		t.Fatal("expected a running Mesh daemon")
	}
	s := rt.service
	if rt.engine.service != s || d.Service != s {
		t.Fatal("runtime, engine and daemon do not share a connection Service")
	}
}

func TestRuntimePersistsPreferencesWithoutStartingMesh(t *testing.T) {
	dir := t.TempDir()
	first, err := newRuntime(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(first.Close)
	var prefs conn.Preferences
	want := conn.Preferences{PerHost: map[string]proto.BypassOverride{"host": proto.BypassOn}}
	runtimeJSON(t, runtimeHTTPClient(t, first), http.MethodPut, "preferences", want, http.StatusOK, &prefs)
	if first.engine.currentDaemon() != nil {
		t.Fatal("PUT preferences started Mesh")
	}
	first.Close()

	second, err := newRuntime(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(second.Close)
	runtimeJSON(t, runtimeHTTPClient(t, second), http.MethodGet, "preferences", nil, http.StatusOK, &prefs)
	if prefs.BypassTUN || prefs.PerHost["host"] != proto.BypassOn || second.engine.currentDaemon() != nil {
		t.Fatalf("restarted preferences = %+v, daemon = %p", prefs, second.engine.currentDaemon())
	}
}

func assertRuntimeDaemonStopped(t *testing.T, d *netd.Daemon) {
	t.Helper()
	select {
	case <-d.ShutdownCh():
	default:
		t.Fatal("previous daemon remained active after account change")
	}
}

func assertRuntimeHostPreferences(t *testing.T, client *http.Client, serverID string) {
	t.Helper()
	var prefs conn.Preferences
	runtimeJSON(t, client, http.MethodGet, "preferences", nil, http.StatusOK, &prefs)
	if prefs.PerHost[serverID] != proto.BypassOff {
		t.Fatalf("missing persisted preference for %s: %+v", serverID, prefs)
	}
}

type runtimeMeshReply struct {
	OK     bool              `json:"ok"`
	Error  string            `json:"error"`
	Bundle AuthSessionBundle `json:"bundle"`
}

func sendRuntimeMeshCall(t *testing.T, rt *Runtime, req meshCallEnvelope) runtimeMeshReply {
	t.Helper()
	raw, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	out := rt.MeshCall(string(raw))
	return decodeRuntimeFrame[runtimeMeshReply](t, []byte(out))
}

func newRuntimeMeshServer(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/v1/auth/login", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(proto.AuthResponse{
			AccessToken: "fixture-access", RefreshToken: "fixture-refresh", ExpiresAt: time.Now().Add(time.Hour).Unix(),
			User: proto.UserInfo{ID: "fixture-user", Username: "mesh-fixture", Role: proto.RoleUser},
		})
	})
	mux.HandleFunc("POST /api/v1/auth/logout", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("GET /api/v1/nodes", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"nodes":[]}`))
	})
	mux.HandleFunc("POST /api/v1/nodes/register", func(w http.ResponseWriter, r *http.Request) {
		var req proto.RegisterNodeRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(proto.NodeInfo{ID: req.NodeID, OwnerUserID: "fixture-user", Name: req.Name})
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	return server
}
