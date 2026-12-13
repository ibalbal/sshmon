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
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestSSEContract(t *testing.T) {
	if got := strings.TrimSpace(string(eventGolden(t, "events.request.json"))); got != "null" {
		t.Fatalf("events request fixture = %q, want null", got)
	}
	svc, server := newEventTestServer(t)
	stream := openEventTestStream(t, server)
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
	first := openEventTestStream(t, server)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "first", State: conn.SessionStateConnecting})
	first.next(t)
	lastID := first.cursor
	first.close()

	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "second", State: conn.SessionStateConnecting})
	svc.lifecycle.CloseSession("second", nil)
	resumed := openEventStreamWithCursor(t, server, lastID)
	if got := resumed.next(t); got.id != lastID.seq+1 || !bytes.Contains(got.data, []byte(`"sessionId":"second"`)) {
		t.Fatalf("first replay = %d %s", got.id, got.data)
	}
	if got := resumed.next(t); got.id != lastID.seq+2 || !bytes.Contains(got.data, []byte(`"state":"closed"`)) {
		t.Fatalf("second replay = %d %s", got.id, got.data)
	}
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "third", State: conn.SessionStateConnecting})
	if got := resumed.next(t); got.id != lastID.seq+3 || !bytes.Contains(got.data, []byte(`"sessionId":"third"`)) {
		t.Fatalf("live event after replay = %d %s", got.id, got.data)
	}
}

func TestSSEDaemonStatusGoldenAndReplay(t *testing.T) {
	const fixture = "q51/daemon-status-event.json"
	svc, server := newEventTestServer(t)
	first := openEventTestStream(t, server)
	svc.PublishDaemonStatus()
	var status conn.DaemonStatusEvent
	got := first.next(t)
	decodeEvent(t, got.data, &status)
	if got.kind != conn.SSEEventDaemonStatus || status.Revision != 1 {
		t.Fatalf("first daemon status invalidation = %+v, revision %d", got, status.Revision)
	}
	lastID := first.cursor
	first.close()

	var golden conn.DaemonStatusEvent
	decodeEvent(t, eventGolden(t, fixture), &golden)
	for revision := status.Revision + 1; revision <= golden.Revision; revision++ {
		svc.PublishDaemonStatus()
	}
	resumed := openEventStreamWithCursor(t, server, lastID)
	for revision := status.Revision + 1; revision <= golden.Revision; revision++ {
		next := resumed.next(t)
		var replay conn.DaemonStatusEvent
		decodeEvent(t, next.data, &replay)
		if next.kind != conn.SSEEventDaemonStatus || replay.Revision != revision || next.id != lastID.seq+revision-status.Revision {
			t.Fatalf("daemon status replay = %+v, revision %d, want %d", next, replay.Revision, revision)
		}
		if revision == golden.Revision {
			assertSSEGolden(t, next, conn.SSEEventDaemonStatus, fixture, new(conn.DaemonStatusEvent))
		}
	}
}

func TestSSESameEpochResponseHeaderWithoutReplay(t *testing.T) {
	svc, server := newEventTestServer(t)
	first := openEventTestStream(t, server)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "first", State: conn.SessionStateConnecting})
	first.next(t)
	lastID := first.cursor
	first.close()

	resumed := openEventStreamWithCursor(t, server, lastID)
	if resumed.epoch != lastID.epoch {
		t.Fatalf("response epoch = %q, want %q", resumed.epoch, lastID.epoch)
	}
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "second", State: conn.SessionStateConnecting})
	if got := resumed.next(t); got.kind != conn.SSEEventState || got.id != lastID.seq+1 {
		t.Fatalf("first live event after empty replay = %+v", got)
	}
}

