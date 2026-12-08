package conn

import (
	"cmp"
	"context"
	"fmt"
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
	allRouteSubs              map[uint64]chan RouteEvent
	allStateSubs              map[uint64]chan StateEvent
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
		sessions: map[string]*lifecycleSession{}, allRouteSubs: map[uint64]chan RouteEvent{}, allStateSubs: map[uint64]chan StateEvent{},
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
	if !l.closed && id != "" {
		r, now := l.ensureLocked(id), l.cfg.Now()
		r.connectedAt, r.lastOutput, r.probeFailures, r.connGen = now, now, 0, r.connGen+1
		l.pubRouteLocked(id, r, route)
		l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateConnected})
	}
	l.mu.Unlock()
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
				ev.State, ev.Attempt, ev.RetryInSeconds = SessionStateReconnecting, 1, ceilSec(l.BackoffDelay(1))
				onNeed = r.hooks.OnNeedReconnect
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

// RunReconnect executes the deterministic backoff reconnect loop for sessionID.
func (l *SessionLifecycle) RunReconnect(ctx context.Context, sessionID string, initialErr error, exitCode *int) error {
	if exitCode != nil && *exitCode == 0 {
		l.CloseSession(sessionID, exitCode)
		return nil
	}
	if initialErr == nil && exitCode == nil {
		return nil
	}
	if initialErr == nil {
		initialErr = fmt.Errorf("remote process exited with code %d", *exitCode)
	}
	if !ShouldRetry(initialErr) {
		return l.emitFailed(sessionID, initialErr)
	}
	l.mu.Lock()
	r, ok := l.sessions[sessionID]
	if l.closed || !ok || !r.registered || r.hooks.Reconnect == nil {
		closed := l.closed
		l.mu.Unlock()
		if closed {
			return context.Canceled
		}
		return fmt.Errorf("session %q has no reconnect hook", sessionID)
	}
	if !r.connectedAt.IsZero() && l.ShouldResetBackoff(l.cfg.Now().Sub(r.connectedAt)) {
		r.attempt = 0
	}
	r.connectedAt, r.probeFailures = time.Time{}, 0
	recFn, nowCh, sCtx, seenWake := r.hooks.Reconnect, r.nowCh, r.ctx, l.wakeSeq
	l.mu.Unlock()
	runCtx, cancel := context.WithCancel(cmp.Or(ctx, l.ctx))
	stop := context.AfterFunc(sCtx, cancel)
	defer func() { stop(); cancel() }()
	for apiErr := ToAPIError(initialErr, ""); ; {
		woken, err := l.waitBackoff(runCtx, 0, &seenWake, nowCh)
		if err != nil {
			return err
		}
		l.mu.Lock()
		r.attempt++
		attempt := r.attempt
		l.mu.Unlock()
		delay := l.BackoffDelay(attempt)
		l.PublishState(StateEvent{SessionID: sessionID, State: SessionStateReconnecting, Error: &apiErr, Attempt: attempt, RetryInSeconds: ceilSec(delay)})
		if !woken {
			if _, err := l.waitBackoff(runCtx, delay, &seenWake, nowCh); err != nil {
				return err
			}
		}
		l.PublishState(StateEvent{SessionID: sessionID, State: SessionStateConnecting})
		route, recErr := recFn(runCtx)
		if recErr == nil {
			l.MarkConnected(sessionID, route)
			return nil
		}
		if runCtx.Err() != nil {
			return runCtx.Err()
		}
		if !ShouldRetry(recErr) {
			return l.emitFailed(sessionID, recErr)
		}
		apiErr = ToAPIError(recErr, "")
	}
}
func (l *SessionLifecycle) CloseSession(id string, exitCode *int) {
	l.mu.Lock()
	if !l.closed && id != "" {
		ev := cloneState(StateEvent{SessionID: id, State: SessionStateClosed, ExitCode: exitCode})
		sendSubs(l.allStateSubs, ev, cloneState)
		if r, ok := l.sessions[id]; ok {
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
		closeSubs(l.allRouteSubs)
		closeSubs(l.allStateSubs)
		l.cancel()
	}
	l.mu.Unlock()
}
func (l *SessionLifecycle) emitFailed(id string, err error) error {
	e := ToAPIError(err, "")
	l.PublishState(StateEvent{SessionID: id, State: SessionStateFailed, Error: &e})
	return err
}
func (l *SessionLifecycle) dropLocked(id string, r *lifecycleSession) {
	delete(l.sessions, id)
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
func (l *SessionLifecycle) waitBackoff(ctx context.Context, delay time.Duration, seenWake *uint64, nowCh <-chan struct{}) (bool, error) {
	for rem := delay; ; {
		if err := ctx.Err(); err != nil {
			return false, err
		}
		l.mu.Lock()
		sleeping, wakeSeq, envCh := l.sleeping, l.wakeSeq, l.envCh
		l.mu.Unlock()
		if !sleeping && wakeSeq != *seenWake {
			*seenWake = wakeSeq
			return true, nil
		}
		if !sleeping && rem <= 0 {
			return false, nil
		}
		var timer *time.Timer
		var tc <-chan time.Time
		start := l.cfg.Now()
		if !sleeping {
			timer = time.NewTimer(rem)
			tc = timer.C
		}
		select {
		case <-ctx.Done():
			stopTimer(timer)
			return false, ctx.Err()
		case <-nowCh:
			stopTimer(timer)
			return true, nil
		case <-envCh:
			stopTimer(timer)
			if !sleeping {
				rem -= max(0, l.cfg.Now().Sub(start))
			}
		case <-tc:
			if !l.IsSleeping() {
				return false, nil
			}
			rem = 0
		}
	}
}
func ceilSec(d time.Duration) int { return max(1, int((d+time.Second-1)/time.Second)) }
func stopTimer(t *time.Timer) {
	if t != nil {
		t.Stop()
	}
}
func posOr[T ~int | ~int64](v, d T) T {
	if v > 0 {
		return v
	}
	return d
}
