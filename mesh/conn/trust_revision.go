package conn

import (
	"context"
	"strconv"
	"strings"
)

// TrustRevisionChange is one advance of an endpoint's trust revision at the
// single trust commit point (P2-11 B.21 K5-4): a host key replaced, removed or
// reset. Accepting an unknown host for the first time is not a change.
type TrustRevisionChange struct {
	Host     string // canonical trust name (lowercase, no brackets)
	Port     int
	Revision uint64
	// Initiator is the trust-initiator value of the handshake whose user
	// confirmed the replacement (WithTrustInitiator), or nil.
	Initiator any
}

type trustInitiatorKey struct{}

// WithTrustInitiator marks ctx as belonging to the new authentication v: a
// host key replacement the user confirms inside that authentication's
// handshake reports v as its initiator.
func WithTrustInitiator(ctx context.Context, v any) context.Context {
	return context.WithValue(ctx, trustInitiatorKey{}, v)
}

func trustInitiatorFrom(ctx context.Context) any {
	if ctx == nil {
		return nil
	}
	return ctx.Value(trustInitiatorKey{})
}

// CanonicalTrustName is the revision key form of a trust host name.
func CanonicalTrustName(host string) string {
	return strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
}

func trustRevisionKey(host string, port int) string {
	return CanonicalTrustName(host) + "\x00" + strconv.Itoa(normalizePort(port))
}

// SetRevisionObserver installs the single observer of trust revision
// advances. It is called after the write committed, outside the store lock.
func (s *FileTrustStore) SetRevisionObserver(fn func(TrustRevisionChange)) {
	s.mu.Lock()
	s.observer = fn
	s.mu.Unlock()
}

// Revision returns the current trust revision of (host, port).
func (s *FileTrustStore) Revision(host string, port int) uint64 {
	if s == nil {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.revisions[trustRevisionKey(host, port)]
}

// advanceRevisionLocked advances (host, port) under s.mu and returns the
// change to notify once s.mu is released.
func (s *FileTrustStore) advanceRevisionLocked(host string, port int, initiator any) (TrustRevisionChange, func(TrustRevisionChange)) {
	if s.revisions == nil {
		s.revisions = make(map[string]uint64)
	}
	key := trustRevisionKey(host, port)
	s.revisions[key]++
	return TrustRevisionChange{Host: CanonicalTrustName(host), Port: normalizePort(port), Revision: s.revisions[key], Initiator: initiator}, s.observer
}

func notifyTrustChange(change TrustRevisionChange, observer func(TrustRevisionChange)) {
	if observer != nil && change.Revision != 0 {
		observer(change)
	}
}
