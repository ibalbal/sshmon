package sshcore

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"

	"golang.org/x/crypto/ssh"
)

const identityEngineSSHCore = "sshcore"

// AuthDeclaration is the request-declared, factor-free part of an AuthIdentity
// (P2-11 B.21 K1-3): the identity header and one endpoint per hop (outer→inner,
// role transit) plus the target (role target). It is produced only by
// DeclareAuth, the single canonical declaration constructor; netd binds Offers
// and Handles to it and every AuthIdentity carries exactly the declaration it
// was authenticated under. It is never serialized.
type AuthDeclaration struct {
	enc       []byte
	header    identityHeader
	endpoints []endpointIdentity // factors and proof state always empty
}

// DeclareAuth is the single declaration constructor. The target's record ID is
// its ServerID; a quick-connect target (no ServerID) uses a temporary record
// derived from its credentialRevision, so one authorization action rebuilds the
// same declaration on every borrow (K1-1). Without either, the record is a
// fresh random ID that never matches another declaration.
func DeclareAuth(req ConnectionRequest, ictx IdentityContext) (AuthDeclaration, error) {
	return declareAuth(req, ictx, targetRecordID(req))
}

func declareAuth(req ConnectionRequest, ictx IdentityContext, targetRecord string) (AuthDeclaration, error) {
	hops, err := EffectiveJumpChain(req)
	if err != nil {
		return AuthDeclaration{}, err
	}
	if action := strings.TrimSpace(ictx.QuickConnectActionID); action != "" {
		targetRecord = action
	}
	if err := validateAuthPolicies(req, hops); err != nil {
		return AuthDeclaration{}, err
	}
	header := identityHeader{
		accountScope:      strings.TrimSpace(ictx.AccountScope),
		accountGeneration: ictx.AccountGeneration,
		engine:            identityEngineSSHCore,
		knownHosts:        ExpandPath(req.KnownHostsPath),
	}
	if peer := strings.ToLower(strings.TrimSpace(req.PeerNodeID)); peer != "" {
		header.peerNode, header.peerSvc = peer, NormalizePeerRoute(req.PeerRoute)
	}
	if cmd := strings.TrimSpace(req.DialCommand); cmd != "" {
		header.dialCommand = identityTag("airtty/auth/dial-command/v1", cmd)
	}
	trust := func(hop int, host string, port int) TrustIdentity {
		if ictx.Trust != nil {
			return ictx.Trust(hop)
		}
		return TrustIdentity{Name: canonicalHost(host), Port: port}
	}
	endpoints := make([]endpointIdentity, 0, len(hops)+1)
	for i, h := range hops {
		var alias string
		if i < len(req.JumpAliases) {
			alias = req.JumpAliases[i]
		}
		ep := declareEndpoint(identityRoleTransit, strings.TrimSpace(h.ID), h, alias)
		ep.trust = trust(i, h.Host, normalizePort(h.Port))
		endpoints = append(endpoints, ep)
	}
	_, khHost, khPort := resolveTargetHostKeyIdentity(req)
	target := declareEndpoint(identityRoleTarget, targetRecord, targetAsEndpoint(req), req.SSHConfigAlias)
	if IsHostSSHRoute(req.PeerRoute) && len(hops) == 0 {
		// HOST_SSH addresses the peer itself; host/port are placeholders.
		target.host, target.port = khHost, khPort
	}
	target.trust = trust(-1, khHost, khPort)
	endpoints = append(endpoints, target)
	return newAuthDeclaration(header, endpoints), nil
}

func targetRecordID(req ConnectionRequest) string {
	if id := strings.TrimSpace(req.ServerID); id != "" {
		return id
	}
	if rev := canonicalRevision(req.CredentialRevision); rev != "" {
		return "tmp:" + rev
	}
	return newTemporaryRecordID()
}

func canonicalRevision(rev string) string { return strings.ToLower(strings.TrimSpace(rev)) }

