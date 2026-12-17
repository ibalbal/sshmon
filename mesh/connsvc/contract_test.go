package connsvc

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func readHTTPGolden(t *testing.T, stem string) []byte {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "conn", "testdata", "contract", stem+".json"))
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func decodeHTTPContract[T any](t *testing.T, raw []byte) T {
	t.Helper()
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	var value T
	if err := d.Decode(&value); err != nil {
		t.Fatalf("strict decode into %T: %v", value, err)
	}
	if err := d.Decode(new(any)); err != io.EOF {
		t.Fatalf("trailing JSON: %v", err)
	}
	return value
}

func httpGolden[T any](t *testing.T, stem string) T {
	t.Helper()
	return decodeHTTPContract[T](t, readHTTPGolden(t, stem))
}

func marshalHTTPFixture(t *testing.T, v any) []byte {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return data
}
func requestHTTP(t *testing.T, s *Service, method, path string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	if bytes.Equal(bytes.TrimSpace(body), []byte("null")) {
		body = nil // A null fixture represents no HTTP body.
	}
	header := make(http.Header)
	header.Set("AirTTY-Instance", "primary")
	if method == http.MethodPost && (path == "ticket" || path == "test" || path == "deploy-key" || path == "forwards/sync") {
		body = testWithRevisions(t, body)
	}
	return requestHTTPWithHeader(t, s, method, path, body, header)
}

// requestHTTPWithHeader sends exactly the given headers.
func requestHTTPWithHeader(t *testing.T, s *Service, method, path string, body []byte, header http.Header) *httptest.ResponseRecorder {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	req := httptest.NewRequestWithContext(ctx, method, "/v1/conn/"+path, bytes.NewReader(body))
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	if len(body) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range header {
		req.Header[k] = append([]string(nil), v...)
	}
	res := httptest.NewRecorder()
	s.Handler().ServeHTTP(res, req)
	return res
}

func requestHTTPGolden(t *testing.T, s *Service, method, path, stem string) *httptest.ResponseRecorder {
	t.Helper()
	return requestHTTP(t, s, method, path, readHTTPGolden(t, stem+".request"))
}

func assertHTTPGolden[T any](t *testing.T, res *httptest.ResponseRecorder, status int, stem string) T {
	t.Helper()
	return assertHTTPResponse[T](t, res, status, readHTTPGolden(t, stem+".response"))
}

func assertHTTPResponse[T any](t *testing.T, res *httptest.ResponseRecorder, status int, golden []byte) T {
	t.Helper()
	var out T
	if res.Code != status {
		t.Fatalf("HTTP status = %d, want %d. Body: %s", res.Code, status, res.Body)
	}
	if status == http.StatusNoContent {
		if res.Body.Len() != 0 || !bytes.Equal(bytes.TrimSpace(golden), []byte("null")) {
			t.Fatalf("204 response must have no body, got %q", res.Body.String())
		}
		return out
	}
	if !strings.HasPrefix(res.Header().Get("Content-Type"), "application/json") {
		t.Fatalf("unexpected Content-Type: %q", res.Header().Get("Content-Type"))
	}
	out = decodeHTTPContract[T](t, res.Body.Bytes())
	got := decodeHTTPContract[any](t, res.Body.Bytes())
	want := decodeHTTPContract[any](t, golden)
	if !matchesHTTPShape(got, want) {
		t.Fatalf("response field set differs from golden\nresponse: %s\ngolden: %s", res.Body, golden)
	}
	return out
}

// Compare field names recursively; fixture values and the number of repeated
// entries can vary. Every element must match one of the shapes in its fixture.
func matchesHTTPShape(actual, fixture any) bool {
	switch want := fixture.(type) {
	case map[string]any:
		got, ok := actual.(map[string]any)
		if !ok || len(got) != len(want) {
			return false
		}
		for key, field := range want {
			if v, exists := got[key]; !exists || !matchesHTTPShape(v, field) {
				return false
			}
		}
		return true
	case []any:
		got, ok := actual.([]any)
		if !ok {
			return false
		}
		for _, v := range got {
			matched := false
			for _, candidate := range want {
				if matchesHTTPShape(v, candidate) {
					matched = true
					break
				}
			}
			if !matched {
				return false
			}
		}
		return true
	default:
		return reflect.TypeOf(actual) == reflect.TypeOf(fixture)
	}
}

