package sshcore

import (
	"fmt"
	"maps"
	"strings"
	"sync"

	"golang.org/x/crypto/ssh"
)

// endpointAuth owns the authentication material and per-endpoint prompt state
// of one SSH endpoint inside an authAttempt. Termination lives only in the
// attempt: abort() and abortedErr() delegate to it, so the target, every hop,
// every signer and every prompt share one irreversible end state (B.14).
// revoke() drops every reference to secrets, signers, external signer
// callbacks and agent handles once the handshake is over (S3).
type endpointAuth struct {
	attempt *authAttempt

	mu                sync.Mutex
	revoked           bool
	broker            PromptAsker
	passwordPromptID  string
	spec              authSpec
	scope             string
	allowed           []authFactor // Recover: the original identity's factors; nil = unrestricted
	candidateSigners  []ssh.Signer // attempt-gated signer wrappers, revoked with the endpoint
	agentSigners      []ssh.Signer
	externalRefs      map[ssh.Signer]string
	requiredCerts     map[string]struct{} // certificate fingerprints the declaration requires (K1-4)
	cleanups          []func()
	usedStaticPass    bool
	staticRejected    bool // the static password was rejected: never re-sent (K6, K7-1)
	usedPromptedPass  bool
	cancelledPassword bool
}

func newEndpointAuth(attempt *authAttempt, spec authSpec) *endpointAuth {
	cp := spec
	if len(spec.IdentityFiles) > 0 {
		cp.IdentityFiles = append([]string(nil), spec.IdentityFiles...)
	}
	if len(spec.ExternalKeys) > 0 {
		cp.ExternalKeys = append([]ExternalKeySpec(nil), spec.ExternalKeys...)
	}
	cp.JumpHop = cloneIntPtr(spec.JumpHop)
	ep := &endpointAuth{attempt: attempt, spec: cp, requiredCerts: make(map[string]struct{})}
	if fp := strings.TrimSpace(spec.ExpectedCertificateFingerprint); fp != "" {
		ep.requiredCerts[fp] = struct{}{}
	}
	for _, k := range spec.ExternalKeys {
		if fp := strings.TrimSpace(k.CertificateFingerprint); fp != "" {
			ep.requiredCerts[fp] = struct{}{}
		}
	}
	if spec.Restricted {
		ep.allowed = append([]authFactor{}, spec.Allowed...)
	}
	record := spec.IdentityRecord
	if record == "" {
		record = spec.ServerID
	}
	ep.scope = endpointScope(record, spec.Host, spec.Port, spec.Username)
	attempt.onAbort(ep.revoke)
	return ep
}

// endpointScope is the password-tag scope of one endpoint identity.
func endpointScope(record, host string, port int, user string) string {
	return fmt.Sprintf("%s|%s|%d|%s", strings.TrimSpace(record), canonicalHost(host), normalizePort(port), strings.TrimSpace(user))
}

func (a *endpointAuth) abort(err error) {
	if a == nil || err == nil {
		return
	}
	a.attempt.abort(err)
}

func (a *endpointAuth) abortedErr() error {
	if a == nil {
		return nil
	}
	return a.attempt.check()
}

func abortIfTerminalPromptErr(state *endpointAuth, err error) {
	if state != nil && err != nil && isTerminalAuthError(err) {
		state.abort(err)
	}
}

// allowsMethod reports whether method may be attempted under a Recover
// restriction (always true for a new authentication).
func (a *endpointAuth) allowsMethod(method string) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.allowed == nil {
		return true
	}
	for _, f := range a.allowed {
		if f.method == method {
			return true
		}
	}
	return false
}

func (a *endpointAuth) allowsKeyLocked(pub ssh.PublicKey) bool {
	if a.allowed == nil {
		return true
	}
	keyFP, certFP := signerFingerprints(pub)
	for _, f := range a.allowed {
		if f.method == "publickey" && f.keyFP == keyFP && f.certFP == certFP {
			return true
		}
	}
	return false
}

// checkPasswordTag aborts the attempt when a Recover would send a password
// that belongs to another identity (A → B, B.13).
func (a *endpointAuth) checkPasswordTag(tag [32]byte, method string) error {
	a.mu.Lock()
	allowed := a.allowed
	a.mu.Unlock()
	if allowed == nil {
		return nil
	}
	for _, f := range allowed {
		if f.method == method && f.password == tag {
			return nil
		}
	}
	err := fmt.Errorf("%w: credentials belong to a different identity", ErrAuthRequired)
	a.abort(err)
	return err
}

func signerFingerprints(pub ssh.PublicKey) (keyFP, certFP string) {
	if cert, ok := pub.(*ssh.Certificate); ok {
		return publicKeyFP(cert.Key), publicKeyFP(cert)
	}
	return publicKeyFP(pub), ""
}

// passwordTag tags a password for this endpoint and, under a Recover
// restriction, refuses a password of another identity (A → B).
func (a *endpointAuth) passwordTag(method, password string) ([32]byte, error) {
	buf := []byte(password)
	tag := passwordTag(a.scope, buf)
	clear(buf)
	return tag, a.checkPasswordTag(tag, method)
}

// requireCertificate adds a certificate the declaration binds (an explicit
// inline certificate) to the endpoint's certificate requirement.
func (a *endpointAuth) requireCertificate(fp string) {
	if a == nil {
		return
	}
	a.mu.Lock()
	a.requiredCerts[fp] = struct{}{}
	a.mu.Unlock()
}

