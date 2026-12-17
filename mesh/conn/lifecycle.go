package conn

import (
	"cmp"
	"context"
	"slices"
	"sync"
	"time"

	"sshmon/mesh/sshcore"
)

const (
	DefaultWakeSettle         = 2 * time.Second
	DefaultProbeTimeout       = 5 * time.Second
	DefaultProbeMaxFailures   = 2
	DefaultRecentOutputGrace  = 5 * time.Second
	LifecycleSubscriberBuffer = 64
)

// LifecycleConfig configures SessionLifecycle timers, buffers, clock, and environment hooks.
type LifecycleConfig struct {
	Policy                                                   ReconnectPolicy
	WakeSettle, ProbeTimeout, RecentOutputGrace, RTTInterval time.Duration // defaults: 2s, 5s, 5s, 10s
	ProbeMaxFailures, SubscriberBuffer                       int           // defaults: 2, 64
	Now                                                      func() time.Time
	OnSleep, OnWake, OnNetworkChanged                        func()
}

// SessionHooks binds per-session liveness probing and reconnection callbacks.
type SessionHooks struct {
	Probe           func(ctx context.Context) (rttMs int, err error) // nil disables probing (local/openssh)
	Reconnect       func(ctx context.Context) (RouteInfo, error)     // invoked per retry attempt
	OnNeedReconnect func(err error)                                  // called at ProbeMaxFailures
	FailOnProbeLoss bool                                             // one-shot streams cannot replay an interrupted operation
}

type lifecycleSession struct {
	registered, probing, hasRoute, hasState bool
	hooks                                   SessionHooks
	ctx                                     context.Context
	cancel                                  context.CancelFunc
	connectedAt, lastOutput                 time.Time
	probeFailures, attempt                  int
	connGen                                 uint64
	lastRoute                               RouteInfo
	lastState                               StateEvent
	nowCh                                   chan struct{}
	routeSubs                               map[uint64]chan RouteInfo
	stateSubs                               map[uint64]chan StateEvent
}

// SessionLifecycle implements Lifecycle with deterministic backoff, power/network probing, and route/state pubsub.
type SessionLifecycle struct {
	cfg                       LifecycleConfig
	policy                    ReconnectPolicy
	ctx                       context.Context
	cancel                    context.CancelFunc
	mu                        sync.Mutex
	closed, sleeping          bool
	envCh                     chan struct{}
	wakeSeq, wakeGen, nextSub uint64
	wakeTimer                 *time.Timer
	sessions                  map[string]*lifecycleSession
	observers                 map[uint64]sessionEventObserver
}

var _ Lifecycle = (*SessionLifecycle)(nil)

// NewLifecycle constructs a SessionLifecycle with frozen defaults applied.
func NewLifecycle(cfg LifecycleConfig) *SessionLifecycle {
	def := DefaultReconnectPolicy()
	backoff := slices.Clone(cfg.Policy.BackoffSeconds)
	if len(backoff) == 0 {
		backoff = def.BackoffSeconds
	}
	cfg.WakeSettle, cfg.ProbeTimeout = posOr(cfg.WakeSettle, DefaultWakeSettle), posOr(cfg.ProbeTimeout, DefaultProbeTimeout)
	cfg.RecentOutputGrace, cfg.RTTInterval = posOr(cfg.RecentOutputGrace, DefaultRecentOutputGrace), posOr(cfg.RTTInterval, RouteRTTRefreshInterval)
	cfg.ProbeMaxFailures, cfg.SubscriberBuffer = posOr(cfg.ProbeMaxFailures, DefaultProbeMaxFailures), posOr(cfg.SubscriberBuffer, LifecycleSubscriberBuffer)
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &SessionLifecycle{
		cfg: cfg, ctx: ctx, cancel: cancel, envCh: make(chan struct{}),
		policy:   ReconnectPolicy{BackoffSeconds: backoff, StableResetSeconds: posOr(cfg.Policy.StableResetSeconds, def.StableResetSeconds)},
		sessions: map[string]*lifecycleSession{},
	}
}

func (l *SessionLifecycle) Policy() ReconnectPolicy {
	return ReconnectPolicy{BackoffSeconds: slices.Clone(l.policy.BackoffSeconds), StableResetSeconds: l.policy.StableResetSeconds}
}
func (l *SessionLifecycle) BackoffDelay(attempt int) time.Duration {
	s := l.policy.BackoffSeconds
	return time.Duration(posOr(s[max(0, min(attempt-1, len(s)-1))], 1)) * time.Second
}
func (l *SessionLifecycle) IsSleeping() bool { l.mu.Lock(); defer l.mu.Unlock(); return l.sleeping }