type httpFixtureResolver struct{}

func (httpFixtureResolver) Resolve(context.Context, string, string) (conn.SSHConfigResult, error) {
	return conn.SSHConfigResult{}, nil
}

func declareTestInstance(t *testing.T, s *Service, instance string) {
	t.Helper()
	h := make(http.Header)
	h.Set(proto.ControlClientHeader, "app")
	h.Set(proto.ControlInstanceHeader, instance)
	if res := requestHTTPWithHeader(t, s, http.MethodGet, "hello", nil, h); res.Code != http.StatusOK {
		t.Fatalf("hello %q: %d %s", instance, res.Code, res.Body)
	}
}

func newHTTPContractService(t *testing.T, hooks Hooks) *Service {
	t.Helper()
	if hooks.StateDir == "" {
		hooks.StateDir = t.TempDir()
	}
	s, err := New(hooks)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	declareTestInstance(t, s, "primary")
	return s
}

func TestHTTPLocalTargetWithoutPTYHost(t *testing.T) {
	s := newHTTPContractService(t, Hooks{SelfNodeID: func() string { return "self" }})
	for _, target := range []conn.ConnectionTarget{{Local: true}, {PeerNodeID: "self", PeerService: proto.PeerServicePeer}} {
		plan := requestHTTP(t, s, http.MethodPost, "plan", marshalHTTPFixture(t, target))
		ticket := requestHTTP(t, s, http.MethodPost, "ticket", marshalHTTPFixture(t, conn.TicketRequest{
			Target: target, Kind: conn.StreamKindPTY,
		}))
		for _, reply := range []*httptest.ResponseRecorder{plan, ticket} {
			api := decodeHTTPContract[conn.APIError](t, reply.Body.Bytes())
			if reply.Code != http.StatusForbidden || api.Code != conn.ErrCodePolicyDenied {
				t.Fatalf("local route without PTY host = %d %+v", reply.Code, api)
			}
		}
	}
}

func TestHTTPPlanAndTicketGoldens(t *testing.T) {
	s := newHTTPContractService(t, Hooks{
		Caps:      conn.PlatformCaps{OpenSSH: true},
		SSHConfig: httpFixtureResolver{},
		PTYHost:   ptyhost.NewHost(),
		PeerLookup: func(id string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{Online: true, Direct: true, SupportsHostSSH: true}, id == "peer-example"
		},
	})
	planRes := requestHTTPGolden(t, s, http.MethodPost, "plan", "plan")
	plan := assertHTTPGolden[conn.RoutePlan](t, planRes, http.StatusOK, "plan")
	if len(plan.Candidates) == 0 || plan.Candidates[0].Kind != proto.RouteJump {
		t.Fatalf("jump plan: %+v", plan.Candidates)
	}

	t.Run("plan.local", func(t *testing.T) {
		res := requestHTTPGolden(t, s, http.MethodPost, "plan", "plan.local")
		// The only plan response fixture is for a jump. Local routes omit
		// engine and via, and the local target has its own request fixture.
		base := httpGolden[map[string]any](t, "plan.response")
		base["target"] = httpGolden[map[string]any](t, "plan.local.request")
		base["candidates"] = []any{map[string]any{"kind": "local", "bypassTUN": false}}
		local := assertHTTPResponse[conn.RoutePlan](t, res, http.StatusOK, marshalHTTPFixture(t, base))
		if len(local.Candidates) != 1 || local.Candidates[0].Kind != proto.RouteLocal {
			t.Fatalf("local plan: %+v", local.Candidates)
		}
	})

	for _, kind := range []string{"pty", "exec", "monitor", "sftp"} {
		t.Run("ticket."+kind, func(t *testing.T) {
			stem := "ticket." + kind
			shape := httpGolden[map[string]any](t, "ticket.response")
			input := httpGolden[conn.TicketRequest](t, stem+".request")
			if input.Target.PeerNodeID != "" {
				plan := shape["plan"].(map[string]any)
				plan["target"] = httpGolden[map[string]any](t, stem+".request")["target"]
				candidate := plan["candidates"].([]any)[0].(map[string]any)
				candidate["via"] = []any{"peer-example"}
				candidate["peerService"] = string(input.Target.PeerService)
			}
			if !input.Target.Local {
				target := shape["plan"].(map[string]any)["target"].(map[string]any)
				target["credentialRevision"] = testTargetRevision
			}
			res := requestHTTPGolden(t, s, http.MethodPost, "ticket", stem)
			reply := assertHTTPResponse[conn.TicketResponse](t, res, http.StatusOK, marshalHTTPFixture(t, shape))
			if reply.Ticket == "" || reply.SessionID == "" || reply.ExpiresAt.IsZero() || len(reply.Plan.Candidates) == 0 || reply.Plan.Target.ServerID != input.Target.ServerID {
				t.Fatalf("ticket metadata invalid: %+v", reply)
			}
		})
	}
}

