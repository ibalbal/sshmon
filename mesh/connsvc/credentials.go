package connsvc

import (
	"sync"
)

// authMaterial is the auth-lifetime credential and ephemeral redaction container
// shared between a helperGrant and its OpenSSH process while authentication is in flight.
// It is cleared immediately on authentication completion, failure, pool/master reuse,
// helper revocation, or service close (P2-11-interface B.6).
type authMaterial struct {
	mu sync.Mutex

	secrets   []string
	cleanupFn func()
	closed    bool
}

func (a *authMaterial) setCleanup(fn func()) {
	if a == nil || fn == nil {
		return
	}
	a.mu.Lock()
	closed := a.closed
	if !closed {
		a.cleanupFn = fn
	}
	a.mu.Unlock()
	if closed {
		fn()
	}
}

func (a *authMaterial) addSecret(secret string) {
	if a == nil || secret == "" {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.closed {
		a.secrets = append(a.secrets, secret)
	}
}

func (a *authMaterial) secretsSnapshot() []string {
	if a == nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if len(a.secrets) == 0 {
		return nil
	}
	return append([]string(nil), a.secrets...)
}

// releaseCredentials removes temp identity files while
// leaving ephemeral error-redaction strings available briefly until exit-255 stderr finishes draining.
func (a *authMaterial) releaseCredentials() {
	if a == nil {
		return
	}
	a.mu.Lock()
	cleanup := a.cleanupFn
	a.cleanupFn = nil
	a.mu.Unlock()
	if cleanup != nil {
		cleanup()
	}
}

// clearAll releases temp identity files, raw credentials, and all redaction strings.
func (a *authMaterial) clearAll() {
	if a == nil {
		return
	}
	a.mu.Lock()
	a.closed = true
	cleanup := a.cleanupFn
	a.cleanupFn = nil
	clear(a.secrets)
	a.secrets = nil
	a.mu.Unlock()
	if cleanup != nil {
		cleanup()
	}
}

func (a *authMaterial) hasMaterial() bool {
	if a == nil {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.secrets) > 0
}

func (s *Service) activeHelperCredentialCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, g := range s.helpers {
		if g != nil && g.auth.hasMaterial() {
			n++
		}
	}
	return n
}
