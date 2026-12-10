package connsvc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
)

func TestSSEContract(t *testing.T) {
	if got := strings.TrimSpace(string(eventGolden(t, "events.request.json"))); got != "null" {
		t.Fatalf("events request fixture = %q, want null", got)
	}
	svc, server := newEventTestServer(t)
	stream := openEventTestStream(t, server, 0)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	expectEvent(t, stream, conn.SSEEventPrompt, "events.prompt.json", func(p conn.Prompt) {
		go svc.prompts.Ask(ctx, p)
	})
	expectEvent(t, stream, conn.SSEEventPromptClosed, "events.promptClosed.json", func(ev conn.PromptClosedEvent) {
		if err := svc.prompts.Respond(ev.PromptID, conn.PromptAnswer{Accepted: true}); err != nil {
			t.Fatal(err)
		}
	})
	for _, fixture := range []string{"events.prompt.challenge.json", "events.prompt.hostKeyChanged.json"} {
		expectEvent(t, stream, conn.SSEEventPrompt, fixture, func(p conn.Prompt) {
			go svc.prompts.Ask(ctx, p)
		})
	}
	expectEvent(t, stream, conn.SSEEventRoute, "events.route.json", func(ev conn.RouteEvent) {
		svc.lifecycle.PublishRoute(ev.SessionID, ev.Route)
	})
	for _, fixture := range []string{"events.state.json", "events.state.reconnecting.json"} {
		expectEvent(t, stream, conn.SSEEventState, fixture, svc.lifecycle.PublishState)
	}
	expectEvent(t, stream, conn.SSEEventState, "events.state.closed.json", func(ev conn.StateEvent) {
		svc.lifecycle.CloseSession(ev.SessionID, ev.ExitCode)
	})
}

func TestSSEReplaysAfterLastEventID(t *testing.T) {
	svc, server := newEventTestServer(t)
	first := openEventTestStream(t, server, 0)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "first", State: conn.SessionStateConnecting})
	lastID := first.next(t).id
	first.close()

	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "second", State: conn.SessionStateConnecting})
	svc.lifecycle.CloseSession("second", nil)
	resumed := openEventTestStream(t, server, lastID)
	if got := resumed.next(t); got.id != lastID+1 || !bytes.Contains(got.data, []byte(`"sessionId":"second"`)) {
		t.Fatalf("first replay = %d %s", got.id, got.data)
	}
	if got := resumed.next(t); got.id != lastID+2 || !bytes.Contains(got.data, []byte(`"state":"closed"`)) {
		t.Fatalf("second replay = %d %s", got.id, got.data)
	}
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "third", State: conn.SessionStateConnecting})
	if got := resumed.next(t); got.id != lastID+3 || !bytes.Contains(got.data, []byte(`"sessionId":"third"`)) {
		t.Fatalf("live event after replay = %d %s", got.id, got.data)
	}
}

func TestSSEExpiredLastEventIDReplaysSnapshot(t *testing.T) {
	svc, server := newEventTestServer(t)
	initial := openEventTestStream(t, server, 0)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	expectEvent(t, initial, conn.SSEEventPrompt, "events.prompt.json", func(p conn.Prompt) {
		go svc.prompts.Ask(ctx, p)
	})

	var route conn.RouteEvent
	decodeEvent(t, eventGolden(t, "events.route.json"), &route)
	svc.lifecycle.PublishRoute(route.SessionID, route.Route)
	originalRoute := initial.next(t)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "closed-session", State: conn.SessionStateConnecting})
	oldID := initial.next(t).id
	initial.close()
	svc.lifecycle.CloseSession("closed-session", nil)

	for i := 0; i < conn.SSEReplayCapacity; i++ {
		svc.lifecycle.PublishState(conn.StateEvent{SessionID: route.SessionID, State: conn.SessionStateConnected})
	}
	snapshot := openEventTestStream(t, server, oldID)
	assertSSEGolden(t, snapshot.next(t), conn.SSEEventPrompt, "events.prompt.json", new(conn.Prompt))
	currentRoute := snapshot.next(t)
	assertSSEGolden(t, currentRoute, conn.SSEEventRoute, "events.route.json", new(conn.RouteEvent))
	if currentRoute.id != originalRoute.id {
		t.Fatalf("snapshot changed the route ID from %d to %d", originalRoute.id, currentRoute.id)
	}
	state := snapshot.next(t)
	if state.kind != conn.SSEEventState || !bytes.Contains(state.data, []byte(`"state":"connected"`)) {
		t.Fatalf("snapshot state = %s %s", state.kind, state.data)
	}
	svc.lifecycle.CloseSession(route.SessionID, nil)
	if got := snapshot.next(t); got.id != state.id+1 || !bytes.Contains(got.data, []byte(`"state":"closed"`)) {
		t.Fatalf("live event after snapshot = %d %s", got.id, got.data)
	}
}

func TestSSEServiceCloseEndsActiveStream(t *testing.T) {
	svc, server := newEventTestServer(t)
	stream := openEventTestStream(t, server, 0)
	svc.Close()
	if stream.scanner.Scan() || stream.scanner.Err() != nil {
		t.Fatalf("SSE did not end cleanly after service close: %v", stream.scanner.Err())
	}
}

