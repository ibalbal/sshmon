package conn

import (
	"cmp"
	"context"
	"fmt"
	"time"
)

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
	l.mu.Lock()
	r := l.sessions[sessionID]
	if l.closed || r == nil {
		l.mu.Unlock()
		return context.Canceled
	}
	if !ShouldRetry(initialErr) {
		l.pubReconnectFailureLocked(sessionID, r, initialErr)
		l.mu.Unlock()
		return initialErr
	}
	if !r.registered || r.hooks.Reconnect == nil {
		l.mu.Unlock()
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
		delay, ok := l.publishReconnectAttempt(sessionID, r, apiErr)
		if !ok {
			return context.Canceled
		}
		if !woken {
			if _, err := l.waitBackoff(runCtx, delay, &seenWake, nowCh); err != nil {
				return err
			}
		}
		if runCtx.Err() != nil || !l.publishReconnectConnecting(sessionID, r) {
			return context.Canceled
		}
		route, recErr := recFn(runCtx)
		if runCtx.Err() != nil {
			return runCtx.Err()
		}
		if recErr == nil {
			l.mu.Lock()
			defer l.mu.Unlock()
			if l.sessions[sessionID] != r {
				return context.Canceled
			}
			l.markConnectedLocked(sessionID, r, route)
			return nil
		}
		if !ShouldRetry(recErr) {
			l.mu.Lock()
			if l.sessions[sessionID] == r {
				l.pubReconnectFailureLocked(sessionID, r, recErr)
			}
			l.mu.Unlock()
			return recErr
		}
		apiErr = ToAPIError(recErr, "")
	}
}

func (l *SessionLifecycle) publishReconnectConnecting(id string, r *lifecycleSession) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.sessions[id] != r {
		return false
	}
	l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateConnecting})
	return true
}

func (l *SessionLifecycle) pubReconnectFailureLocked(id string, r *lifecycleSession, cause error) {
	err := ToAPIError(cause, "")
	l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateFailed, Error: &err})
}

func (l *SessionLifecycle) publishReconnectAttempt(id string, r *lifecycleSession, err APIError) (time.Duration, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.sessions[id] != r {
		return 0, false
	}
	r.attempt++
	delay := l.BackoffDelay(r.attempt)
	if r.lastState.State != SessionStateReconnecting || r.lastState.Attempt != r.attempt {
		l.pubStateLocked(id, r, StateEvent{SessionID: id, State: SessionStateReconnecting, Error: &err, Attempt: r.attempt, RetryInSeconds: ceilSec(delay)})
	}
	return delay, true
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
