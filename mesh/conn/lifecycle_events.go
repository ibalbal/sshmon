package conn

import (
	"slices"

	"sshmon/mesh/proto"
)

// PublishRoute records and broadcasts a normalized RouteInfo update for id.
func (l *SessionLifecycle) PublishRoute(id string, info RouteInfo) {
	l.mu.Lock()
	if !l.closed && id != "" {
		l.pubRouteLocked(id, l.ensureLocked(id), info)
	}
	l.mu.Unlock()
}

// Routes subscribes to RouteInfo updates for id, immediately replaying the latest route if present.
func (l *SessionLifecycle) Routes(id string) (<-chan RouteInfo, func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed || id == "" {
		return addSubLocked(l, nil, false, RouteInfo{})
	}
	r := l.ensureLocked(id)
	return addSubLocked(l, r.routeSubs, r.hasRoute, cloneRoute(r.lastRoute))
}

// PublishState records and broadcasts a StateEvent for ev.SessionID.
func (l *SessionLifecycle) PublishState(ev StateEvent) {
	l.mu.Lock()
	if !l.closed && ev.SessionID != "" {
		l.pubStateLocked(ev.SessionID, l.ensureLocked(ev.SessionID), ev)
	}
	l.mu.Unlock()
}

// States subscribes to StateEvent updates for id, immediately replaying the latest state if present.
func (l *SessionLifecycle) States(id string) (<-chan StateEvent, func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed || id == "" {
		return addSubLocked(l, nil, false, StateEvent{})
	}
	r := l.ensureLocked(id)
	return addSubLocked(l, r.stateSubs, r.hasState, cloneState(r.lastState))
}

type sessionEventObserver struct {
	route  func(RouteEvent)
	state  func(StateEvent)
	remove func(string)
}

// ObserveSessionEvents replays current routes and states, then observes routes,
// states, and unregistration in publication order. Callbacks run under the
// lifecycle lock and must return promptly without calling back into it. The
// return value stops observation.
func (l *SessionLifecycle) ObserveSessionEvents(onRoute func(RouteEvent), onState func(StateEvent), onRemove func(string)) func() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return func() {}
	}
	if l.observers == nil {
		l.observers = make(map[uint64]sessionEventObserver)
	}
	l.nextSub++
	id := l.nextSub
	l.observers[id] = sessionEventObserver{route: onRoute, state: onState, remove: onRemove}
	for sessionID, session := range l.sessions {
		if session.hasRoute {
			onRoute(RouteEvent{SessionID: sessionID, Route: cloneRoute(session.lastRoute)})
		}
		if session.hasState {
			onState(cloneState(session.lastState))
		}
	}
	return func() {
		l.mu.Lock()
		delete(l.observers, id)
		l.mu.Unlock()
	}
}

func (l *SessionLifecycle) pubRouteLocked(id string, r *lifecycleSession, info RouteInfo) {
	n := cloneRoute(info)
	if n.Engine == proto.EngineOpenSSH || n.Kind == proto.RouteLocal || n.RTTms < -1 {
		n.RTTms = -1
	}
	r.hasRoute, r.lastRoute = true, cloneRoute(n)
	sendSubs(r.routeSubs, n, cloneRoute)
	ev := RouteEvent{SessionID: id, Route: n}
	for _, observer := range l.observers {
		observer.route(cloneRouteEvent(ev))
	}
}

func (l *SessionLifecycle) pubStateLocked(id string, r *lifecycleSession, ev StateEvent) {
	ev.SessionID = id
	cp := cloneState(ev)
	r.hasState, r.lastState = true, cloneState(cp)
	sendSubs(r.stateSubs, cp, cloneState)
	l.broadcastStateLocked(cp)
}

func (l *SessionLifecycle) broadcastStateLocked(ev StateEvent) {
	for _, observer := range l.observers {
		observer.state(cloneState(ev))
	}
}

func addSubLocked[T any](l *SessionLifecycle, subs map[uint64]chan T, replay bool, latest T) (<-chan T, func()) {
	if l.closed || subs == nil {
		ch := make(chan T)
		close(ch)
		return ch, func() {}
	}
	ch := make(chan T, l.cfg.SubscriberBuffer)
	if replay {
		ch <- latest
	}
	l.nextSub++
	id := l.nextSub
	subs[id] = ch
	return ch, func() {
		l.mu.Lock()
		if c, ok := subs[id]; ok {
			delete(subs, id)
			close(c)
		}
		l.mu.Unlock()
	}
}

func sendSubs[T any](subs map[uint64]chan T, v T, clone func(T) T) {
	for id, ch := range subs {
		select {
		case ch <- clone(v):
		default:
			delete(subs, id)
			close(ch)
		}
	}
}

func closeSubs[T any](subs map[uint64]chan T) {
	for id, ch := range subs {
		delete(subs, id)
		close(ch)
	}
}

func cloneRoute(r RouteInfo) RouteInfo {
	r.Via = slices.Clone(r.Via)
	return r
}

func cloneRouteEvent(ev RouteEvent) RouteEvent {
	ev.Route = cloneRoute(ev.Route)
	return ev
}

func cloneState(ev StateEvent) StateEvent {
	if ev.Error != nil {
		e := *ev.Error
		ev.Error = &e
	}
	if ev.ExitCode != nil {
		c := *ev.ExitCode
		ev.ExitCode = &c
	}
	return ev
}