// DerivedSourceRevision returns the credentialRevision of an authorization
// source Go resolved itself rather than one a client declared (an ssh_config
// ProxyJump hop, P2-11 B.21 K1-1). It is a process-keyed HMAC of the source's
// complete verifiable description, formatted as a canonical UUID v4: stable
// within one netd process for an unchanged source, different whenever any
// part changes, and never a plain digest of the parts.
func DerivedSourceRevision(parts ...string) string {
	w := &identityWriter{}
	w.strs(parts)
	b := identityTagBytes("airtty/auth/derived-source-revision/v1", string(w.buf))
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func newAuthDeclaration(h identityHeader, endpoints []endpointIdentity) AuthDeclaration {
	eps := make([]endpointIdentity, len(endpoints))
	for i, e := range endpoints {
		e.factors, e.unprovable, e.agentServed = nil, [16]byte{}, false
		eps[i] = e
	}
	w := &identityWriter{}
	w.str("airtty/auth/declaration/v1")
	h.encode(w)
	w.u64(uint64(len(eps)))
	for _, e := range eps {
		e.encode(w)
	}
	return AuthDeclaration{enc: w.buf, header: h, endpoints: eps}
}

// IsZero reports whether d is unset.
func (d AuthDeclaration) IsZero() bool { return len(d.enc) == 0 }

// Equal compares the complete canonical declarations.
func (d AuthDeclaration) Equal(o AuthDeclaration) bool {
	return !d.IsZero() && bytes.Equal(d.enc, o.enc)
}

// Reusable reports whether every endpoint is bound to an authorization-source
// revision; only such a declaration can share a connection across requests.
func (d AuthDeclaration) Reusable() bool {
	if d.IsZero() {
		return false
	}
	for _, e := range d.endpoints {
		if e.revision == "" {
			return false
		}
	}
	return true
}

// prefix returns the transit declaration of jump hop i (outermost first).
func (d AuthDeclaration) prefix(i int) AuthDeclaration {
	return newAuthDeclaration(d.header, d.endpoints[:i+1])
}

// TrustIdentities lists every endpoint's declared trust identity.
func (d AuthDeclaration) TrustIdentities() []TrustIdentity {
	out := make([]TrustIdentity, 0, len(d.endpoints))
	for _, e := range d.endpoints {
		out = append(out, e.trust)
	}
	return out
}

// RebaseTrust returns d with the trust revision of every endpoint verified
// under (name, port) replaced by rev. The registry uses it only for the
// initiator of an in-handshake host key replacement (K5-4).
func (d AuthDeclaration) RebaseTrust(name string, port int, rev uint64) AuthDeclaration {
	if d.IsZero() {
		return d
	}
	eps := slices.Clone(d.endpoints)
	for i := range eps {
		if eps[i].trust.Name == name && eps[i].trust.Port == port {
			eps[i].trust.Revision = rev
		}
	}
	return newAuthDeclaration(d.header, eps)
}

// String never reveals the encoding.
func (d AuthDeclaration) String() string { return "AuthDeclaration(<redacted>)" }

// MarshalJSON refuses serialization.
func (AuthDeclaration) MarshalJSON() ([]byte, error) { return nil, errIdentityNotSerializable }

// validateAuthPolicies refuses, before any dial, an endpoint whose explicit
// password policy (K7-5 OneTimeOverride) cannot satisfy the certificate it
// requires (K1-4): the certificate requirement is never cancelled implicitly,
// and the combination is unsatisfiable. DeclareAuth and the standalone probe
// share it; the authentication scheduler no longer re-checks it.
func validateAuthPolicies(req ConnectionRequest, hops []JumpConfig) error {
	for _, h := range append(slices.Clone(hops), targetAsEndpoint(req)) {
		if normalizeAuthMethod(h.AuthMethod) != "password" {
			continue
		}
		requiresCert := h.RequireInlineCertificate ||
			strings.TrimSpace(h.CertificatePath) != "" || strings.TrimSpace(h.ExpectedCertificateFingerprint) != ""
		for _, k := range h.ExternalKeys {
			requiresCert = requiresCert || strings.TrimSpace(k.CertificateFingerprint) != ""
		}
		if requiresCert {
			return fmt.Errorf("%w: password authentication cannot satisfy the required user certificate", ErrInvalidRequest)
		}
	}
	return nil
}

func targetAsEndpoint(req ConnectionRequest) JumpConfig {
	return JumpConfig{
		CredentialRevision: req.CredentialRevision,
		Host:               req.Host, Port: req.Port, Username: req.Username, AuthMethod: req.AuthMethod,
		PrivateKeyPath: req.PrivateKeyPath, IdentityFiles: req.IdentityFiles,
		CertificatePath: req.CertificatePath,
		IdentityAgent:   req.IdentityAgent, ExternalKeys: req.ExternalKeys,
		ExpectedPublicKey: req.ExpectedPublicKey, RequireInlinePrivateKey: req.RequireInlinePrivateKey,
		RequireInlineCertificate:       req.RequireInlineCertificate,
		ExpectedCertificateFingerprint: req.ExpectedCertificateFingerprint,
	}
}

func declareEndpoint(role, recordID string, h JumpConfig, alias string) endpointIdentity {
	ep := endpointIdentity{
		role:          role,
		recordID:      recordID,
		revision:      canonicalRevision(h.CredentialRevision),
		host:          canonicalHost(h.Host),
		port:          normalizePort(h.Port),
		user:          strings.TrimSpace(h.Username),
		alias:         strings.TrimSpace(alias),
		methodPolicy:  normalizeAuthMethod(h.AuthMethod),
		agentPolicy:   strings.TrimSpace(h.IdentityAgent),
		agentSockets:  resolveIdentityAgentSocketPaths(h.IdentityAgent),
		keyPath:       ExpandPath(h.PrivateKeyPath),
		certPath:      ExpandPath(h.CertificatePath),
		requireCert:   h.RequireInlineCertificate,
		certFP:        strings.TrimSpace(h.ExpectedCertificateFingerprint),
		expectedKeyFP: authorizedKeyFP(h.ExpectedPublicKey),
	}
	for _, f := range h.IdentityFiles {
		if p := ExpandPath(f); p != "" {
			ep.identityFiles = append(ep.identityFiles, p)
		}
	}
	if ep.certPath != "" {
		if cert, err := resolveExplicitCertificate("", ep.certPath); err == nil && cert != nil {
			ep.fileCerts = append(ep.fileCerts, ssh.FingerprintSHA256(cert))
		}
	} else if !ep.requireCert {
		for _, path := range append([]string{ep.keyPath}, ep.identityFiles...) {
			if path == "" || isVirtualKeyURI(path) {
				continue
			}
			if cert := discoverCompanionUserCert(path, nil); cert != nil {
				ep.fileCerts = append(ep.fileCerts, ssh.FingerprintSHA256(cert))
			}
		}
	}
	for _, k := range h.ExternalKeys {
		ep.externalKeys = append(ep.externalKeys, strings.Join([]string{
			strings.TrimSpace(k.KeyRef), authorizedKeyFP(k.PublicKey), strings.TrimSpace(k.CertificateFingerprint),
		}, "\x00"))
	}
	return ep
}

func authorizedKeyFP(line string) string {
	line = strings.TrimSpace(line)
	if line == "" {
		return ""
	}
	if pub, err := parseAuthorizedKeyLine(line); err == nil {
		return publicKeyFP(pub)
	}
	return "invalid:" + hex.EncodeToString(identityTagBytes("airtty/auth/raw-key/v1", line))
}

// identityTag is a domain-separated process-keyed HMAC of a non-secret value.
func identityTag(domain, value string) [32]byte {
	var out [32]byte
	copy(out[:], identityTagBytes(domain, value))
	return out
}

func identityTagBytes(domain, value string) []byte {
	mac := hmac.New(sha256.New, identityProcessKey[:])
	w := &identityWriter{}
	w.str(domain)
	w.str(value)
	_, _ = mac.Write(w.buf)
	return mac.Sum(nil)
}

// newTemporaryRecordID gives a quick-connect target (empty ServerID) a record
// ID unique to one attempt, so it can never share a transport with another.
func newTemporaryRecordID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return "tmp:" + hex.EncodeToString(b[:])
}

func parseAuthorizedKeyLine(line string) (ssh.PublicKey, error) {
	pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(line))
	return pub, err
}