func TestHTTPPreferencesAndEnvironmentGoldens(t *testing.T) {
	s := newHTTPContractService(t, Hooks{Caps: conn.PlatformCaps{BypassTUN: true}})
	seed := requestHTTP(t, s, http.MethodPut, "preferences", []byte(`{"bypassTUN":false,"perHost":{"old-server":"on"}}`))
	if seed.Code != http.StatusOK {
		t.Fatalf("seed preferences: %d %s", seed.Code, seed.Body)
	}
	put := requestHTTPGolden(t, s, http.MethodPut, "preferences", "preferences.put")
	updated := assertHTTPGolden[conn.Preferences](t, put, http.StatusOK, "preferences.put")
	want := httpGolden[conn.Preferences](t, "preferences.put.response")
	if updated.BypassTUN != want.BypassTUN || updated.BypassTUNSupported != want.BypassTUNSupported || !maps.Equal(updated.PerHost, want.PerHost) {
		t.Fatalf("preferences not replaced: %+v", updated)
	}
	get := requestHTTPGolden(t, s, http.MethodGet, "preferences", "preferences.get")
	assertHTTPGolden[conn.Preferences](t, get, http.StatusOK, "preferences.get")

	mobile := newHTTPContractService(t, Hooks{})
	get = requestHTTPGolden(t, mobile, http.MethodGet, "preferences", "preferences.get")
	mobilePrefs := assertHTTPGolden[conn.Preferences](t, get, http.StatusOK, "preferences.get.ios")
	if mobilePrefs.BypassTUNSupported || mobilePrefs.BypassTUN {
		t.Fatalf("unsupported bypass surfaced as enabled: %+v", mobilePrefs)
	}

	env := requestHTTPGolden(t, s, http.MethodPost, "environment", "environment")
	assertHTTPGolden[any](t, env, http.StatusNoContent, "environment")
	sleep := requestHTTP(t, s, http.MethodPost, "environment", []byte(`{"event":"sleep"}`))
	if sleep.Code != http.StatusNoContent || !s.lifecycle.IsSleeping() {
		t.Fatal("sleep notification did not reach Lifecycle")
	}
	wake := requestHTTP(t, s, http.MethodPost, "environment", []byte(`{"event":"wake"}`))
	if wake.Code != http.StatusNoContent || s.lifecycle.IsSleeping() {
		t.Fatal("wake notification did not reach Lifecycle")
	}
}

