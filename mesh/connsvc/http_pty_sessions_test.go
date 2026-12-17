package connsvc

import (
	"context"
	"io"
	"maps"
	"net/http"
	"strings"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestHTTPPTYSessionsLocalLifecycle(t *testing.T) {
	s, host, process := newHostedTestService(t)
	labels := map[string]string{"airtty.workspaceId": "label-A", " key ": " exact value "}
	ticket := conn.TicketRequest{
		Target: conn.ConnectionTarget{Local: true},
		Kind:   conn.StreamKindPTY,
		PTY:    &conn.PTYTicketOptions{Cols: 80, Rows: 24, Name: "local-shell", Term: "xterm", Labels: labels},
	}
	res := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, ticket))
	if res.Code != http.StatusOK {
		t.Fatalf("ticket: %d %s", res.Code, res.Body)
	}
	issued := decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
	stream := openTestStream(t, s, conn.StreamKindPTY, issued.Ticket)
	id := checkHostedPTYStart(t, stream, false)
	path := "pty-sessions/" + id
	list := func() conn.PTYSessionInfo {
		t.Helper()
		r := requestHTTP(t, s, http.MethodGet, "pty-sessions", nil)
		v := decodeHTTPContract[conn.PTYSessionList](t, r.Body.Bytes())
		if r.Code != http.StatusOK || len(v.Sessions) != 1 || v.Sessions[0].PTYSessionID != id {
			t.Fatalf("list: %d %s", r.Code, r.Body)
		}
		return v.Sessions[0]
	}
	live := list()
	if !live.NameIsDefault || live.Name != "local-shell" || !maps.Equal(live.Labels, labels) ||
		live.Opener.Kind != "thisDevice" || len(live.Attachments) != 1 || !live.Attachments[0].IsController {
		t.Fatalf("active session: %+v", live)
	}
	rename := func(name string) conn.PTYSessionInfo {
		t.Helper()
		r := requestHTTP(t, s, http.MethodPatch, path, marshalHTTPFixture(t, conn.PTYSessionRename{Name: name}))
		if r.Code != http.StatusOK {
			t.Fatalf("rename: %d %s", r.Code, r.Body)
		}
		return decodeHTTPContract[conn.PTYSessionInfo](t, r.Body.Bytes())
	}
	if v := rename("   " + strings.Repeat("主", 64) + " "); v.NameIsDefault || v.Name != strings.Repeat("主", 64) || list().Name != v.Name || !maps.Equal(v.Labels, labels) {
		t.Fatalf("renamed session: %+v", v)
	}
	for _, body := range []string{`{}`, `{"name":null}`, `{"name":" "}`, `{"Name":"x"}`, `{"name":"` + strings.Repeat("主", 65) + `"}`} {
		assertHTTPAPIError(t, requestHTTP(t, s, http.MethodPatch, path, []byte(body)), http.StatusBadRequest, conn.ErrCodeInvalidRequest)
	}
	if v := rename(""); !v.NameIsDefault || v.Name != "local-shell" {
		t.Fatalf("restored default: %+v", v)
	}

	process.Finish(21)
	readHostedFrame(t, stream, proto.PTYFrameExit)
	assertHostedEOF(t, stream)
	if v := list(); !v.Exited || v.ExitCode == nil || *v.ExitCode != 21 || len(v.Attachments) != 0 {
		t.Fatalf("exited session: %+v", v)
	}
	for _, pathWithBadQuery := range []string{path + "?peerNodeId=remote&peerNodeId=", path + "?peerNodeId=%20", path + "?peerId=other"} {
		assertHTTPAPIError(t, requestHTTP(t, s, http.MethodDelete, pathWithBadQuery, nil), http.StatusBadRequest, conn.ErrCodeInvalidRequest)
	}
	removed := requestHTTP(t, s, http.MethodDelete, path, nil)
	if removed.Code != http.StatusNoContent || removed.Body.Len() != 0 || host.Lookup(id) != nil {
		t.Fatalf("delete: %d %s", removed.Code, removed.Body)
	}
	missing := requestHTTP(t, s, http.MethodDelete, path, nil)
	assertHTTPResponse[conn.APIError](t, missing, http.StatusNotFound, readHTTPGolden(t, "p2/pty-sessions.delete.error"))
}

func TestHTTPPTYSessionsWithoutLocalHosting(t *testing.T) {
	s := newHTTPContractService(t, Hooks{BindPeerControl: scriptedPeerControl(t, func(_ context.Context, id string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
		if req.Kind != proto.StreamPeerPTYCtrl || id != "denied" {
			t.Fatalf("unexpected peer control: %q %+v", id, req)
		}
		return nil, proto.StreamOpenResponse{}, proto.PeerDenial{DenyReason: proto.DenyRevoked}
	})})
	r := requestHTTP(t, s, http.MethodGet, "pty-sessions", nil)
	if r.Code != http.StatusOK || strings.TrimSpace(r.Body.String()) != `{"sessions":[]}` {
		t.Fatalf("local list: %d %s", r.Code, r.Body)
	}
	for _, test := range []struct{ method, path, body string }{
		{"GET", "pty-sessions", ""},
		{"PATCH", "pty-sessions/id", `{"name":"x"}`},
		{"DELETE", "pty-sessions/id", ""},
	} {
		r := requestHTTP(t, s, test.method, test.path+"?peerNodeId=denied", []byte(test.body))
		api := assertHTTPAPIError(t, r, http.StatusForbidden, conn.ErrCodePolicyDenied)
		if api.Reason != proto.DenyRevoked {
			t.Fatalf("missing policy reason: %+v", api)
		}
	}
}
