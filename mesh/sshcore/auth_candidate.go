package sshcore

import (
	"fmt"
	"slices"
	"sync"

	"golang.org/x/crypto/ssh"
)

// authCandidate is one authentication candidate of an endpoint: a single
// signer (publickey), the password (password method), or one complete
// keyboard-interactive method exchange (K7-1). The scheduler submits exactly
// one candidate at a time, so every server result belongs to one candidate.
type authCandidate struct {
	method string
	auth   ssh.AuthMethod

	// publickey: immutable metadata fixed at creation (P1-2).
	signer        ssh.Signer
	keyFP, certFP string
	keyRef        string
	fromAgent     bool // the key is one an ssh-agent offers (K1-6)

	mu               sync.Mutex
	sent             bool
	factors          []authFactor // factors this candidate contributes if accepted
	passwordPromptID string
	static           bool
	passwordCount    int
	answers          int  // keyboard-interactive answers submitted
	unknown          bool // an answer could not be attributed to a known factor (K1-5)
}

func (c *authCandidate) markSent() {
	c.mu.Lock()
	c.sent = true
	c.mu.Unlock()
}

func (c *authCandidate) isCertificate() bool { return c.method == "publickey" && c.certFP != "" }

// notePassword records a submitted password (one-time gated, tag only).
func (c *authCandidate) notePassword(method string, tag [32]byte, promptID string, static bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sent = true
	c.passwordCount++
	c.passwordPromptID = promptID
	c.static = c.static || static
	c.addFactorLocked(authFactor{method: method, source: "password", password: tag})
}

// noteAnswers records one keyboard-interactive round: n answers, of which the
// listed factors are attributable and unknown says whether any is not.
func (c *authCandidate) noteAnswers(n int, unknown bool, factors ...authFactor) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sent = true
	c.answers += n
	c.unknown = c.unknown || unknown
	for _, f := range factors {
		c.addFactorLocked(f)
	}
}

func (c *authCandidate) addFactorLocked(f authFactor) {
	for _, have := range c.factors {
		if have.equal(f) {
			return
		}
	}
	c.factors = append(c.factors, f)
}

// acceptedFactors is what an accepted candidate adds to the identity.
func (c *authCandidate) acceptedFactors() (factors []authFactor, unknown bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch c.method {
	case "publickey":
		return []authFactor{{method: "publickey", keyFP: c.keyFP, certFP: c.certFP, keyRef: c.keyRef}}, false
	case "keyboard-interactive":
		if c.answers == 0 {
			// A zero-question exchange: the step itself, no secret (K7-2).
			return []authFactor{{method: "keyboard-interactive", source: "none"}}, false
		}
	}
	return slices.Clone(c.factors), c.unknown
}

// confirmedPassword reports the single password this accepted candidate
// verifiably submitted: a password method, or a whole keyboard-interactive
// exchange whose only answer was that password (K7-3).
func (c *authCandidate) confirmedPassword() (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.passwordCount != 1 || c.unknown {
		return "", false
	}
	return c.passwordPromptID, c.method == "password" || c.method == "keyboard-interactive" && c.answers == 1
}

func (c *authCandidate) release() {
	if c == nil {
		return
	}
	c.mu.Lock()
	c.auth, c.signer = nil, nil
	c.passwordCount = 0
	clear(c.factors)
	c.factors = nil
	c.passwordPromptID = ""
	c.mu.Unlock()
}

const maxKbdExchanges = 4

// authScheduler is the single authentication dispatcher of one endpoint
// (P2-11 B.21 K7-1/K7-2). It is installed as ssh.ClientConfig.AuthCallback
// with no ClientConfig.Auth list, so no default x/crypto selection can run
// after it. It attributes each result through the TriedMethods /
// PartialSuccessMethods deltas to the one candidate it submitted, enforces the
// certificate policy at candidate filtering and scheduling, and verifies it
// again when the handshake reports success (K1-4).
type authScheduler struct {
	ep  *endpointAuth
	obs *authObserver

	requireCert     bool
	requirePassword bool
	loadKeys        func() ([]ssh.Signer, error)
	certFPs         map[string]struct{}

	mu           sync.Mutex
	queue        []*authCandidate
	newKbd       func() *authCandidate // nil when keyboard-interactive is not offered
	kbdExchanges int
	kbdFailed    bool
	current      *authCandidate
	tried        int
	partial      int
	accepted     []*authCandidate
	sent         []*authCandidate
	certAccepted bool
	closed       bool
}

func newAuthScheduler(ep *endpointAuth, obs *authObserver) *authScheduler {
	s := &authScheduler{ep: ep, obs: obs}
	s.requireCert, s.certFPs = ep.certificatePolicy()
	return s
}

// addSigners queues publickey candidates. When the declaration requires a
// certificate, only a required certificate is ever offered: a bare key or any
// other signer is filtered here, before scheduling (K1-4, first check).
func (s *authScheduler) addSigners(signers []ssh.Signer) {
	for _, c := range s.ep.signerCandidates(signers) {
		if s.requireCert {
			if _, ok := s.certFPs[c.certFP]; !ok || c.certFP == "" {
				continue
			}
		}
		signer := c.signer
		c.auth = ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			if err := s.ep.abortedErr(); err != nil {
				return nil, err
			}
			if s.ep.isRevoked() {
				return nil, ErrAuthFailed
			}
			return []ssh.Signer{signer}, nil
		})
		s.queue = append(s.queue, c)
	}
}

func (s *authScheduler) add(c *authCandidate) {
	if c != nil {
		s.queue = append(s.queue, c)
	}
}

