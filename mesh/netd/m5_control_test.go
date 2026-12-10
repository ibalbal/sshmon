package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"sshmon/mesh/agent/transport"
	"sshmon/mesh/proto"
	"sshmon/mesh/sandbox"
)

type m5MockRunner struct {
	calls atomic.Int32
	paths map[string]string
	runFn func(name string, args ...string) ([]byte, []byte, error)
}

func (m *m5MockRunner) LookPath(file string) (string, error) {
	m.calls.Add(1)
	if p, ok := m.paths[file]; ok {
		return p, nil
	}
	return "", fmt.Errorf("not found: %s", file)
}

func (m *m5MockRunner) Run(_ context.Context, name string, args ...string) ([]byte, []byte, error) {
	m.calls.Add(1)
	if m.runFn != nil {
		return m.runFn(name, args...)
	}
	return nil, nil, nil
}

func doRawControlRequest(t *testing.T, h http.Handler, token, method, target string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, target, bytes.NewReader(body))
	if token != "" {
		req.Header.Set(controlTokenHeader, token)
	}
	if len(body) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestM5ControlRoutesSandboxInProcessFailClosed(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetM5ControlForTest() })
	d.cfg.SandboxInProcess = true
	d.controlToken = "m5-secret"
	d.controlRequireToken = true
	mock := &m5MockRunner{paths: map[string]string{"docker": "/usr/bin/docker", "agy": "/usr/bin/agy"}}
	d.setM5CommandRunnerForTest(mock)
	h := d.controlTokenMiddleware(d.ControlHandler())

	// Unauthorized request rejected.
	if rec := doRawControlRequest(t, h, "", http.MethodGet, "/v1/agent/transports", nil); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", rec.Code)
	}

	// GET /v1/agent/transports returns unavailable descriptors without spawning subprocesses.
	rec := doRawControlRequest(t, h, "m5-secret", http.MethodGet, "/v1/agent/transports", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var trResp m5AgentTransportsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &trResp); err != nil {
		t.Fatal(err)
	}
	if trResp.ProtocolVersion != "1.0" || trResp.DefaultMode != "pty_hook" || len(trResp.Transports) != 5 {
		t.Fatalf("unexpected transports resp: %+v", trResp)
	}
	for _, c := range trResp.Transports {
		if c.Available {
			t.Fatalf("expected unavailable transport in SandboxInProcess mode: %+v", c)
		}
	}

	// GET /v1/sandbox/backends returns read-only unavailable descriptors without subprocesses.
	rec = doRawControlRequest(t, h, "m5-secret", http.MethodGet, "/v1/sandbox/backends", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	var sbResp m5SandboxBackendsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &sbResp); err != nil || len(sbResp.Backends) != 3 {
		t.Fatalf("unexpected backends resp: %+v err=%v", sbResp, err)
	}
	for _, b := range sbResp.Backends {
		if b.Available {
			t.Fatalf("expected unavailable backend in SandboxInProcess mode: %+v", b)
		}
	}

	// GET /v1/sandbox/instances returns empty slice without subprocesses.
	rec = doRawControlRequest(t, h, "m5-secret", http.MethodGet, "/v1/sandbox/instances", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"instances":[]`) {
		t.Fatalf("unexpected sandbox instances resp: %d %s", rec.Code, rec.Body.String())
	}

	// POST /v1/sandbox/plan fails closed with 403 in SandboxInProcess mode.
	rec = doRawControlRequest(t, h, "m5-secret", http.MethodPost, "/v1/sandbox/plan", []byte(`{"backend":"docker","workspacePath":"/tmp","image":"alpine:3.20"}`))
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 in SandboxInProcess mode, got %d: %s", rec.Code, rec.Body.String())
	}

	if calls := mock.calls.Load(); calls != 0 {
		t.Fatalf("expected ZERO subprocess/LookPath calls in SandboxInProcess mode, got %d", calls)
	}
}

func TestM5ControlRoutesTransportsTranscriptAndSandbox(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetM5ControlForTest() })
	d.cfg.SandboxInProcess = false
	d.controlToken = "m5-tok"
	d.controlRequireToken = true

	mock := &m5MockRunner{
		paths: map[string]string{
			"agy":    "/usr/local/bin/agy",
			"docker": "/usr/local/bin/docker",
		},
		runFn: func(name string, args ...string) ([]byte, []byte, error) {
			switch name {
			case "/usr/local/bin/agy":
				return []byte("agy 2.1.0\n"), nil, nil
			case "/usr/local/bin/docker":
				if len(args) > 0 && args[0] == "version" {
					return []byte("27.4.0\n"), nil, nil
				}
				if len(args) > 0 && args[0] == "ps" {
					return []byte(`{"ID":"c1","Names":"airtty-sb-1","Image":"alpine:3.20","Status":"Up 1m","Labels":"airtty.sandbox=true,airtty.workspace=/tmp/ws","CreatedAt":"2026-12-07T10:00:00Z"}` + "\n"), nil, nil
				}
			}
			return nil, nil, errors.New("unexpected")
		},
	}
	d.setM5CommandRunnerForTest(mock)
	h := d.controlTokenMiddleware(d.ControlHandler())

	// Method checks (405).
	if rec := doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/agent/transports", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405, got %d", rec.Code)
	}
	if rec := doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/sandbox/plan", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405, got %d", rec.Code)
	}
	if rec := doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/agent/sessions/sess-1/transcript", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405, got %d", rec.Code)
	}

	// GET /v1/agent/transports
	rec := doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/agent/transports", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/transports failed: %d %s", rec.Code, rec.Body.String())
	}
	var trResp m5AgentTransportsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &trResp); err != nil {
		t.Fatal(err)
	}
	if !trResp.Transports[0].Available || trResp.Transports[0].AdapterID != "agy" {
		t.Fatalf("expected agy available, got %+v", trResp.Transports[0])
	}

	// Transcript recording + broker bridging + query validation.
	d.SetSessionTransport("sess:m5-1", transport.TransportACP)
	d.RecordTranscriptEntry(transport.StructuredEntry{
		SessionID:        "sess:m5-1",
		NodeID:           "local",
		AdapterID:        "agy",
		Kind:             transport.EntryAssistantText,
		Title:            "msg",
		BodyRedacted:     "hello Bearer secret_token_123456",
		Status:           transport.StatusOK,
		OccurredAtUnixMs: 1700000001000,
	})
	// Also ingest a canonical broker event for the same session to verify lazy bridging without duplicates.
	if broker := d.AgentBroker(); broker != nil {
		_, err := broker.IngestEvent(proto.AgentEvent{
			EventID:          "ev-m5-1",
			SessionID:        "sess:m5-1",
			Seq:              1,
			Kind:             proto.EventTurnCompleted,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateTurnDone,
			SummaryRedacted:  "done",
			OccurredAtUnixMs: 1700000002000,
		})
		if err != nil {
			t.Fatalf("broker ingest failed: %v", err)
		}
	}

	rec = doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/agent/sessions/sess:m5-1/transcript?sinceSeq=0&limit=999", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("transcript GET failed: %d %s", rec.Code, rec.Body.String())
	}
	var slice transport.TranscriptSlice
	if err := json.Unmarshal(rec.Body.Bytes(), &slice); err != nil {
		t.Fatal(err)
	}
	if len(slice.Entries) != 2 || slice.NextSeq != 2 || slice.Transport != transport.TransportACP {
		t.Fatalf("unexpected transcript slice: %+v", slice)
	}
	if strings.Contains(rec.Body.String(), "secret_token_123456") {
		t.Fatalf("secret leaked in transcript response: %s", rec.Body.String())
	}
	// Second GET must NOT duplicate the bridged broker event.
	rec2 := doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/agent/sessions/sess:m5-1/transcript?sinceSeq=0&limit=100", nil)
	var slice2 transport.TranscriptSlice
	_ = json.Unmarshal(rec2.Body.Bytes(), &slice2)
	if len(slice2.Entries) != 2 {
		t.Fatalf("expected 2 entries on repeated GET (no dup bridge), got %d", len(slice2.Entries))
	}

	// Invalid sessionId / query params return 400 (note ServeMux redirects // -> / before handler).
	badTranscriptURLs := []string{
		"/v1/agent/sessions/transcript",
		"/v1/agent/sessions/%20/transcript",
		"/v1/agent/sessions/a%2Fb/transcript",
		"/v1/agent/sessions/a..b/transcript",
		"/v1/agent/sessions/-bad/transcript",
		"/v1/agent/sessions/sess-1/transcript?sinceSeq=-1",
		"/v1/agent/sessions/sess-1/transcript?sinceSeq=abc",
		"/v1/agent/sessions/sess-1/transcript?limit=0",
		"/v1/agent/sessions/sess-1/transcript?limit=-5",
		"/v1/agent/sessions/sess-1/transcript?limit=abc",
	}
	for _, u := range badTranscriptURLs {
		if r := doRawControlRequest(t, h, "m5-tok", http.MethodGet, u, nil); r.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d: %s", u, r.Code, r.Body.String())
		}
	}
	// Direct handler also returns 400 if empty segment `//transcript` bypasses ServeMux redirect.
	directRec := httptest.NewRecorder()
	d.handleControlAgentSessionSubroute(directRec, httptest.NewRequest(http.MethodGet, "/v1/agent/sessions//transcript", nil))
	if directRec.Code != http.StatusBadRequest {
		t.Fatalf("expected direct 400 for //transcript, got %d", directRec.Code)
	}

	// GET /v1/sandbox/backends & instances.
	rec = doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/sandbox/backends", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"27.4.0"`) {
		t.Fatalf("unexpected sandbox backends: %d %s", rec.Code, rec.Body.String())
	}
	rec = doRawControlRequest(t, h, "m5-tok", http.MethodGet, "/v1/sandbox/instances", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"airtty-sb-1"`) {
		t.Fatalf("unexpected sandbox instances: %d %s", rec.Code, rec.Body.String())
	}

	// POST /v1/sandbox/plan valid, trailing token (400), unknown field (400), oversize > 64 KiB (413).
	ws := t.TempDir()
	planBody, _ := json.Marshal(sandbox.PlanRequest{
		Backend:       sandbox.BackendDocker,
		WorkspacePath: ws,
		Image:         "alpine:3.20",
		CPUs:          2,
		MemoryMiB:     1024,
		PIDsLimit:     128,
		ReadOnlyRoot:  true,
		NetworkMode:   "none",
	})
	rec = doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/sandbox/plan", planBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /v1/sandbox/plan failed: %d %s", rec.Code, rec.Body.String())
	}
	var report sandbox.PlanReport
	if err := json.Unmarshal(rec.Body.Bytes(), &report); err != nil || !report.Allowed {
		t.Fatalf("expected allowed sandbox plan, got %+v err=%v", report, err)
	}

	// Trailing JSON token rejected (400).
	trailing := append(append([]byte{}, planBody...), []byte(` {"extra":1}`)...)
	if r := doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/sandbox/plan", trailing); r.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on trailing JSON token, got %d", r.Code)
	}
	// Unknown field rejected (400).
	if r := doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/sandbox/plan", []byte(`{"backend":"docker","unknown":true}`)); r.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on unknown field, got %d", r.Code)
	}
	// Body > 64 KiB rejected (413).
	oversize := append([]byte(`{"backend":"docker","image":"`), bytes.Repeat([]byte("a"), maxM5SandboxPlanBodyBytes)...)
	oversize = append(oversize, []byte(`"}`)...)
	if r := doRawControlRequest(t, h, "m5-tok", http.MethodPost, "/v1/sandbox/plan", oversize); r.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 on oversize body, got %d: %s", r.Code, r.Body.String())
	}
}

