package sshcore

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"slices"
	"strings"

	"golang.org/x/crypto/ssh"
)

// identityProcessKey indexes identities and tags passwords. It is generated once
// per process (the netd epoch), never persisted, exported or logged.
var identityProcessKey = func() [32]byte {
	var k [32]byte
	if _, err := rand.Read(k[:]); err != nil {
		panic("sshcore: cannot seed identity key: " + err.Error())
	}
	return k
}()

const authIdentityVersion = 1

// Endpoint roles. A host used as a jump hop (transit) is a different identity
// from the same host used as the final target, so transit authority never
// grants an interactive shell (P2-11 B.11, G09).
const (
	identityRoleTransit = "transit"
	identityRoleTarget  = "target"
)

// IdentityContext carries the non-request inputs of an AuthIdentity. Only Go
// (connsvc) fills it; clients never supply identities.
type IdentityContext struct {
	ReuseDomain          string
	QuickConnectActionID string
	EffectiveEngine      string
	EffectiveRoutePolicy string
	AccountScope         string
	AccountGeneration    uint64
	// Trust returns the canonical trust identity of the target (hop == -1) or
	// jump hop index hop, as computed by conn.TrustName / TrustNameForHop.
	Trust func(hop int) TrustIdentity
}

// TrustIdentity is the canonical host-key trust scope of one endpoint.
type TrustIdentity struct {
	Name     string
	Port     int
	Scope    string
	Revision uint64
}

// authFactor is one authentication factor the server accepted (partial or
// final success, K1-5/K7-2); factors that were only sent never enter it.
type authFactor struct {
	method   string // publickey | password | keyboard-interactive
	source   string // publickey: agent | key | external | certificate; kbd-int: password | otp
	keyFP    string // SHA256 of the underlying public key blob
	certFP   string // SHA256 of the full user certificate blob
	keyRef   string
	password [32]byte // HMAC tag; zero when not a password factor
}

func (f authFactor) encode(w *identityWriter) {
	w.str("factor")
	w.str(f.method)
	w.str(f.source)
	w.str(f.keyFP)
	w.str(f.certFP)
	w.str(f.keyRef)
	w.bytes(f.password[:])
}

func (f authFactor) equal(o authFactor) bool {
	return f.method == o.method && f.source == o.source && f.keyFP == o.keyFP &&
		f.certFP == o.certFP && f.keyRef == o.keyRef && hmac.Equal(f.password[:], o.password[:])
}

// endpointIdentity is the full authentication identity of one SSH endpoint.
type endpointIdentity struct {
	role, recordID, host, user, alias string
	port                              int
	trust                             TrustIdentity
	methodPolicy, agentPolicy         string
	agentSockets                      []string
	keyPath, certPath                 string
	identityFiles                     []string
	expectedKeyFP                     string
	requireCert                       bool
	certFP                            string
	fileCerts                         []string
	externalKeys                      []string // keyRef \x00 keyFP \x00 certFP
	revision                          string   // authorization-source revision (K1-1)
	factors                           []authFactor
	// unprovable is a random nonce, set when a successful authentication step
	// could not be attributed to known factors (K1-5). It makes the identity
	// equal only to itself: no Recover, flight merge or transit borrow can
	// reproduce it from a subset of its known factors.
	unprovable [16]byte
	// agentServed is not part of the encoding (K1-4: a factor does not depend
	// on how its key was reached); it records that an accepted publickey
	// factor was a key an ssh-agent offered, whose continued validity a later
	// request cannot prove (K1-6 transit borrowing).
	agentServed bool
}

// newUnprovableNonce marks an endpoint identity as not fully provable.
func newUnprovableNonce() [16]byte {
	var n [16]byte
	if _, err := rand.Read(n[:]); err != nil {
		panic("sshcore: cannot mark identity unprovable: " + err.Error())
	}
	return n
}

func (e endpointIdentity) encode(w *identityWriter) {
	w.str("endpoint")
	for _, s := range []string{e.role, e.recordID, e.revision, e.host, e.user, e.alias} {
		w.str(s)
	}
	w.u64(uint64(e.port))
	w.str(e.trust.Name)
	w.u64(uint64(e.trust.Port))
	w.str(e.trust.Scope)
	w.u64(e.trust.Revision)
	w.str(e.methodPolicy)
	w.str(e.agentPolicy)
	w.strs(e.agentSockets)
	w.str(e.keyPath)
	w.str(e.certPath)
	w.strs(e.identityFiles)
	w.str(e.expectedKeyFP)
	w.bool(e.requireCert)
	w.str(e.certFP)
	w.strs(e.externalKeys)
	w.strs(e.fileCerts)
	w.u64(uint64(len(e.factors)))
	for _, f := range e.factors {
		f.encode(w)
	}
	w.bytes(e.unprovable[:])
}

func (e endpointIdentity) provable() bool { return e.unprovable == [16]byte{} }

// AuthIdentity is the immutable, non-serializable identity of one
// authenticated SSH transport (P2-11 B.11). Two transports are the same
// identity only when their canonical encodings are byte-for-byte equal.
type AuthIdentity struct {
	epoch     *scopeEpoch // recovery provenance, excluded from factor equality
	enc       []byte
	key       [32]byte
	header    identityHeader
	endpoints []endpointIdentity // outermost hop first, target (or transit tail) last
}

type identityHeader struct {
	accountScope      string
	accountGeneration uint64
	engine            string
	peerNode, peerSvc string
	dialCommand       [32]byte
	knownHosts        string
}