// IsConnected reports whether session id is currently tracked in SessionStateConnected.
func (l *SessionLifecycle) IsConnected(id string) bool {
	if l == nil || id == "" {
		return false
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return false
	}
	r, ok := l.sessions[id]
	return ok && r.lastState.State == SessionStateConnected
}
func (l *SessionLifecycle) ShouldResetBackoff(d time.Duration) bool {
	return d >= l.policy.StableResetDuration()
}

// EnvState reports whether the host is sleeping, the monotonic wake/networkChanged
// sequence counter, and a channel closed on the next environment transition.
func (l *SessionLifecycle) EnvState() (sleeping bool, wakeSeq uint64, ch <-chan struct{}) {
	if l == nil {
		return false, 0, nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.sleeping, l.wakeSeq, l.envCh
}

// ForwardReconnectPolicy adapts this Lifecycle to sshcore.ForwardManager without an import cycle.
func (l *SessionLifecycle) ForwardReconnectPolicy() sshcore.ForwardReconnectPolicy {
	if l == nil {
		return sshcore.ForwardReconnectPolicy{}
	}
	return sshcore.ForwardReconnectPolicy{
		BackoffDelay: l.BackoffDelay,
		StableReset:  l.policy.StableResetDuration(),
		EnvState:     l.EnvState,
		Now:          l.cfg.Now,
	}
}

// NotifyEnvironment processes host sleep, wake, and network transition notifications.
func (l *SessionLifecycle) NotifyEnvironment(ev EnvEvent) {
	var hook func()
	l.mu.Lock()
	if !l.closed && ev.Valid() {
		l.stopWakeLocked()
		switch ev {
		case EnvSleep:
			l.sleeping, hook = true, l.cfg.OnSleep
			close(l.envCh)
			l.envCh = make(chan struct{})
		case EnvWake:
			l.sleeping, l.wakeSeq, hook = false, l.wakeSeq+1, l.cfg.OnWake
			close(l.envCh)
			l.envCh = make(chan struct{})
			gen := l.wakeGen
			l.wakeTimer = time.AfterFunc(l.cfg.WakeSettle, func() {
				l.mu.Lock()
				if !l.closed && !l.sleeping && l.wakeGen == gen {
					l.wakeTimer = nil
					l.spawnProbesLocked()
				}
				l.mu.Unlock()
			})
		case EnvNetworkChanged:
			hook = l.cfg.OnNetworkChanged
			if !l.sleeping {
				l.wakeSeq++
				close(l.envCh)
				l.envCh = make(chan struct{})
				l.spawnProbesLocked()
			}
		}
	}
	l.mu.Unlock()
	if hook != nil {
		hook()
	}
}
func (l *SessionLifecycle) RegisterSession(id string, hooks SessionHooks) {
	l.mu.Lock()
	if !l.closed && id != "" {
		r := l.ensureLocked(id)
		r.registered, r.hooks = true, hooks
	}
	l.mu.Unlock()
}
func (l *SessionLifecycle) UnregisterSession(id string) {
	l.mu.Lock()
	if r, ok := l.sessions[id]; ok {
		l.dropLocked(id, r)
	}
	l.mu.Unlock()
}
func (l *SessionLifecycle) RecordOutput(id string) {
	l.mu.Lock()
	if r, ok := l.sessions[id]; ok && !l.closed {
		r.lastOutput, r.probeFailures = l.cfg.Now(), 0
	}
	l.mu.Unlock()
}
func (l *SessionLifecycle) MarkConnected(id string, route RouteInfo) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.closed && id != "" {
		l.markConnectedLocked(id, l.ensureLocked(id), route)
	}
}

func (l *SessionLifecycle) markConnectedLocked(id string, r *lifecycleSession, route RouteInfo) {
	now := l.cfg.Now()
	r.connectedAt, r.lastOutput, r.probeFailures, r.connGen = now, now, 0, r.connGen+1
	l.pubRouteLocked(id, r, route)
	l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateConnected})
}

func (l *SessionLifecycle) ReconnectNow(id string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	r, ok := l.sessions[id]
	if l.closed || !ok {
		return false
	}
	select {
	case r.nowCh <- struct{}{}:
	default:
	}
	return true
}

