package conn

import (
	"cmp"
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

// SubscribeAllRoutes subscribes to live RouteEvent broadcasts across all sessions (for SSE).
func (l *SessionLifecycle) SubscribeAllRoutes() (<-chan RouteEvent, func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return addSubLocked(l, l.allRouteSubs, false, RouteEvent{})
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

// SubscribeAllStates subscribes to live StateEvent broadcasts across all sessions (for SSE).
func (l *SessionLifecycle) SubscribeAllStates() (<-chan StateEvent, func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return addSubLocked(l, l.allStateSubs, false, StateEvent{})
}

// ActiveStates returns a sorted snapshot of current states for all non-closed sessions.
func (l *SessionLifecycle) ActiveStates() []StateEvent {
	l.mu.Lock()
	out := make([]StateEvent, 0, len(l.sessions))
	for _, r := range l.sessions {
		if r.hasState && r.lastState.State != SessionStateClosed {
			out = append(out, cloneState(r.lastState))
		}
	}
	l.mu.Unlock()
	slices.SortFunc(out, func(a, b StateEvent) int { return cmp.Compare(a.SessionID, b.SessionID) })
	return out
}

func (l *SessionLifecycle) pubRouteLocked(id string, r *lifecycleSession, info RouteInfo) {
	n := cloneRoute(info)
	if n.Engine == proto.EngineOpenSSH || n.Kind == proto.RouteLocal || n.RTTms < -1 {
		n.RTTms = -1
	}
	r.hasRoute, r.lastRoute = true, cloneRoute(n)
	sendSubs(r.routeSubs, n, cloneRoute)
	sendSubs(l.allRouteSubs, RouteEvent{SessionID: id, Route: n}, func(e RouteEvent) RouteEvent {
		e.Route = cloneRoute(e.Route)
		return e
	})
}

func (l *SessionLifecycle) pubStateLocked(id string, r *lifecycleSession, ev StateEvent) {
	ev.SessionID = id
	cp := cloneState(ev)
	r.hasState, r.lastState = true, cloneState(cp)
	sendSubs(r.stateSubs, cp, cloneState)
	sendSubs(l.allStateSubs, cp, cloneState)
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