func TestM5BrokerBridgeLRUEvictionPreservesActiveSession(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	t.Cleanup(func() { d.resetM5ControlForTest() })
	d.cfg.SandboxInProcess = false
	broker := d.AgentBroker()
	if broker == nil {
		t.Fatal("nil broker")
	}

	ingest := func(sid, eid string, occurredAtUnixMs int64) {
		t.Helper()
		if _, err := broker.IngestEvent(proto.AgentEvent{
			EventID:          eid,
			SessionID:        sid,
			Seq:              1,
			Kind:             proto.EventTurnCompleted,
			AgentKind:        proto.AgentKindAgy,
			Source:           proto.IntegrationAdapterL1,
			TurnState:        proto.TurnStateTurnDone,
			SummaryRedacted:  "ok",
			OccurredAtUnixMs: occurredAtUnixMs,
		}); err != nil {
			t.Fatalf("ingest %s: %v", eid, err)
		}
	}

	h := d.ControlHandler()
	readTranscript := func(sid string, sinceSeq int64) transport.TranscriptSlice {
		t.Helper()
		path := fmt.Sprintf("/v1/agent/sessions/%s/transcript?sinceSeq=%d", sid, sinceSeq)
		rec := doRawControlRequest(t, h, "", http.MethodGet, path, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("read %s transcript: %d %s", sid, rec.Code, rec.Body.String())
		}
		var slice transport.TranscriptSlice
		if err := json.Unmarshal(rec.Body.Bytes(), &slice); err != nil {
			t.Fatal(err)
		}
		return slice
	}
	// The hot session has the oldest event but is read periodically. Recency of
	// access must determine eviction regardless of event timestamps.
	d.RecordTranscriptEntry(transport.StructuredEntry{
		SessionID:        "hot-sess",
		Kind:             transport.EntryAssistantText,
		OccurredAtUnixMs: 1700000500000,
	})
	ingest("hot-sess", "ev-hot-1", 1700000500000)
	readTranscript("hot-sess", 0)
	d.RecordTranscriptEntry(transport.StructuredEntry{
		SessionID:        "cold-0",
		Kind:             transport.EntryAssistantText,
		OccurredAtUnixMs: 1700000500001,
	})

	// Poll 260 distinct cold sessions while periodically touching hot-sess so it remains active (MRU).
	for i := 0; i < 260; i++ {
		sid := fmt.Sprintf("cold-%d", i)
		ingest(sid, fmt.Sprintf("ev-cold-%d", i), 1700000500001)
		readTranscript(sid, 0)
		if i%50 == 0 {
			readTranscript("hot-sess", 0)
		}
	}

	// The local entry proves that the hot transcript survived without replay.
	hot := readTranscript("hot-sess", 0)
	if len(hot.Entries) != 2 || hot.NextSeq != 2 || hot.Entries[0].Kind != transport.EntryAssistantText || hot.Entries[1].Kind != transport.EntryTurnStop {
		t.Fatalf("expected hot-sess to retain its local entry and one bridged entry: %+v", hot)
	}
	// The least recently accessed session is rebuilt with one entry when it is
	// read again. Retaining either its old ring or its cursor would corrupt it.
	cold := readTranscript("cold-0", 2)
	if len(cold.Entries) != 1 || cold.NextSeq != 1 || !cold.Truncated || cold.Entries[0].Kind != transport.EntryTurnStop {
		t.Fatalf("expected cold-0 to rebuild one bridged entry: %+v", cold)
	}
	missing := readTranscript("unknown-sess", 2)
	if len(missing.Entries) != 0 || missing.NextSeq != 0 || !missing.Truncated {
		t.Fatalf("expected unknown-sess to reset the cursor: %+v", missing)
	}
	// Two IDs that redact to the same display value still have distinct cursors.
	for i, sid := range []string{"sk-example00001", "sk-example00002"} {
		ingest(sid, fmt.Sprintf("ev-redacted-%d", i), 1700000500002)
		if slice := readTranscript(sid, 0); len(slice.Entries) != 1 || slice.NextSeq != 1 {
			t.Fatalf("expected an independent transcript for redacted ID %d: %+v", i, slice)
		}
	}
}
