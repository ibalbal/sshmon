package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"
)

// attemptState is the AuthAttempt state machine (P2-11 B.14):
//
//	Created → Resolving → Authenticating → Authenticated → Committed
//	any uncommitted state → Aborted (terminal; first reason wins)
type attemptState int

const (
	attemptCreated attemptState = iota
	attemptResolving
	attemptAuthenticating
	attemptAuthenticated
	attemptCommitted
	attemptAborted
)

// ErrAttemptAborted marks operations refused because their AuthAttempt ended.
var ErrAttemptAborted = errors.New("SSH authentication attempt aborted")

// authAttempt governs one real SSH authentication: the target and every hop
// that needs a new authentication, all signers, agent I/O, prompts and the
// handshake connections. Abort is irreversible and synchronous: once it
// returns, the handshake connections are closed and sealed so no further
// authentication packet can be written.
type authAttempt struct {
	mu      sync.Mutex
	state   attemptState
	reason  error
	ctx     context.Context
	cancel  context.CancelFunc
	stop    func() bool
	closers []func()
}

// newAuthAttempt publishes the parent-cancellation handler under the
// lifecycle lock, so the handler (which takes the same lock in abort) can
// never observe a half-initialized attempt. An attempt created from an
// already-ended parent is aborted before it is returned (P1-2).
func newAuthAttempt(parent context.Context) *authAttempt {
	ctx, cancel := context.WithCancel(parent)
	a := &authAttempt{ctx: ctx, cancel: cancel}
	a.mu.Lock()
	a.stop = context.AfterFunc(parent, func() { a.abort(parent.Err()) })
	a.mu.Unlock()
	if err := parent.Err(); err != nil {
		a.abort(err)
	}
	return a
}

// context is cancelled on abort; prompts and agent I/O use it.
func (a *authAttempt) context() context.Context {
	if a == nil {
		return context.Background()
	}
	return a.ctx
}

// check returns the abort reason, or nil while the attempt may proceed.
func (a *authAttempt) check() error {
	if a == nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.state == attemptAborted {
		return a.reason
	}
	return nil
}

// advance moves forward along the state machine; it never leaves Aborted.
func (a *authAttempt) advance(to attemptState) error {
	if a == nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.state == attemptAborted {
		return a.reason
	}
	if to > a.state && to < attemptCommitted {
		a.state = to
	}
	return nil
}

// abort records the first reason and tears the attempt down in the fixed
// order: state → cancel prompts/agent I/O → close connections. It reports
// whether this call performed the transition. A committed attempt cannot abort.
func (a *authAttempt) abort(reason error) bool {
	if a == nil {
		return false
	}
	if reason == nil {
		reason = ErrAttemptAborted
	}
	a.mu.Lock()
	if a.state == attemptAborted || a.state == attemptCommitted {
		a.mu.Unlock()
		return false
	}
	a.state, a.reason = attemptAborted, reason
	closers, stop := a.closers, a.stop
	a.closers = nil
	a.mu.Unlock()
	stop()
	a.cancel()
	for i := len(closers) - 1; i >= 0; i-- {
		closers[i]()
	}
	return true
}

// onAbort registers fn to run on abort (immediately when already aborted).
// Closers registered on a committed attempt are dropped: they guard only the
// authentication phase.
func (a *authAttempt) onAbort(fn func()) {
	if a == nil || fn == nil {
		return
	}
	a.mu.Lock()
	switch a.state {
	case attemptAborted:
		a.mu.Unlock()
		fn()
		return
	case attemptCommitted:
		a.mu.Unlock()
		return
	}
	a.closers = append(a.closers, fn)
	a.mu.Unlock()
}

// commit atomically runs publish while the attempt is still Authenticated and
// marks it Committed. If the attempt was aborted, or publish fails, nothing is
// committed and the attempt ends Aborted.
func (a *authAttempt) commit(publish func() error) error {
	a.mu.Lock()
	if a.state == attemptAborted {
		reason := a.reason
		a.mu.Unlock()
		return reason
	}
	if a.state != attemptAuthenticated {
		a.mu.Unlock()
		return fmt.Errorf("%w: commit before authentication", ErrAttemptAborted)
	}
	if publish != nil {
		if err := publish(); err != nil {
			a.mu.Unlock()
			a.abort(err)
			return err
		}
	}
	a.state = attemptCommitted
	a.closers = nil
	stop := a.stop
	a.mu.Unlock()
	stop()
	a.cancel()
	return nil
}

// release finishes an attempt that was not committed (failure paths).
func (a *authAttempt) release(err error) {
	if a == nil {
		return
	}
	if err == nil {
		err = ErrAttemptAborted
	}
	a.abort(err)
}

// gate wraps a handshake connection. After abort every Write fails without
// writing and the underlying connection is closed, so x/crypto cannot send a
// fallback authentication request (client_auth.go:72–114, 549–555).
func (a *authAttempt) gate(c net.Conn) net.Conn {
	g := &attemptConn{Conn: c, attempt: a}
	a.onAbort(func() { _ = c.Close() })
	return g
}

type attemptConn struct {
	net.Conn
	attempt *authAttempt
}

func (c *attemptConn) Write(p []byte) (int, error) {
	if err := c.attempt.check(); err != nil {
		return 0, err
	}
	return c.Conn.Write(p)
}

func (c *attemptConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if aerr := c.attempt.check(); aerr != nil && err == nil {
		return n, aerr
	}
	return n, err
}

func (c *attemptConn) SetDeadline(t time.Time) error { return c.Conn.SetDeadline(t) }

// isTerminalAuthError reports errors that must abort an attempt when raised by
// a prompt, signer or agent.
func isTerminalAuthError(err error) bool {
	return errors.Is(err, ErrPromptCancelled) || errors.Is(err, ErrPromptTimedOut) ||
		errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, ErrAttemptAborted)
}