func TestSSEExpiredLastEventIDReplaysSnapshot(t *testing.T) {
	svc, server := newEventTestServer(t)
	initial := openEventTestStream(t, server)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var stale conn.Prompt
	decodeEvent(t, eventGolden(t, "events.prompt.json"), &stale)
	go svc.prompts.Ask(ctx, stale)
	assertSSEGolden(t, initial.next(t), conn.SSEEventPrompt, "events.prompt.json", new(conn.Prompt))
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: stale.SessionID, State: conn.SessionStateConnecting})
	initial.next(t)
	oldID := initial.cursor
	initial.close()
	if err := svc.prompts.Respond(stale.PromptID, conn.PromptAnswer{Accepted: true}); err != nil {
		t.Fatal(err)
	}
	svc.lifecycle.CloseSession(stale.SessionID, nil)

	var currentPrompt conn.Prompt
	decodeEvent(t, eventGolden(t, "events.prompt.challenge.json"), &currentPrompt)
	currentPrompt.SessionID = "current-session"
	var route conn.RouteEvent
	decodeEvent(t, eventGolden(t, "events.route.json"), &route)
	route.SessionID = currentPrompt.SessionID
	svc.lifecycle.PublishRoute(route.SessionID, route.Route)
	promptEvents := openEventTestStream(t, server)
	go svc.prompts.Ask(ctx, currentPrompt)
	if ev := promptEvents.next(t); ev.kind != conn.SSEEventPrompt {
		t.Fatalf("expected new pending prompt, got %q", ev.kind)
	}
	promptEvents.close()
	for i := 0; i < conn.SSEReplayCapacity; i++ {
		svc.lifecycle.PublishState(conn.StateEvent{SessionID: route.SessionID, State: conn.SessionStateConnected})
	}
	snapshot := openEventStreamWithCursor(t, server, oldID)
	prompts, sessions := readTestSnapshot(t, snapshot)
	if len(prompts) != 1 || !reflect.DeepEqual(prompts[currentPrompt.PromptID], currentPrompt) ||
		len(sessions) != 1 || !reflect.DeepEqual(sessions[route.SessionID].route, route.Route) ||
		sessions[route.SessionID].state != conn.SessionStateConnected {
		t.Fatalf("replacement retained stale or omitted current state: prompts=%+v sessions=%+v", prompts, sessions)
	}
	if snapshot.cursor.epoch != oldID.epoch || snapshot.cursor.seq <= oldID.seq {
		t.Fatalf("expired cursor %v, replacement cursor %v", oldID, snapshot.cursor)
	}
	endID := snapshot.cursor.seq
	svc.lifecycle.CloseSession(route.SessionID, nil)
	if got := snapshot.next(t); got.kind != conn.SSEEventState || got.id != endID+1 || !bytes.Contains(got.data, []byte(`"state":"closed"`)) {
		t.Fatalf("live event after snapshot = %d %s", got.id, got.data)
	}
	resumed := openEventStreamWithCursor(t, server, eventCursor{epoch: snapshot.cursor.epoch, seq: endID})
	if got := resumed.next(t); got.kind != conn.SSEEventState || got.id != endID+1 || !bytes.Contains(got.data, []byte(`"state":"closed"`)) {
		t.Fatalf("replay from complete snapshot = %d %s", got.id, got.data)
	}
}

func TestSSERestartReplacesSnapshotAcrossEpochs(t *testing.T) {
	oldService, oldServer := newEventTestServer(t)
	first := openEventTestStream(t, oldServer)
	oldService.lifecycle.PublishState(conn.StateEvent{SessionID: "before-restart", State: conn.SessionStateConnected})
	first.next(t)
	old := first.cursor
	first.close()
	oldService.Close()

	svc, server := newEventTestServer(t)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "after-restart", State: conn.SessionStateConnecting})
	reconnected := openEventStreamWithCursor(t, server, old)
	prompts, sessions := readTestSnapshot(t, reconnected)
	if len(prompts) != 0 || len(sessions) != 1 || sessions["after-restart"].state != conn.SessionStateConnecting {
		t.Fatalf("restart replacement prompts=%+v sessions=%+v", prompts, sessions)
	}
	if reconnected.cursor.epoch == old.epoch || reconnected.cursor.seq != old.seq {
		t.Fatalf("expected same sequence in a new epoch, got %v then %v", old, reconnected.cursor)
	}
}

func TestSSEInterruptedSnapshotStartsOver(t *testing.T) {
	svc, server := newEventTestServer(t)
	svc.lifecycle.PublishState(conn.StateEvent{SessionID: "current", State: conn.SessionStateConnected})
	first := openEventStreamWithCursor(t, server, eventCursor{})
	assertSnapshotBoundary(t, first, conn.SSEEventSnapshot)
	if next := first.next(t); next.kind != conn.SSEEventState || next.id != 0 {
		t.Fatalf("partial snapshot advanced the replay cursor: %+v", next)
	}
	interrupted := first.cursor
	first.close()

	resumed := openEventStreamWithCursor(t, server, interrupted)
	_, sessions := readTestSnapshot(t, resumed)
	if len(sessions) != 1 || sessions["current"].state != conn.SessionStateConnected ||
		resumed.cursor.epoch != interrupted.epoch || resumed.cursor.seq != 1 {
		t.Fatalf("expected complete snapshot after interruption, got %+v at %v", sessions, resumed.cursor)
	}
}

type snapshotSession struct {
	route conn.RouteInfo
	state conn.SessionState
}