// next is the ssh.ClientAuthCallback.
// prepareKeys runs at most once, outside the scheduler lock so that
// cancellation can revoke the endpoint during I/O.
func (s *authScheduler) prepareKeys() error {
	s.mu.Lock()
	load := s.loadKeys
	s.loadKeys = nil
	s.mu.Unlock()
	if load == nil {
		return nil
	}
	signers, err := load()
	if err != nil {
		s.ep.abort(err)
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ErrAuthFailed
	}
	s.requireCert, s.certFPs = s.ep.certificatePolicy()
	tail := s.queue
	s.queue = nil
	s.addSigners(signers)
	s.queue = append(s.queue, tail...)
	return nil
}

func (s *authScheduler) next(ctx *ssh.ClientAuthContext) (ssh.AuthMethod, error) {
	if err := s.ep.abortedErr(); err != nil {
		return nil, err
	}
	s.obs.recordAll(ctx.AllowedMethods)
	if slices.Contains(ctx.AllowedMethods, "publickey") {
		if err := s.prepareKeys(); err != nil {
			return nil, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil, fmt.Errorf("%w: authentication is over", ErrAuthFailed)
	}
	s.settleLocked(ctx)
	if c := s.pickLocked(ctx.AllowedMethods); c != nil {
		s.current = c
		return c.auth, nil
	}
	return nil, fmt.Errorf("%w: no authentication candidate remains (tried %v)", ErrAuthFailed, ctx.TriedMethods)
}

// settleLocked attributes the server's verdict on the last submitted candidate.
func (s *authScheduler) settleLocked(ctx *ssh.ClientAuthContext) {
	if c := s.current; c != nil {
		s.noteSentLocked(c)
		switch {
		case len(ctx.PartialSuccessMethods) > s.partial:
			s.acceptLocked(c)
		case len(ctx.TriedMethods) > s.tried:
			s.rejectLocked(c)
		}
		s.current = nil
	}
	s.partial, s.tried = len(ctx.PartialSuccessMethods), len(ctx.TriedMethods)
}

func (s *authScheduler) noteSentLocked(c *authCandidate) {
	c.mu.Lock()
	sent := c.sent
	c.mu.Unlock()
	if sent {
		s.sent = append(s.sent, c)
	}
}

func (s *authScheduler) acceptLocked(c *authCandidate) {
	s.accepted = append(s.accepted, c)
	if c.isCertificate() {
		s.certAccepted = true
	}
}

func (s *authScheduler) rejectLocked(c *authCandidate) {
	if c.method == "keyboard-interactive" {
		s.kbdFailed = true
	}
	c.mu.Lock()
	static := c.static
	c.mu.Unlock()
	if static {
		s.ep.markStaticRejected()
	}
}

func (s *authScheduler) pickLocked(allowed []string) *authCandidate {
	for i, c := range s.queue {
		if !slices.Contains(allowed, c.method) || (s.requireCert && !s.certAccepted && !c.isCertificate()) {
			continue
		}
		s.queue = slices.Delete(s.queue, i, i+1)
		return c
	}
	if s.newKbd == nil || s.kbdFailed || s.kbdExchanges >= maxKbdExchanges ||
		!slices.Contains(allowed, "keyboard-interactive") || (s.requireCert && !s.certAccepted) {
		return nil
	}
	s.kbdExchanges++
	return s.newKbd()
}

// close drops every remaining candidate and the callbacks that reach the
// endpoint's material; the scheduler never offers anything afterwards.
func (s *authScheduler) close() {
	s.mu.Lock()
	s.closed = true
	for _, list := range [][]*authCandidate{s.queue, s.sent, s.accepted} {
		for _, c := range list {
			c.release()
		}
		clear(list)
	}
	s.current.release()
	s.queue, s.sent, s.accepted, s.newKbd, s.current, s.loadKeys = nil, nil, nil, nil, nil, nil
	s.mu.Unlock()
	s.ep.revoke()
}

// remaining reports how many queued candidates the scheduler still holds.
func (s *authScheduler) remaining() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := len(s.queue)
	if s.newKbd != nil {
		n++
	}
	return n
}

// authResult is an endpoint's attributed authentication result.
type authResult struct {
	factors          []authFactor
	unprovable       bool
	passwordAccepted bool
	passwordPromptID string
	agentServed      bool // an accepted publickey factor is a key an agent offers
}

// finish attributes the final success to the last submitted candidate (or to
// the initial "none" request when none was submitted) and verifies the
// certificate policy once more before the handshake is accepted (K1-4, third
// check).
func (s *authScheduler) finish() (authResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c := s.current; c != nil {
		s.noteSentLocked(c)
		s.acceptLocked(c)
		s.current = nil
	}
	if s.requireCert && !s.certAccepted {
		return authResult{}, fmt.Errorf("%w: the server accepted the session without the required certificate", ErrAuthFailed)
	}
	var res authResult
	confirmed := 0
	hasPassword := false
	for _, c := range s.accepted {
		factors, unknown := c.acceptedFactors()
		for _, f := range factors {
			if !slices.ContainsFunc(res.factors, f.equal) {
				res.factors = append(res.factors, f)
			}
		}
		res.unprovable = res.unprovable || unknown
		res.agentServed = res.agentServed || c.fromAgent
		for _, f := range factors {
			if f.source == "password" && !unknown {
				hasPassword = true
			}
		}
		if promptID, ok := c.confirmedPassword(); ok {
			confirmed++
			res.passwordPromptID = promptID
		}
	}
	if s.requirePassword && !hasPassword {
		return authResult{}, fmt.Errorf("%w: required password factor was not accepted", ErrAuthFailed)
	}
	res.passwordAccepted = confirmed == 1
	if !res.passwordAccepted {
		res.passwordPromptID = ""
	}
	return res, nil
}
