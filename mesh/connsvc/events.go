package connsvc

import (
	"cmp"
	"crypto/rand"
	"encoding/json"
	"slices"
	"sync"

	"sshmon/mesh/conn"
)

// eventSubscriberCapacity matches the replay ring so a burst while a reconnecting client is
// still writing its replay or snapshot does not immediately disconnect it.
const eventSubscriberCapacity = conn.SSEReplayCapacity

type serviceEvent struct {
	id   uint64
	kind conn.SSEEventType
	data []byte
}

type sessionEvents struct {
	route serviceEvent
	state serviceEvent
}

type eventSubscriber struct {
	queue chan serviceEvent
	done  chan struct{}
}

type eventHub struct {
	mu                   sync.Mutex
	closed               bool
	epoch                string
	boundary             []byte
	lastID               uint64
	daemonStatusRevision uint64
	daemonStatusChanged  chan struct{}
	replay               [conn.SSEReplayCapacity]serviceEvent
	prompts              map[string]serviceEvent
	sessions             map[string]sessionEvents
	ptys                 map[string]serviceEvent
	subscribers          map[*eventSubscriber]struct{}
	stopPrompt           func()
	stopSession          func()
}

func newEventHub(broker *conn.Broker, lifecycle *conn.SessionLifecycle) *eventHub {
	epoch := rand.Text()
	boundary, _ := json.Marshal(conn.SnapshotBoundary{Epoch: epoch})
	h := &eventHub{
		epoch:       epoch,
		boundary:    boundary,
		prompts:     make(map[string]serviceEvent),
		sessions:    make(map[string]sessionEvents),
		ptys:        make(map[string]serviceEvent),
		subscribers: make(map[*eventSubscriber]struct{}),
	}
	h.stopPrompt = broker.ObservePromptEvents(h.publishPrompt, h.publishPromptClosed)
	h.stopSession = lifecycle.ObserveSessionEvents(h.publishRoute, h.publishState, h.removeSession)
	return h
}

func (h *eventHub) publishPrompt(p conn.Prompt, pending bool) {
	var key string
	if pending {
		key = p.PromptID
	}
	h.publish(conn.SSEEventPrompt, key, p.SessionID, p, false)
}

func (h *eventHub) publishPromptClosed(ev conn.PromptClosedEvent) {
	h.publish(conn.SSEEventPromptClosed, ev.PromptID, ev.SessionID, ev, false)
}

func (h *eventHub) publishPTY(info conn.PTYSessionInfo, removed bool) {
	if removed {
		h.publish(conn.SSEEventPTYSessionRemoved, "", info.PTYSessionID, conn.PTYSessionRemoved{PTYSessionID: info.PTYSessionID}, false)
		return
	}
	h.publish(conn.SSEEventPTYSession, "", info.PTYSessionID, info, false)
}

func (h *eventHub) publishRoute(ev conn.RouteEvent) {
	h.publish(conn.SSEEventRoute, "", ev.SessionID, ev, false)
}

func (h *eventHub) publishState(ev conn.StateEvent) {
	if ev.Error != nil {
		sanitized := conn.ToAPIError(*ev.Error, "")
		ev.Error = &sanitized
	}
	h.publish(conn.SSEEventState, "", ev.SessionID, ev, ev.State == conn.SessionStateClosed)
}

func (h *eventHub) publish(kind conn.SSEEventType, promptID, sessionID string, payload any, sessionClosed bool) {
	if sessionID == "" {
		return
	}
	data, err := json.Marshal(payload)
	if err != nil {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return
	}
	h.publishLocked(kind, data, promptID, sessionID, sessionClosed)
}

// DaemonStatusChanged closes on the next host status invalidation. Subscribe
// before reading the directory so a concurrent refresh cannot be missed.
// A nil channel means the service has shut down.
func (s *Service) DaemonStatusChanged() <-chan struct{} {
	h := s.events
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.closed && h.daemonStatusChanged == nil {
		h.daemonStatusChanged = make(chan struct{})
	}
	return h.daemonStatusChanged
}

// PublishDaemonStatus records a host status invalidation on the shared SSE stream.
func (s *Service) PublishDaemonStatus() {
	h := s.events
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return
	}
	h.daemonStatusRevision++
	if h.daemonStatusChanged != nil {
		close(h.daemonStatusChanged)
		h.daemonStatusChanged = nil
	}
	data, _ := json.Marshal(conn.DaemonStatusEvent{Revision: h.daemonStatusRevision})
	h.publishLocked(conn.SSEEventDaemonStatus, data, "", "", false)
}

