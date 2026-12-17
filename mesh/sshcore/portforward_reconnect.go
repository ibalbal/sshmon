package sshcore

import (
	"context"
	"errors"
	"fmt"
	"time"

	"golang.org/x/crypto/ssh"
)

// ForwardReconnectPolicy supplies backoff, stable-reset, sleep-pause, and
// wake/networkChanged signaling to ForwardManager (injected from mesh/conn.SessionLifecycle).
type ForwardReconnectPolicy struct {
	// BackoffDelay is required and returns the wait duration for a 1-based attempt.
	BackoffDelay func(attempt int) time.Duration
	// StableReset resets the backoff attempt counter once a connection stays
	// healthy for at least this positive duration.
	StableReset time.Duration
	// EnvState returns (sleeping, wakeSeq, envChangedCh). envChangedCh is
	// closed on each sleep/wake/networkChanged transition. Nil disables environment signals.
	EnvState func() (sleeping bool, wakeSeq uint64, ch <-chan struct{})
	// Now returns current time (default time.Now).
	Now func() time.Time
}

func (m *ForwardManager) now() time.Time {
	return m.reconnectPolicy.Now()
}

func (m *ForwardManager) backoffDelay(attempt int) time.Duration {
	return max(0, m.reconnectPolicy.BackoffDelay(attempt))
}

func (m *ForwardManager) envState() (sleeping bool, wakeSeq uint64, ch <-chan struct{}) {
	if m.reconnectPolicy.EnvState == nil {
		return false, 0, nil
	}
	return m.reconnectPolicy.EnvState()
}

// resetReconnectAttemptIfStableLocked resets sf.reconnectAttempt when the prior
// connection stayed healthy for at least StableReset. Caller must hold m.mu.
func (m *ForwardManager) resetReconnectAttemptIfStableLocked(sf *serverForwards, now time.Time) {
	if !sf.connectedAt.IsZero() && now.Sub(sf.connectedAt) >= m.reconnectPolicy.StableReset {
		sf.reconnectAttempt = 0
	}
}

// BackgroundDialOptions removes interactive prompts and the original
// business owner, and uses the background host key callback for recovery.
func BackgroundDialOptions(opts DialOptions) DialOptions {
	out := opts
	out.Broker = nil
	out.PromptSessionID = ""
	out.Owner = nil
	out.OnAuthDone = nil
	if out.BackgroundHostKeyCallback != nil {
		out.HostKeyCallback = out.BackgroundHostKeyCallback
		out.BackgroundHostKeyCallback = nil
	} else if opts.Broker != nil || opts.PromptSessionID != "" {
		out.HostKeyCallback = nil
	}
	return out
}

func (m *ForwardManager) watchServerConnection(sf *serverForwards, watched *PooledClient, gen uint64) {
	if watched == nil {
		return
	}
	select {
	case <-sf.ctx.Done():
		return
	case <-watched.Done():
	}

	m.mu.Lock()
	if !m.ownsRoute(sf) || sf.watchGen != gen {
		m.mu.Unlock()
		return
	}
	m.resetReconnectAttemptIfStableLocked(sf, m.now())
	sf.connectedAt = time.Time{}
	// Mark active rules as reconnecting while keeping local TCP/Unix listeners bound!
	hasRules := len(sf.entries) > 0
	for _, af := range sf.entries {
		if af.status().State == ForwardStateActive {
			af.setState(ForwardStateReconnecting, "SSH 连接已断开，正在自动重连…")
		}
	}
	if sf.pooled == watched {
		sf.pooled = nil
	}
	m.mu.Unlock()
	watched.Release()

	if !hasRules {
		return
	}

	_, seenWake, _ := m.envState()
	for {
		woken, ok := m.waitForwardBackoff(sf.ctx, 0, &seenWake)
		if !ok {
			return
		}

		m.mu.Lock()
		if !m.ownsRoute(sf) || sf.watchGen != gen {
			m.mu.Unlock()
			return
		}
		sf.reconnectAttempt++
		attempt := sf.reconnectAttempt
		m.mu.Unlock()

		delay := m.backoffDelay(attempt)
		if !woken {
			if _, ok := m.waitForwardBackoff(sf.ctx, delay, &seenWake); !ok {
				return
			}
		}

		m.mu.Lock()
		stillWatching := m.ownsRoute(sf) && sf.watchGen == gen
		m.mu.Unlock()
		if !stillWatching {
			return
		}

		// The route owns the provider wait. Each actual SSH dial has its own budget.
		_, err := m.ensureLiveClient(sf.ctx, sf)
		if err == nil || isForwardTerminalFailure(err) {
			return
		}
	}
}