func TestEventHubDisconnectsSlowSubscriberWithoutBlockingPublisher(t *testing.T) {
	broker := conn.NewPromptBroker()
	lifecycle := conn.NewLifecycle(conn.LifecycleConfig{})
	hub := newEventHub(broker, lifecycle)
	defer broker.Close()
	defer lifecycle.Close()
	defer hub.Close()

	_, slow := hub.subscribe(0)
	published := make(chan struct{})
	go func() {
		defer close(published)
		for i := 0; i <= eventSubscriberCapacity; i++ {
			lifecycle.PublishState(conn.StateEvent{SessionID: "session", State: conn.SessionStateConnecting})
		}
	}()
	select {
	case <-published:
	case <-time.After(5 * time.Second):
		t.Fatal("slow subscriber blocked the publisher")
	}
	select {
	case <-slow.done:
	default:
		t.Fatal("slow subscriber was not disconnected")
	}
	// Resume from id 2: ids 3..capacity+1 are still inside the replay ring.
	replay, resumed := hub.subscribe(2)
	if len(replay) != eventSubscriberCapacity-1 || replay[0].id != 3 || replay[len(replay)-1].id != eventSubscriberCapacity+1 {
		t.Fatalf("replay after overflow: %d events", len(replay))
	}
	lifecycle.CloseSession("session", nil)
	select {
	case ev := <-resumed.queue:
		if ev.id != eventSubscriberCapacity+2 {
			t.Fatalf("live ID after overflow = %d", ev.id)
		}
	default:
		t.Fatal("replacement subscriber did not receive live event")
	}
}

type eventTestStream struct {
	scanner *bufio.Scanner
	close   func() error
	lastID  uint64
}

func newEventTestServer(t *testing.T) (*Service, *httptest.Server) {
	t.Helper()
	svc, err := New(Hooks{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)
	server := httptest.NewServer(svc.Handler())
	t.Cleanup(server.Close)
	return svc, server
}

func openEventTestStream(t *testing.T, server *httptest.Server, lastID uint64) *eventTestStream {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/v1/conn/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	if lastID != 0 {
		req.Header.Set("Last-Event-ID", strconv.FormatUint(lastID, 10))
	}
	resp, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	contentType, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if resp.StatusCode != http.StatusOK || err != nil || contentType != "text/event-stream" {
		t.Fatalf("SSE response = %s, Content-Type %q", resp.Status, resp.Header.Get("Content-Type"))
	}
	return &eventTestStream{scanner: bufio.NewScanner(resp.Body), close: resp.Body.Close}
}

func (s *eventTestStream) next(t *testing.T) serviceEvent {
	t.Helper()
	for s.scanner.Scan() {
		line := s.scanner.Text()
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		rawID, ok := strings.CutPrefix(line, "id: ")
		if !ok {
			t.Fatalf("malformed SSE ID line: %q", line)
		}
		id, err := strconv.ParseUint(rawID, 10, 64)
		if err != nil || id <= s.lastID {
			t.Fatalf("SSE ID %q was not greater than %d", rawID, s.lastID)
		}
		s.lastID = id
		kind := conn.SSEEventType(s.field(t, "event: "))
		if !kind.Valid() {
			t.Fatalf("invalid SSE event kind %q", kind)
		}
		data := s.field(t, "data: ")
		s.field(t, "")
		return serviceEvent{id: id, kind: kind, data: []byte(data)}
	}
	t.Fatalf("no SSE event received: %v", s.scanner.Err())
	return serviceEvent{}
}

func (s *eventTestStream) field(t *testing.T, prefix string) string {
	t.Helper()
	if !s.scanner.Scan() {
		t.Fatalf("missing SSE field %q: %v", prefix, s.scanner.Err())
	}
	line := s.scanner.Text()
	value, ok := strings.CutPrefix(line, prefix)
	if !ok || (prefix == "" && value != "") {
		t.Fatalf("invalid SSE field %q: %q", prefix, line)
	}
	return value
}

func expectEvent[T any](t *testing.T, s *eventTestStream, kind conn.SSEEventType, fixture string, emit func(T)) {
	t.Helper()
	var ev T
	decodeEvent(t, eventGolden(t, fixture), &ev)
	emit(ev)
	assertSSEGolden(t, s.next(t), kind, fixture, new(T))
}

func assertSSEGolden(t *testing.T, ev serviceEvent, kind conn.SSEEventType, fixture string, dto any) {
	t.Helper()
	if ev.kind != kind {
		t.Fatalf("event %d = %q, want %q", ev.id, ev.kind, kind)
	}
	decodeEvent(t, ev.data, dto)
	var got, want any
	decodeEvent(t, ev.data, &got)
	decodeEvent(t, eventGolden(t, fixture), &want)
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("SSE payload differs from %s: %s", fixture, ev.data)
	}
}

func eventGolden(t *testing.T, fixture string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "conn", "testdata", "contract", fixture))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func decodeEvent(t *testing.T, data []byte, v any) {
	t.Helper()
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(v); err != nil {
		t.Fatalf("decode SSE payload: %v", err)
	}
	if err := decoder.Decode(new(json.RawMessage)); err != io.EOF {
		t.Fatalf("unexpected data after SSE payload: %v", err)
	}
}