func (h *eventHub) publishLocked(kind conn.SSEEventType, data []byte, promptID, sessionID string, sessionClosed bool) {
	h.lastID++
	ev := serviceEvent{id: h.lastID, kind: kind, data: data}
	h.replay[h.ringIndex(ev.id)] = ev
	h.updateSnapshotLocked(ev, promptID, sessionID, sessionClosed)
	for sub := range h.subscribers {
		select {
		case sub.queue <- ev:
		default:
			h.disconnectLocked(sub)
		}
	}
}

func (h *eventHub) updateSnapshotLocked(ev serviceEvent, promptID, sessionID string, sessionClosed bool) {
	switch ev.kind {
	case conn.SSEEventPTYSession:
		h.ptys[sessionID] = ev
	case conn.SSEEventPTYSessionRemoved:
		delete(h.ptys, sessionID)
	case conn.SSEEventPrompt:
		if promptID != "" {
			h.prompts[promptID] = ev
		}
	case conn.SSEEventPromptClosed:
		delete(h.prompts, promptID)
	case conn.SSEEventRoute:
		current := h.sessions[sessionID]
		current.route = ev
		h.sessions[sessionID] = current
	case conn.SSEEventState:
		if sessionClosed {
			delete(h.sessions, sessionID)
			return
		}
		current := h.sessions[sessionID]
		current.state = ev
		h.sessions[sessionID] = current
	}
}

func (h *eventHub) removeSession(id string) {
	h.mu.Lock()
	delete(h.sessions, id)
	h.mu.Unlock()
}

func (h *eventHub) subscribe(cursor eventCursor) ([]serviceEvent, *eventSubscriber) {
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return nil, nil
	}
	initial := h.initialEventsLocked(cursor)
	sub := &eventSubscriber{queue: make(chan serviceEvent, eventSubscriberCapacity), done: make(chan struct{})}
	h.subscribers[sub] = struct{}{}
	h.mu.Unlock()

	if len(initial) > 0 && initial[0].kind == conn.SSEEventSnapshot {
		entries := initial[1 : len(initial)-1]
		slices.SortFunc(entries, func(a, b serviceEvent) int { return cmp.Compare(a.id, b.id) })
		// An interrupted snapshot cannot resume from a partial view. Only
		// snapshotEnd supplies a replayable cursor for the captured state.
		for i := range entries {
			entries[i].id = 0
		}
	}
	return initial, sub
}

func (h *eventHub) initialEventsLocked(cursor eventCursor) []serviceEvent {
	lastID := cursor.seq
	if cursor.epoch == h.epoch && lastID > 0 && lastID <= h.lastID && h.lastID-lastID < uint64(len(h.replay)) {
		out := make([]serviceEvent, 0, h.lastID-lastID)
		for id := lastID; id < h.lastID; {
			id++
			out = append(out, h.replay[h.ringIndex(id)])
		}
		return out
	}
	out := make([]serviceEvent, 0, 2+len(h.prompts)+2*len(h.sessions))
	out = append(out, serviceEvent{kind: conn.SSEEventSnapshot, data: h.boundary})
	for _, prompt := range h.prompts {
		out = append(out, prompt)
	}
	for _, info := range h.ptys {
		out = append(out, info)
	}
	for _, session := range h.sessions {
		if session.route.id != 0 {
			out = append(out, session.route)
		}
		if session.state.id != 0 {
			out = append(out, session.state)
		}
	}
	return append(out, serviceEvent{id: h.lastID, kind: conn.SSEEventSnapshotEnd, data: h.boundary})
}

func (h *eventHub) ringIndex(id uint64) int {
	return int((id - 1) % uint64(len(h.replay)))
}

func (h *eventHub) disconnect(sub *eventSubscriber) {
	h.mu.Lock()
	h.disconnectLocked(sub)
	h.mu.Unlock()
}

func (h *eventHub) disconnectLocked(sub *eventSubscriber) {
	if _, ok := h.subscribers[sub]; ok {
		delete(h.subscribers, sub)
		close(sub.done)
	}
}

func (h *eventHub) Close() {
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return
	}
	h.closed = true
	if h.daemonStatusChanged != nil {
		close(h.daemonStatusChanged)
		h.daemonStatusChanged = nil
	}
	for sub := range h.subscribers {
		h.disconnectLocked(sub)
	}
	clear(h.replay[:])
	clear(h.prompts)
	clear(h.sessions)
	clear(h.ptys)
	h.mu.Unlock()

	// Observer callbacks acquire h.mu under their source lock.
	h.stopPrompt()
	h.stopSession()
}