func (m *ForwardManager) waitForwardBackoff(ctx context.Context, delay time.Duration, seenWake *uint64) (woken bool, ok bool) {
	for rem := delay; ; {
		if ctx.Err() != nil {
			return false, false
		}
		sleeping, wakeSeq, envCh := m.envState()
		if !sleeping && wakeSeq != *seenWake {
			*seenWake = wakeSeq
			return true, true
		}
		if !sleeping && rem <= 0 {
			return false, true
		}
		var timer *time.Timer
		var tc <-chan time.Time
		start := m.now()
		if !sleeping {
			timer = time.NewTimer(rem)
			tc = timer.C
		}
		select {
		case <-ctx.Done():
			stopForwardTimer(timer)
			return false, false
		case <-envCh:
			stopForwardTimer(timer)
			if !sleeping {
				if elapsed := m.now().Sub(start); elapsed > 0 {
					rem -= elapsed
				}
			}
		case <-tc:
			stillSleeping, curWake, _ := m.envState()
			if !stillSleeping {
				if curWake != *seenWake {
					*seenWake = curWake
					return true, true
				}
				return false, true
			}
			rem = 0
		}
	}
}

func stopForwardTimer(t *time.Timer) {
	if t != nil && !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
}

func isForwardAuthFailure(err error) bool {
	if errors.Is(err, ErrAuthFailed) || errors.Is(err, ErrAuthRequired) || errors.Is(err, ErrPassphraseRequired) {
		return true
	}
	var pmErr *ssh.PassphraseMissingError
	return errors.As(err, &pmErr)
}

func isForwardHostKeyFailure(err error) bool {
	return errors.Is(err, ErrHostTrustRejected) ||
		errors.Is(err, ErrHostKeyChanged) ||
		errors.Is(err, ErrHostKeyUnknown) ||
		errors.Is(err, ErrHostKeyRevoked)
}

func isForwardTerminalFailure(err error) bool {
	return isForwardAuthFailure(err) || isForwardHostKeyFailure(err)
}

func (m *ForwardManager) ensureLiveClient(ctx context.Context, sf *serverForwards) (SSHChannels, error) {
	m.mu.Lock()
	if !m.ownsRoute(sf) || ctx.Err() != nil {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	if sf.pooled != nil && sf.pooled.IsAlive() {
		c := sf.pooled.Client()
		m.mu.Unlock()
		return c, nil
	}
	if sf.reconnectErr != nil {
		err := sf.reconnectErr
		m.mu.Unlock()
		return nil, err
	}
	if sf.reconnecting {
		m.mu.Unlock()
		return nil, ErrNotConnected
	}
	sf.reconnecting = true
	recoverRoute := sf.recover
	startedGen := sf.watchGen
	m.mu.Unlock()

	var newPooled *PooledClient
	err := fmt.Errorf("%w: the forward route has no recovery right", ErrAuthRequired)
	if recoverRoute != nil {
		newPooled, err = recoverRoute(ctx)
	}

	m.mu.Lock()
	if !m.ownsRoute(sf) {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ErrNotConnected
	}
	sf.reconnecting = false
	if ctx.Err() != nil {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ctx.Err()
	}
	if sf.pooled.IsAlive() {
		client := sf.pooled.Client()
		m.mu.Unlock()
		newPooled.Release()
		return client, nil
	}
	if sf.watchGen != startedGen {
		m.mu.Unlock()
		newPooled.Release()
		return nil, ErrNotConnected
	}
	if err != nil {
		switch {
		case isForwardAuthFailure(err):
			sf.reconnectErr = err
			for _, af := range sf.entries {
				af.setState(ForwardStateAuthRequired, err.Error())
			}
		case isForwardHostKeyFailure(err):
			sf.reconnectErr = err
			for _, af := range sf.entries {
				af.setState(ForwardStateError, err.Error())
			}
		}
		m.mu.Unlock()
		return nil, err
	}
	now := m.now()
	m.resetReconnectAttemptIfStableLocked(sf, now)
	previous := sf.pooled
	sf.pooled = newPooled
	sf.connectedAt = now
	sf.watchGen++
	gen := sf.watchGen

	var remoteEntries []*activeForward
	for _, af := range sf.entries {
		if isRemoteBoundRule(af.rule) {
			remoteEntries = append(remoteEntries, af)
		} else {
			af.markActiveIfListening()
		}
	}
	m.mu.Unlock()
	previous.Release()

	client := newPooled.Client()
	for _, af := range remoteEntries {
		if af.isStopped() {
			continue
		}
		ln, bound, rerr := m.openRemoteListener(client, af.rule)
		if rerr != nil {
			af.setState(ForwardStateError, rerr.Error())
			continue
		}
		if af.swapRemoteListener(ln, bound) {
			go m.serveRemoteForward(af, ln)
		}
	}

	go m.watchServerConnection(sf, newPooled, gen)
	return client, nil
}
