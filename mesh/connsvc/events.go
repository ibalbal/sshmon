package connsvc

import (
	"cmp"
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
	mu          sync.Mutex
	closed      bool
	lastID      uint64
	replay      [conn.SSEReplayCapacity]serviceEvent
	prompts     map[string]serviceEvent
	sessions    map[string]sessionEvents
	subscribers map[*eventSubscriber]struct{}
	stopPrompt  func()
	stopSession func()
}

func newEventHub(broker *conn.Broker, lifecycle *conn.SessionLifecycle) *eventHub {
	h := &eventHub{
		prompts:     make(map[string]serviceEvent),
		sessions:    make(map[string]sessionEvents),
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

func (h *eventHub) subscribe(lastID uint64) ([]serviceEvent, *eventSubscriber) {
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return nil, nil
	}
	initial := h.initialEventsLocked(lastID)
	sub := &eventSubscriber{queue: make(chan serviceEvent, eventSubscriberCapacity), done: make(chan struct{})}
	h.subscribers[sub] = struct{}{}
	h.mu.Unlock()

	slices.SortFunc(initial, func(a, b serviceEvent) int { return cmp.Compare(a.id, b.id) })
	return initial, sub
}

func (h *eventHub) initialEventsLocked(lastID uint64) []serviceEvent {
	// An ID outside the ring has no complete replay suffix. Snapshot entries
	// retain their original IDs and are always followed by newer live events.
	if lastID > 0 && lastID <= h.lastID && h.lastID-lastID < uint64(len(h.replay)) {
		out := make([]serviceEvent, 0, h.lastID-lastID)
		for id := lastID; id < h.lastID; {
			id++
			out = append(out, h.replay[h.ringIndex(id)])
		}
		return out
	}
	out := make([]serviceEvent, 0, len(h.prompts)+2*len(h.sessions))
	for _, prompt := range h.prompts {
		out = append(out, prompt)
	}
	for _, session := range h.sessions {
		if session.route.id != 0 {
			out = append(out, session.route)
		}
		if session.state.id != 0 {
			out = append(out, session.state)
		}
	}
	return out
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
	for sub := range h.subscribers {
		h.disconnectLocked(sub)
	}
	clear(h.replay[:])
	clear(h.prompts)
	clear(h.sessions)
	h.mu.Unlock()

	// Observer callbacks acquire h.mu under their source lock.
	h.stopPrompt()
	h.stopSession()
}