func TestHTTPEnvironmentDispatchesEachEventOnce(t *testing.T) {
	meshRefreshes := 0
	s := newHTTPContractService(t, Hooks{RefreshMeshNetwork: func() { meshRefreshes++ }})
	for _, tc := range []struct {
		event    conn.EnvEvent
		sleeping bool
		wakes    uint64
		mesh     int
	}{
		{conn.EnvSleep, true, 0, 0},
		{conn.EnvWake, false, 1, 1},
		{conn.EnvNetworkChanged, false, 2, 2},
	} {
		body := marshalHTTPFixture(t, conn.EnvironmentRequest{Event: tc.event})
		resp := requestHTTP(t, s, http.MethodPost, "environment", body)
		if resp.Code != http.StatusNoContent {
			t.Fatalf("%s: HTTP %d %s", tc.event, resp.Code, resp.Body)
		}
		if sleeping, wakes, _ := s.lifecycle.EnvState(); sleeping != tc.sleeping || wakes != tc.wakes || meshRefreshes != tc.mesh {
			t.Fatalf("%s: sleeping=%v, Lifecycle sequence=%d, Mesh refreshes=%d; want %v, %d, %d",
				tc.event, sleeping, wakes, meshRefreshes, tc.sleeping, tc.wakes, tc.mesh)
		}
	}
}