func readTestSnapshot(t *testing.T, stream *eventTestStream) (map[string]conn.Prompt, map[string]snapshotSession) {
	t.Helper()
	assertSnapshotBoundary(t, stream, conn.SSEEventSnapshot)
	prompts := make(map[string]conn.Prompt)
	sessions := make(map[string]snapshotSession)
	for {
		ev := stream.next(t)
		switch ev.kind {
		case conn.SSEEventPrompt:
			var p conn.Prompt
			decodeEvent(t, ev.data, &p)
			prompts[p.PromptID] = p
		case conn.SSEEventRoute:
			var r conn.RouteEvent
			decodeEvent(t, ev.data, &r)
			session := sessions[r.SessionID]
			session.route = r.Route
			sessions[r.SessionID] = session
		case conn.SSEEventState:
			var s conn.StateEvent
			decodeEvent(t, ev.data, &s)
			session := sessions[s.SessionID]
			session.state = s.State
			sessions[s.SessionID] = session
		case conn.SSEEventSnapshotEnd:
			checkSnapshotBoundary(t, stream, ev, conn.SSEEventSnapshotEnd)
			return prompts, sessions
		default:
			t.Fatalf("unexpected snapshot member %q", ev.kind)
		}
	}
}

func assertSnapshotBoundary(t *testing.T, stream *eventTestStream, want conn.SSEEventType) {
	t.Helper()
	checkSnapshotBoundary(t, stream, stream.next(t), want)
}

func checkSnapshotBoundary(t *testing.T, stream *eventTestStream, ev serviceEvent, want conn.SSEEventType) {
	t.Helper()
	if ev.kind != want {
		t.Fatalf("snapshot boundary = %q, want %q", ev.kind, want)
	}
	var got, example conn.SnapshotBoundary
	decodeEvent(t, ev.data, &got)
	decodeEvent(t, eventGolden(t, "q38/events."+string(want)+".json"), &example)
	if got.Epoch == "" || got.Epoch != stream.cursor.epoch || example.Epoch == "" {
		t.Fatalf("invalid boundary epoch %q for cursor %v", got.Epoch, stream.cursor)
	}
	example.Epoch = got.Epoch
	expected, err := json.Marshal(example)
	if err != nil || !bytes.Equal(ev.data, expected) {
		t.Fatalf("snapshot boundary = %s, want %s (%v)", ev.data, expected, err)
	}
}

func TestSSEServiceCloseEndsActiveStream(t *testing.T) {
	svc, server := newEventTestServer(t)
	stream := openEventTestStream(t, server)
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

	_, slow := hub.subscribe(eventCursor{})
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
	replay, resumed := hub.subscribe(eventCursor{epoch: hub.epoch, seq: 2})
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
	scanner    *bufio.Scanner
	close      func() error
	epoch      string
	cursor     eventCursor
	inSnapshot bool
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

func openEventTestStream(t *testing.T, server *httptest.Server) *eventTestStream {
	t.Helper()
	stream := openEventStreamWithCursor(t, server, eventCursor{})
	readTestSnapshot(t, stream)
	return stream
}

func openEventStreamWithCursor(t *testing.T, server *httptest.Server, cursor eventCursor) *eventTestStream {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/v1/conn/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	if cursor.epoch != "" {
		req.Header.Set("Last-Event-ID", cursor.String())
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
	epoch := resp.Header.Get("AirTTY-Event-Epoch")
	if epoch == "" || resp.Header.Get("AirTTY-Instance") != epoch {
		t.Fatal("SSE instance and event epoch must match")
	}
	return &eventTestStream{scanner: bufio.NewScanner(resp.Body), close: resp.Body.Close, epoch: epoch}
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
		cursor := parseEventCursor(rawID)
		if cursor.epoch != s.epoch {
			t.Fatalf("SSE ID %q does not match response epoch %q", rawID, s.epoch)
		}
		kind := conn.SSEEventType(s.field(t, "event: "))
		if !kind.Valid() {
			t.Fatalf("invalid SSE event kind %q", kind)
		}
		switch {
		case kind == conn.SSEEventSnapshot && s.cursor.epoch == "" && cursor.seq == 0:
			s.inSnapshot = true
		case kind == conn.SSEEventSnapshotEnd && s.inSnapshot:
			s.inSnapshot = false
		case s.inSnapshot && cursor.seq == 0 && kind != conn.SSEEventSnapshot:
		case !s.inSnapshot && cursor.seq > s.cursor.seq && kind != conn.SSEEventSnapshot && kind != conn.SSEEventSnapshotEnd:
		default:
			t.Fatalf("invalid SSE sequence %q (%s) after %v", rawID, kind, s.cursor)
		}
		s.cursor = cursor
		data := s.field(t, "data: ")
		s.field(t, "")
		return serviceEvent{id: cursor.seq, kind: kind, data: []byte(data)}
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
