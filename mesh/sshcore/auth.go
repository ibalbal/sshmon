package sshcore

import (
	"context"
	"errors"
	"strings"
	"sync"

	"golang.org/x/crypto/ssh"
)

// buildAuthScheduler builds a standalone attempt (tests and one-shot callers).
// The returned cleanup aborts the attempt and releases all material.
func buildAuthScheduler(ctx context.Context, spec authSpec, broker PromptAsker, sessionID string, obs *authObserver) (*authScheduler, func(), error) {
	attempt := newAuthAttempt(ctx)
	sched, state, err := newEndpointScheduler(attempt, spec, broker, sessionID, obs)
	if err != nil {
		attempt.release(err)
		return nil, nil, err
	}
	// Standalone key validation has no server to advertise its methods.
	if err := sched.prepareKeys(); err != nil {
		sched.close()
		attempt.release(err)
		return nil, nil, err
	}
	return sched, func() { sched.close(); state.revoke(); attempt.release(nil) }, nil
}

// newEndpointScheduler builds the single authentication scheduler of one
// endpoint inside attempt (P2-11 B.21 K7-1). Every candidate callback first
// checks the attempt; every signer is wrapped by attemptSigner; every terminal
// condition aborts the attempt synchronously, which closes the gated
// handshake connection before control returns to x/crypto (B.14).
func newEndpointScheduler(attempt *authAttempt, spec authSpec, broker PromptAsker, sessionID string, obs *authObserver) (*authScheduler, *endpointAuth, error) {
	state := newEndpointAuth(attempt, spec)
	state.mu.Lock()
	if !state.revoked {
		state.broker = broker
	}
	state.mu.Unlock()
	b := &candidateBuilder{ctx: attempt.context(), state: state, sessionID: sessionID}
	method := normalizeAuthMethod(spec.AuthMethod)
	sched := newAuthScheduler(state, obs)
	sched.requirePassword = method == "password"
	if !sched.requirePassword && state.allowsMethod("publickey") {
		sched.loadKeys = func() ([]ssh.Signer, error) { return b.signers(method) }
	}
	password := method != "privateKey" && (sched.requirePassword || broker != nil || spec.Password != "" || spec.pull != nil)
	if password && state.allowsMethod("password") {
		sched.add(b.passwordCandidate())
	}
	if (password || broker != nil) && state.allowsMethod("keyboard-interactive") {
		sched.newKbd = func() *authCandidate { return b.kbdCandidate(password, password) }
	}
	return sched, state, nil
}

// Only the short-lived key loader gets a snapshot of the endpoint's material.
// Callbacks retain the revocable endpoint, never the loader.
func (b *candidateBuilder) signers(method string) ([]ssh.Signer, error) {
	state := b.state
	state.mu.Lock()
	if state.revoked {
		state.mu.Unlock()
		return nil, ErrAuthFailed
	}
	spec, broker := state.spec, state.broker
	state.mu.Unlock()
	if state.externalSignFunc() != nil {
		spec.ExternalSign = func(signCtx context.Context, keyRef string, pub ssh.PublicKey, data []byte, algo string) (*ssh.Signature, error) {
			if aerr := state.abortedErr(); aerr != nil {
				return nil, aerr
			}
			fn := state.externalSignFunc()
			if fn == nil {
				return nil, ErrAuthFailed
			}
			return fn(signCtx, keyRef, pub, data, algo)
		}
	}
	loader := candidateBuilder{ctx: b.ctx, state: state, sessionID: b.sessionID, spec: spec, broker: broker}
	return loader.loadSigners(method)
}

type candidateBuilder struct {
	ctx       context.Context
	spec      authSpec
	state     *endpointAuth
	broker    PromptAsker
	sessionID string

	agentOnce    sync.Once
	hasAgentConn bool
}

// agentSigners connects to the configured agent once and returns its signers.
func (b *candidateBuilder) agentSigners() []ssh.Signer {
	state := b.state
	b.agentOnce.Do(func() {
		agSigners, agClose, ok := collectAgentSignersWithConfig(b.ctx, b.spec.IdentityAgent)
		if !ok {
			return
		}
		b.hasAgentConn = true
		state.mu.Lock()
		if state.revoked {
			state.mu.Unlock()
			clear(agSigners)
			if agClose != nil {
				agClose()
			}
			return
		}
		state.agentSigners = agSigners
		state.mu.Unlock()
		if agClose != nil {
			state.addCleanup(agClose)
			state.attempt.onAbort(agClose)
		}
	})
	state.mu.Lock()
	defer state.mu.Unlock()
	if state.revoked {
		return nil
	}
	return append([]ssh.Signer(nil), state.agentSigners...)
}

func (b *candidateBuilder) configuredSigners() ([]ssh.Signer, error) {
	return loadConfiguredKeySigners(b.ctx, b.spec, b.broker, b.sessionID, b.agentSigners, b.state)
}

func agentDisabled(spec authSpec) bool {
	return strings.EqualFold(strings.TrimSpace(spec.IdentityAgent), "none")
}

func (b *candidateBuilder) loadSigners(method string) ([]ssh.Signer, error) {
	spec := b.spec
	switch method {
	case "privateKey":
		return b.configuredSigners()
	case "agent":
		var combined []ssh.Signer
		if hasExplicitKeyMaterial(spec) {
			if configured, err := b.configuredSigners(); err == nil {
				combined = append(combined, configured...)
			} else if errors.Is(err, ErrPromptCancelled) || errors.Is(err, ErrPromptTimedOut) ||
				errors.Is(err, ErrInvalidRequest) || errors.Is(err, ErrAuthFailed) ||
				errors.Is(err, ErrAuthRequired) || strings.TrimSpace(spec.CertificatePEM) != "" || strings.TrimSpace(spec.CertificatePath) != "" {
				return nil, err
			}
		}
		combined = append(combined, b.agentSigners()...)
		if !agentDisabled(spec) {
			combined = append(combined, loadDefaultUserSigners()...)
		}
		return deduplicateSigners(combined), nil
	default: // "automatic"
		var combined []ssh.Signer
		if hasExplicitKeyMaterial(spec) {
			configured, err := b.configuredSigners()
			if err != nil {
				return nil, err
			}
			combined = append(combined, configured...)
			if strings.TrimSpace(spec.IdentityAgent) != "" && !agentDisabled(spec) {
				combined = append(combined, b.agentSigners()...)
			}
		} else {
			agSigners := b.agentSigners()
			defaultSigners := loadDefaultUserSigners()
			if b.hasAgentConn {
				combined = append(combined, agSigners...)
			}
			combined = append(combined, defaultSigners...)
		}
		return deduplicateSigners(combined), nil
	}
}