func (h identityHeader) encode(w *identityWriter) {
	w.u64(authIdentityVersion)
	w.str(h.accountScope)
	w.u64(h.accountGeneration)
	w.str(h.engine)
	w.str(h.peerNode)
	w.str(h.peerSvc)
	w.bytes(h.dialCommand[:])
	w.str(h.knownHosts)
}

func newAuthIdentity(h identityHeader, endpoints []endpointIdentity) AuthIdentity {
	w := &identityWriter{}
	h.encode(w)
	w.u64(uint64(len(endpoints)))
	for _, e := range endpoints {
		e.encode(w)
	}
	mac := hmac.New(sha256.New, identityProcessKey[:])
	_, _ = mac.Write([]byte("airtty/auth/identity/v1"))
	_, _ = mac.Write(w.buf)
	id := AuthIdentity{enc: w.buf, header: h, endpoints: slices.Clone(endpoints)}
	copy(id.key[:], mac.Sum(nil))
	return id
}

// IsZero reports whether id is unset.
func (id AuthIdentity) IsZero() bool { return len(id.enc) == 0 }

// Declaration returns the declaration id was authenticated under.
func (id AuthIdentity) Declaration() AuthDeclaration {
	if id.IsZero() {
		return AuthDeclaration{}
	}
	return newAuthDeclaration(id.header, id.endpoints)
}

// Provable reports whether every successful authentication step of id was
// attributed to known factors (K1-5). An unprovable identity still names its
// own transport, but is never recovered, merged or borrowed as transit.
func (id AuthIdentity) Provable() bool {
	for _, e := range id.endpoints {
		if !e.provable() {
			return false
		}
	}
	return !id.IsZero()
}

// Equal compares the complete canonical encodings.
func (id AuthIdentity) Equal(o AuthIdentity) bool {
	return !id.IsZero() && id.key == o.key && bytes.Equal(id.enc, o.enc)
}

// IndexKey returns an internal map key. It is never a substitute for Equal.
func (id AuthIdentity) IndexKey() string { return hex.EncodeToString(id.key[:]) }

// RecordID returns the stable record ID of the final endpoint.
func (id AuthIdentity) RecordID() string {
	if len(id.endpoints) == 0 {
		return ""
	}
	return id.endpoints[len(id.endpoints)-1].recordID
}

// TrustIdentities lists every endpoint's trust identity, including the
// revision its host key was verified under (K5-4).
func (id AuthIdentity) TrustIdentities() []TrustIdentity {
	out := make([]TrustIdentity, 0, len(id.endpoints))
	for _, e := range id.endpoints {
		out = append(out, e.trust)
	}
	return out
}

// AccountScope returns the account scope and generation bound into id.
func (id AuthIdentity) AccountScope() (string, uint64) {
	return id.header.accountScope, id.header.accountGeneration
}

// IsTransit reports whether id identifies a jump-hop transit transport.
func (id AuthIdentity) IsTransit() bool {
	return len(id.endpoints) > 0 && id.endpoints[len(id.endpoints)-1].role == identityRoleTransit
}

// prefix returns the transit identity of jump hop i (0-based, outermost first).
func (id AuthIdentity) prefix(i int) (AuthIdentity, bool) {
	if i < 0 || i >= len(id.endpoints)-1 {
		return AuthIdentity{}, false
	}
	return newAuthIdentity(id.header, id.endpoints[:i+1]), true
}

// String never reveals the encoding.
func (id AuthIdentity) String() string { return "AuthIdentity(<redacted>)" }

// GoString never reveals the encoding.
func (id AuthIdentity) GoString() string { return id.String() }

// MarshalJSON refuses serialization (P2-11 B.11).
func (AuthIdentity) MarshalJSON() ([]byte, error) { return nil, errIdentityNotSerializable }

type identityError string

func (e identityError) Error() string { return string(e) }

const errIdentityNotSerializable = identityError("auth identity must not be serialized")

// passwordTag is the epoch-scoped, domain-separated HMAC of a password bound to
// an endpoint scope. No plain digest of a password exists anywhere.
func passwordTag(scope string, password []byte) [32]byte {
	mac := hmac.New(sha256.New, identityProcessKey[:])
	w := &identityWriter{}
	w.str("airtty/auth/password/v1")
	w.str(scope)
	w.bytes(password)
	_, _ = mac.Write(w.buf)
	clear(w.buf)
	var out [32]byte
	copy(out[:], mac.Sum(nil))
	return out
}

func publicKeyFP(pub ssh.PublicKey) string {
	if pub == nil {
		return ""
	}
	return ssh.FingerprintSHA256(pub)
}

func canonicalHost(host string) string {
	return strings.ToLower(strings.TrimSuffix(strings.TrimPrefix(strings.TrimSpace(host), "["), "]"))
}

// identityWriter is a typed, length-prefixed canonical encoder.
type identityWriter struct{ buf []byte }

func (w *identityWriter) bytes(b []byte) {
	w.buf = binary.BigEndian.AppendUint32(w.buf, uint32(len(b)))
	w.buf = append(w.buf, b...)
}
func (w *identityWriter) str(s string) { w.bytes([]byte(s)) }
func (w *identityWriter) u64(v uint64) { w.buf = binary.BigEndian.AppendUint64(w.buf, v) }
func (w *identityWriter) bool(b bool) {
	if b {
		w.buf = append(w.buf, 1)
	} else {
		w.buf = append(w.buf, 0)
	}
}
func (w *identityWriter) strs(list []string) {
	w.u64(uint64(len(list)))
	for _, s := range list {
		w.str(s)
	}
}