// ProbeSession runs one coalesced liveness probe (default 5s timeout) against sessionID.
func (l *SessionLifecycle) ProbeSession(ctx context.Context, sessionID string) (bool, error) {
	ctx = cmp.Or(ctx, l.ctx)
	l.mu.Lock()
	r, ok := l.sessions[sessionID]
	if l.closed || l.sleeping || !ok || !r.registered || r.hooks.Probe == nil || r.lastState.State != SessionStateConnected || r.probing {
		l.mu.Unlock()
		return false, nil
	}
	if !r.lastOutput.IsZero() && l.cfg.Now().Sub(r.lastOutput) < l.cfg.RecentOutputGrace {
		r.probeFailures = 0
		l.mu.Unlock()
		return false, nil
	}
	r.probing = true
	gen, probeFn, sCtx := r.connGen, r.hooks.Probe, r.ctx
	l.mu.Unlock()
	pCtx, cancel := context.WithTimeout(ctx, l.cfg.ProbeTimeout)
	stop := context.AfterFunc(sCtx, cancel)
	rttMs, err := probeFn(pCtx)
	stop()
	cancel()
	var onNeed func(error)
	l.mu.Lock()
	r.probing = false
	if !l.closed && !l.sleeping && sCtx.Err() == nil && r.connGen == gen && r.lastState.State == SessionStateConnected {
		if err == nil {
			now := l.cfg.Now()
			r.probeFailures, r.lastOutput = 0, now
			if r.hasRoute {
				u := cloneRoute(r.lastRoute)
				u.ObservedAt = now
				if rttMs >= -1 {
					u.RTTms = rttMs
				}
				l.pubRouteLocked(sessionID, r, u)
			}
		} else if ctx.Err() == nil && r.probeFailures+1 >= l.cfg.ProbeMaxFailures {
			r.probeFailures = 0
			apiErr := ToAPIError(err, StageChannel)
			ev := StateEvent{SessionID: sessionID, State: SessionStateFailed, Error: &apiErr}
			if ShouldRetry(err) {
				onNeed = r.hooks.OnNeedReconnect
				if !r.hooks.FailOnProbeLoss {
					ev.State, ev.Attempt, ev.RetryInSeconds = SessionStateReconnecting, 1, ceilSec(l.BackoffDelay(1))
				}
			}
			l.pubStateLocked(sessionID, r, ev)
		} else if ctx.Err() == nil {
			r.probeFailures++
		}
	}
	l.mu.Unlock()
	if onNeed != nil {
		onNeed(err)
	}
	return true, err
}

func (l *SessionLifecycle) CloseSession(id string, exitCode *int) {
	l.mu.Lock()
	if !l.closed && id != "" {
		ev := StateEvent{SessionID: id, State: SessionStateClosed, ExitCode: exitCode}
		r, ok := l.sessions[id]
		ev = cloneState(ev)
		l.broadcastStateLocked(ev)
		if ok {
			sendSubs(r.stateSubs, ev, cloneState)
			l.dropLocked(id, r)
		}
	}
	l.mu.Unlock()
}
func (l *SessionLifecycle) RunRTTRefresh(ctx context.Context, id string) {
	l.mu.Lock()
	r, ok := l.sessions[id]
	closed := l.closed
	l.mu.Unlock()
	if closed || !ok {
		return
	}
	runCtx, cancel := context.WithCancel(cmp.Or(ctx, l.ctx))
	stop := context.AfterFunc(r.ctx, cancel)
	defer func() { stop(); cancel() }()
	t := time.NewTicker(l.cfg.RTTInterval)
	defer t.Stop()
	for {
		select {
		case <-runCtx.Done():
			return
		case <-t.C:
			_, _ = l.ProbeSession(runCtx, id)
		}
	}
}
func (l *SessionLifecycle) Close() {
	l.mu.Lock()
	if !l.closed {
		l.closed = true
		l.stopWakeLocked()
		for id, r := range l.sessions {
			l.dropLocked(id, r)
		}
		clear(l.observers)
		l.cancel()
	}
	l.mu.Unlock()
}

// FailSession reports failure once for a session that still exists.
func (l *SessionLifecycle) FailSession(id string, err APIError) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if r := l.sessions[id]; r != nil && r.lastState.State != SessionStateFailed {
		l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateFailed, Error: &err})
	}
}

func (l *SessionLifecycle) dropLocked(id string, r *lifecycleSession) {
	delete(l.sessions, id)
	for _, observer := range l.observers {
		observer.remove(id)
	}
	r.cancel()
	closeSubs(r.routeSubs)
	closeSubs(r.stateSubs)
}
func (l *SessionLifecycle) stopWakeLocked() {
	l.wakeGen++
	if l.wakeTimer != nil {
		l.wakeTimer.Stop()
		l.wakeTimer = nil
	}
}
func (l *SessionLifecycle) spawnProbesLocked() {
	for id, r := range l.sessions {
		if r.registered && r.hooks.Probe != nil && r.lastState.State == SessionStateConnected {
			go l.ProbeSession(l.ctx, id)
		}
	}
}
func (l *SessionLifecycle) ensureLocked(id string) *lifecycleSession {
	if r, ok := l.sessions[id]; ok {
		return r
	}
	sCtx, sCancel := context.WithCancel(l.ctx)
	r := &lifecycleSession{ctx: sCtx, cancel: sCancel, nowCh: make(chan struct{}, 1), routeSubs: map[uint64]chan RouteInfo{}, stateSubs: map[uint64]chan StateEvent{}}
	l.sessions[id] = r
	return r
}
func posOr[T ~int | ~int64](v, d T) T {
	if v > 0 {
		return v
	}
	return d
}