// certificatePolicy returns whether the declaration requires a certificate
// and a copy of the acceptable certificate fingerprints.
func (a *endpointAuth) certificatePolicy() (bool, map[string]struct{}) {
	a.mu.Lock()
	defer a.mu.Unlock()
	require := a.spec.RequireInlineCertificate || len(a.requiredCerts) > 0 ||
		strings.TrimSpace(a.spec.CertificatePEM) != "" || strings.TrimSpace(a.spec.CertificatePath) != ""
	return require, maps.Clone(a.requiredCerts)
}

func (a *endpointAuth) markStaticRejected() {
	a.mu.Lock()
	a.staticRejected = true
	a.mu.Unlock()
}

func (a *endpointAuth) addCleanup(fn func()) {
	if a == nil || fn == nil {
		return
	}
	a.mu.Lock()
	revoked := a.revoked
	if !revoked {
		a.cleanups = append(a.cleanups, fn)
	}
	a.mu.Unlock()
	if revoked {
		fn()
	}
}

// signerCandidates turns signers into publickey candidates. Each candidate's
// metadata (source, keyRef, fingerprints) is read once under the endpoint
// lock and is immutable afterwards; the gated wrappers are kept for
// revocation. Under a Recover restriction only the original keys remain.
func (a *endpointAuth) signerCandidates(signers []ssh.Signer) []*authCandidate {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked || len(signers) == 0 {
		return nil
	}
	agentKeys := make(map[string]struct{}, len(a.agentSigners))
	for _, s := range a.agentSigners {
		if s != nil {
			keyFP, _ := signerFingerprints(s.PublicKey())
			agentKeys[keyFP] = struct{}{}
		}
	}
	out := make([]*authCandidate, 0, len(signers))
	for _, s := range signers {
		if s == nil || !a.allowsKeyLocked(s.PublicKey()) {
			continue
		}
		c := &authCandidate{method: "publickey"}
		c.keyFP, c.certFP = signerFingerprints(s.PublicKey())
		_, c.fromAgent = agentKeys[c.keyFP]
		if ref, ok := a.externalRefs[s]; ok {
			c.keyRef = ref
		}
		c.signer = wrapAttemptSigner(a, s, c.markSent)
		a.candidateSigners = append(a.candidateSigners, c.signer)
		out = append(out, c)
	}
	return out
}

// noteExternal records the keyRef of an external (or external-certificate) signer.
func (a *endpointAuth) noteExternal(s ssh.Signer, keyRef string) {
	if a == nil || s == nil {
		return
	}
	a.mu.Lock()
	if a.externalRefs == nil {
		a.externalRefs = make(map[ssh.Signer]string)
	}
	a.externalRefs[s] = keyRef
	a.mu.Unlock()
}

func (a *endpointAuth) isRevoked() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.revoked
}

func (a *endpointAuth) staticPassword() (string, bool) {
	if a.abortedErr() != nil {
		return "", false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked || a.spec.Password == "" {
		return "", false
	}
	return a.spec.Password, true
}

func (a *endpointAuth) externalSignFunc() ExternalSignFunc {
	if a.abortedErr() != nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked {
		return nil
	}
	return a.spec.ExternalSign
}

func (a *endpointAuth) takeStaticPasswordForKbdInt() (string, bool) {
	if a.abortedErr() != nil {
		return "", false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked || a.usedStaticPass || a.staticRejected || a.spec.Password == "" {
		return "", false
	}
	a.usedStaticPass = true
	return a.spec.Password, true
}

// claimPasswordPrompt reserves the single per-endpoint per-attempt interactive
// password prompt shared across password and keyboard-interactive (B3).
func (a *endpointAuth) claimPasswordPrompt() (allowed bool, wasCancelled bool) {
	if a.abortedErr() != nil {
		return false, true
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked {
		return false, a.cancelledPassword
	}
	if a.cancelledPassword {
		return false, true
	}
	if a.usedPromptedPass {
		return false, false
	}
	a.usedPromptedPass = true
	return true, false
}

func (a *endpointAuth) markPasswordCancelled() {
	a.mu.Lock()
	a.cancelledPassword = true
	a.mu.Unlock()
}

func (a *endpointAuth) promptMeta() (serverID string, jumpHop *int, host string, port int, username string, revoked bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.revoked {
		return "", nil, "", 0, "", true
	}
	return a.spec.ServerID, cloneIntPtr(a.spec.JumpHop), a.spec.Host, a.spec.Port, a.spec.Username, false
}

func (a *endpointAuth) revoke() {
	if a == nil {
		return
	}
	a.mu.Lock()
	if a.revoked {
		a.mu.Unlock()
		return
	}
	a.revoked = true
	pull := a.spec.pull
	a.spec = authSpec{}
	a.broker = nil
	a.passwordPromptID = ""
	for _, s := range a.candidateSigners {
		revokeSigner(s)
	}
	clear(a.candidateSigners)
	a.candidateSigners = nil
	for _, s := range a.agentSigners {
		revokeSigner(s)
	}
	clear(a.agentSigners)
	a.agentSigners = nil
	clear(a.externalRefs)
	a.externalRefs = nil

	cleanups := a.cleanups
	a.cleanups = nil
	a.mu.Unlock()
	if pull != nil {
		pull.clear()
	}

	for _, fn := range cleanups {
		if fn != nil {
			fn()
		}
	}
}

type revocableSigner interface {
	revoke()
}

func revokeSigner(s ssh.Signer) {
	switch r := s.(type) {
	case attemptAlgorithmSigner:
		r.attemptSigner.revoke()
	case attemptMultiAlgorithmSigner:
		r.attemptSigner.revoke()
	case revocableSigner:
		r.revoke()
	}
}