func prepareHTTPPrompt(t *testing.T, s *Service, p conn.Prompt) <-chan conn.PromptAnswer {
	t.Helper()
	published, unsub := subscribeTestPrompts(t, s)
	t.Cleanup(unsub)
	f := testProviderFlight(t, s)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	answer := make(chan conn.PromptAnswer, 1)
	go func() {
		reply, _ := f.Ask(ctx, p)
		answer <- reply
	}()
	select {
	case got := <-published:
		if got.PromptID != p.PromptID {
			t.Fatalf("wrong pending prompt: %q", got.PromptID)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("prompt was never published")
	}
	return answer
}

func TestHTTPPromptGoldens(t *testing.T) {
	for _, tc := range []struct{ request, event string }{
		{"prompts", "events.prompt"},
		{"prompts.challenge", "events.prompt.challenge"},
		{"prompts.cancel", "events.prompt"},
	} {
		t.Run(tc.request, func(t *testing.T) {
			s := newHTTPContractService(t, Hooks{})
			p := httpGolden[conn.Prompt](t, tc.event)
			answer := prepareHTTPPrompt(t, s, p)
			path := "prompts/" + p.PromptID
			res := requestHTTPGolden(t, s, http.MethodPost, path, tc.request)
			assertHTTPGolden[any](t, res, http.StatusNoContent, "prompts")
			expected := httpGolden[conn.PromptRespondRequest](t, tc.request+".request")
			select {
			case got := <-answer:
				if got.Accepted != expected.Accepted || got.Secret != expected.Secret || strings.Join(got.Answers, "\n") != strings.Join(expected.Answers, "\n") || got.Reason != string(expected.Reason) {
					t.Fatalf("prompt answer did not reach Broker: %+v", got)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("prompt not answered")
			}
			retry := requestHTTPGolden(t, s, http.MethodPost, path, tc.request)
			if retry.Code != http.StatusConflict {
				t.Fatalf("duplicate prompt response: HTTP %d %s", retry.Code, retry.Body)
			}
		})
	}
}

func testPublicKey(t *testing.T, line string) ssh.PublicKey {
	t.Helper()
	key, _, _, _, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func TestHTTPTrustGoldens(t *testing.T) {
	entries := httpGolden[[]conn.TrustEntry](t, "trust.get.response")
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	sshDir := filepath.Join(home, ".ssh")
	if err := os.MkdirAll(sshDir, 0700); err != nil {
		t.Fatal(err)
	}
	userHost := knownhosts.Normalize(net.JoinHostPort(entries[1].Host, strconv.Itoa(entries[1].Port)))
	const hashedHost = "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|fdLE3hXPaTAOXV+bPV77OkdsKnU=" // hashed.example, fixture salt
	data := userHost + " " + entries[1].PublicKey + "\n" + hashedHost + " " + entries[3].PublicKey + "\n"
	if err := os.WriteFile(filepath.Join(sshDir, "known_hosts"), []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	s := newHTTPContractService(t, Hooks{})
	if err := s.trust.AcceptWithScope(entries[2].Host, entries[2].Port, testPublicKey(t, entries[2].PublicKey), true, entries[2].Scope); err != nil {
		t.Fatal(err)
	}
	accept := requestHTTPGolden(t, s, http.MethodPost, "trust", "trust.post")
	assertHTTPGolden[any](t, accept, http.StatusNoContent, "trust.post")

	get := requestHTTPGolden(t, s, http.MethodGet, "trust", "trust.get")
	got := assertHTTPGolden[[]conn.TrustEntry](t, get, http.StatusOK, "trust.get")
	if len(got) != len(entries) {
		t.Fatalf("trust list has %d entries, want %d", len(got), len(entries))
	}
	for _, entry := range entries {
		if !slices.ContainsFunc(got, func(actual conn.TrustEntry) bool { return actual.ID == entry.ID }) {
			t.Fatalf("trust list is missing %s for %s", entry.ID, entry.Host)
		}
	}

	orphan := "trust/" + entries[2].ID
	removeOrphan := requestHTTPGolden(t, s, http.MethodDelete, orphan, "trust.remove")
	assertHTTPGolden[any](t, removeOrphan, http.StatusNoContent, "trust.remove")
	missing := requestHTTPGolden(t, s, http.MethodDelete, orphan, "trust.remove")
	missingError := assertHTTPGolden[conn.APIError](t, missing, http.StatusBadRequest, "trust.remove.not-found")
	if want := httpGolden[conn.APIError](t, "trust.remove.not-found.response"); !reflect.DeepEqual(missingError, want) {
		t.Fatalf("missing pin error = %+v, want %+v", missingError, want)
	}
	for _, i := range []int{1, 3} {
		readOnly := requestHTTPGolden(t, s, http.MethodDelete, "trust/"+entries[i].ID, "trust.remove")
		assertHTTPAPIError(t, readOnly, http.StatusConflict, conn.ErrCodeTrustReadOnly)
	}
	listAfterRemoval := requestHTTPGolden(t, s, http.MethodGet, "trust", "trust.get")
	remaining := assertHTTPGolden[[]conn.TrustEntry](t, listAfterRemoval, http.StatusOK, "trust.get")
	if len(remaining) != 3 || slices.ContainsFunc(remaining, func(entry conn.TrustEntry) bool { return entry.ID == entries[2].ID }) {
		t.Fatalf("unexpected pins after deleting the orphan: %+v", remaining)
	}

	change := httpGolden[conn.TrustAcceptRequest](t, "trust.post.request")
	change.PublicKey = entries[1].PublicKey
	change.Replace = false
	changed := requestHTTP(t, s, http.MethodPost, "trust", marshalHTTPFixture(t, change))
	assertHTTPAPIError(t, changed, http.StatusConflict, conn.ErrCodeHostKeyChanged)

	remove := requestHTTPGolden(t, s, http.MethodDelete, "trust", "trust.delete")
	assertHTTPGolden[any](t, remove, http.StatusNoContent, "trust.delete")
	legacy := requestHTTP(t, s, http.MethodDelete, "trust?host=192.0.2.10&port=22", nil)
	assertHTTPAPIError(t, legacy, http.StatusBadRequest, conn.ErrCodeInvalidRequest)

	for _, test := range []struct {
		host string
		port int
	}{{entries[1].Host, entries[1].Port}, {"hashed.example", 22}} {
		body := marshalHTTPFixture(t, conn.TrustResetRequest{
			Target: conn.ConnectionTarget{Host: test.host, Port: test.port, Username: "example"},
		})
		readOnly := requestHTTP(t, s, http.MethodDelete, "trust", body)
		assertHTTPAPIError(t, readOnly, http.StatusConflict, conn.ErrCodeTrustReadOnly)
	}
}

func TestHTTPManagementErrors(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	invalid := requestHTTP(t, s, http.MethodPost, "plan", []byte(`{"bypassOverride":"no"}`))
	api := assertHTTPGolden[conn.APIError](t, invalid, http.StatusBadRequest, "error")
	if api.Code != conn.ErrCodeInvalidRequest || api.Retryable {
		t.Fatalf("invalid enum API error: %+v", api)
	}
	for _, tc := range []struct{ path, body string }{
		{"plan", `{"unknown":true}`},
		{"plan", `{"local":true} {"local":true}`},
		{"ticket", `{"target":{"local":true},"kind":"pty","pty":{"cols":80,"rows":24,"term":"xterm","surprise":true}}`},
		{"test", `{"target":{"privateKeyPem":"credential"}}`},
		{"prompts/pending", `{"promptId":"different","accepted":true}`},
	} {
		t.Run(tc.path+"/"+tc.body, func(t *testing.T) {
			res := requestHTTP(t, s, http.MethodPost, tc.path, []byte(tc.body))
			assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeInvalidRequest)
		})
	}
	for _, path := range []string{"sessions/missing/close", "sessions/missing/reconnect", "cwd"} {
		var body []byte
		if path == "cwd" {
			body = []byte(`{"sessionId":"missing"}`)
		}
		res := requestHTTP(t, s, http.MethodPost, path, body)
		assertHTTPAPIError(t, res, http.StatusNotFound, conn.ErrCodeSessionNotFound)
	}
	stream := requestHTTP(t, s, http.MethodGet, "stream", nil)
	assertHTTPAPIError(t, stream, http.StatusNotFound, conn.ErrCodeInvalidRequest)
	method := requestHTTP(t, s, http.MethodGet, "plan", nil)
	assertHTTPAPIError(t, method, http.StatusMethodNotAllowed, conn.ErrCodeInvalidRequest)

}

func assertHTTPAPIError(t *testing.T, res *httptest.ResponseRecorder, status int, code conn.ErrorCode) conn.APIError {
	t.Helper()
	if res.Code != status {
		t.Fatalf("HTTP status = %d, want %d. Body: %s", res.Code, status, res.Body)
	}
	err := decodeHTTPContract[conn.APIError](t, res.Body.Bytes())
	if err.Code != code || err.Retryable != code.Retryable() || err.Message == "" {
		t.Fatalf("bad API error: %+v", err)
	}
	return err
}

func TestHTTPTicketLifecycle(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	now := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)
	s.now = func() time.Time { return now }
	issue := func() conn.TicketResponse {
		res := requestHTTPGolden(t, s, http.MethodPost, "ticket", "ticket.pty")
		if res.Code != http.StatusOK {
			t.Fatalf("ticket: HTTP %d %s", res.Code, res.Body)
		}
		return decodeHTTPContract[conn.TicketResponse](t, res.Body.Bytes())
	}

	ticket := issue()
	if ticket.ExpiresAt.Sub(now) != time.Minute {
		t.Fatalf("ticket TTL = %s", ticket.ExpiresAt.Sub(now))
	}
	var wg sync.WaitGroup
	results := make(chan error, 8)
	for i := 0; i < cap(results); i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := s.consume(ticket.Ticket, conn.StreamKindPTY)
			results <- err
		}()
	}
	wg.Wait()
	close(results)
	used := 0
	for err := range results {
		if err == nil {
			used++
		}
	}
	if used != 1 {
		t.Fatalf("ticket consumed %d times", used)
	}

	path := "sessions/" + ticket.SessionID
	reconnect := requestHTTPGolden(t, s, http.MethodPost, path+"/reconnect", "sessions.reconnect")
	assertHTTPGolden[any](t, reconnect, http.StatusNoContent, "sessions.reconnect")
	closeRes := requestHTTPGolden(t, s, http.MethodPost, path+"/close", "sessions.close")
	closed := assertHTTPGolden[conn.SessionCloseResponse](t, closeRes, http.StatusOK, "sessions.close")
	if !closed.OK || !closed.Closed {
		t.Fatalf("session was not closed: %+v", closed)
	}
	retry := requestHTTPGolden(t, s, http.MethodPost, path+"/close", "sessions.close")
	assertHTTPAPIError(t, retry, http.StatusNotFound, conn.ErrCodeSessionNotFound)

	expired := issue()
	now = expired.ExpiresAt
	if _, err := s.consume(expired.Ticket, conn.StreamKindPTY); err == nil {
		t.Fatal("ticket accepted at its expiry boundary")
	}
}
