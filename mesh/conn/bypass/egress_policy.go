package bypass

import (
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"

	"sshmon/mesh/proto"
)

// Exact frozen ACC-00-interface.md §4.3 egress types aliased directly to mesh/proto
// so all Go packages share one identical type set with zero conversion glue.
type (
	EgressPurpose      = proto.EgressPurpose
	EgressMode         = proto.EgressMode
	DialEgressDecision = proto.DialEgressDecision
	EgressPolicy       = proto.EgressPolicy
)

const (
	EgressDirectSSH    = proto.EgressDirectSSH
	EgressMeshPeer     = proto.EgressMeshPeer
	EgressCoordination = proto.EgressCoordination
	EgressRelayUDP     = proto.EgressRelayUDP
	EgressRelayWSS     = proto.EgressRelayWSS
	EgressSTUN         = proto.EgressSTUN
	EgressDNS          = proto.EgressDNS

	EgressBypassStrict     = proto.EgressBypassStrict
	EgressBypassBestEffort = proto.EgressBypassBestEffort
	EgressDirectOS         = proto.EgressDirectOS
)

// ErrRouteUnavailable is the sentinel returned when strict TUN bypass fails closed
// (physical interface bind unavailable/rejected, no physical uplink to escape a proxy
// TUN, or no authorized non-fake DNS resolver). mesh/conn.ErrRouteUnavailable aliases
// this sentinel so conn.ToAPIError maps it directly to ErrCodeRouteUnavailable.
var ErrRouteUnavailable = errors.New("mesh peer offline or no route available")

// RouteUnavailableError describes a strict-egress fail-closed refusal without
// unwrapping underlying timeout/net.Error causes that would misclassify it away
// from ErrCodeRouteUnavailable.
type RouteUnavailableError struct {
	Purpose EgressPurpose
	Reason  string
	Detail  string
}

func (e *RouteUnavailableError) Error() string {
	var b strings.Builder
	b.WriteString("route unavailable")
	if e.Purpose != "" {
		b.WriteString(" (")
		b.WriteString(string(e.Purpose))
		b.WriteString(")")
	}
	if e.Reason != "" {
		b.WriteString(": ")
		b.WriteString(e.Reason)
	}
	if e.Detail != "" {
		b.WriteString(": ")
		b.WriteString(e.Detail)
	}
	return b.String()
}

func (e *RouteUnavailableError) Unwrap() error { return ErrRouteUnavailable }

func (e *RouteUnavailableError) Is(target error) bool { return target == ErrRouteUnavailable }

// RouteUnavailable constructs a typed fail-closed egress error matching ErrRouteUnavailable.
func RouteUnavailable(purpose EgressPurpose, reason string, err error) error {
	detail := ""
	if err != nil {
		detail = strings.TrimSpace(err.Error())
	}
	return &RouteUnavailableError{
		Purpose: purpose,
		Reason:  strings.TrimSpace(reason),
		Detail:  detail,
	}
}

// CanonicalDirectSSHHostKey computes the canonical host key required by ACC-00-interface.md §4.3:
// serverRecordID when present, otherwise normalized lowercase host:port (default port 22).
func CanonicalDirectSSHHostKey(serverRecordID, host string, port int) string {
	if id := strings.TrimSpace(serverRecordID); id != "" {
		return id
	}
	h := strings.TrimSpace(host)
	if strings.HasPrefix(h, "[") && strings.HasSuffix(h, "]") {
		h = h[1 : len(h)-1]
	}
	h = strings.ToLower(strings.TrimSpace(h))
	if h == "" {
		return ""
	}
	if port <= 0 || port > 65535 {
		port = 22
	}
	return net.JoinHostPort(h, strconv.Itoa(port))
}

// PolicySnapshot is the immutable input state consumed by PolicyResolver.
// The zero value is completely fail-safe: DirectOS mode, public DNS fallback off,
// public STUN off, coordinator built-in STUN enabled.
type PolicySnapshot struct {
	BypassTUNSupported      bool
	DirectSSHBypass         bool
	DirectSSHPerHost        map[string]proto.BypassOverride
	MeshBypass              bool
	StrictEgress            bool
	AllowPublicDNSFallback  bool
	AllowPublicSTUN         bool
	CoordinatorSTUNDisabled bool
	LoopbackServer          bool
}

// PolicyResolver is the single canonical EgressPolicy implementation owned by HARD-P0-5.
type PolicyResolver struct {
	snapshot func() PolicySnapshot
}

var _ EgressPolicy = (*PolicyResolver)(nil)

// NewPolicyResolver returns an EgressPolicy backed by snapshot.
func NewPolicyResolver(snapshot func() PolicySnapshot) *PolicyResolver {
	return &PolicyResolver{snapshot: snapshot}
}

func (r *PolicyResolver) currentSnapshot() PolicySnapshot {
	if r == nil || r.snapshot == nil {
		return PolicySnapshot{}
	}
	return r.snapshot()
}

// StrictEgressEnabled reports whether the active policy requests fail-closed strict bypass.
func (r *PolicyResolver) StrictEgressEnabled() bool {
	return r.currentSnapshot().StrictEgress
}

// ResolveDialPolicy classifies outbound egress strictly by EgressPurpose (§4.3).
// DirectSSH bypass (global DirectSSHBypass + per-host DirectSSHPerHost) is completely
// decoupled from global MeshBypass (meshPeer, coordination, relayUDP, relayWSS, stun, dns).
func (r *PolicyResolver) ResolveDialPolicy(purpose EgressPurpose, canonicalHostKey string) DialEgressDecision {
	snap := r.currentSnapshot()
	allowCoordSTUN := !snap.CoordinatorSTUNDisabled

	switch purpose {
	case EgressDirectSSH:
		hostKey := strings.TrimSpace(canonicalHostKey)
		bypassRequested := snap.DirectSSHBypass
		if hostKey != "" && snap.DirectSSHPerHost != nil {
			switch snap.DirectSSHPerHost[hostKey].Effective() {
			case proto.BypassOn:
				bypassRequested = true
			case proto.BypassOff:
				bypassRequested = false
			}
		}
		return DialEgressDecision{
			Mode:                   egressModeForPolicy(bypassRequested, snap.BypassTUNSupported, snap.StrictEgress),
			AllowPublicDNSFallback: snap.AllowPublicDNSFallback,
			AllowPublicSTUN:        false,
			AllowCoordinatorSTUN:   allowCoordSTUN,
			CanonicalHostKey:       hostKey,
		}

	case EgressMeshPeer, EgressCoordination, EgressRelayUDP, EgressRelayWSS, EgressSTUN, EgressDNS:
		bypassRequested := snap.MeshBypass && !snap.LoopbackServer
		allowPublicSTUN := purpose == EgressSTUN && snap.AllowPublicSTUN && !snap.LoopbackServer
		return DialEgressDecision{
			Mode:                   egressModeForPolicy(bypassRequested, snap.BypassTUNSupported, snap.StrictEgress),
			AllowPublicDNSFallback: snap.AllowPublicDNSFallback,
			AllowPublicSTUN:        allowPublicSTUN,
			AllowCoordinatorSTUN:   allowCoordSTUN,
			CanonicalHostKey:       "",
		}

	default:
		// Unknown purpose fails safe to OS routing with zero third-party leaks.
		return DialEgressDecision{
			Mode:                   EgressDirectOS,
			AllowPublicDNSFallback: false,
			AllowPublicSTUN:        false,
			AllowCoordinatorSTUN:   allowCoordSTUN,
			CanonicalHostKey:       "",
		}
	}
}

// egressModeForPolicy preserves explicit Strict intent even when BypassTUNSupported is
// false so unsupported platforms (e.g. iOS) fail closed with ErrRouteUnavailable rather
// than silently downgrading to EgressDirectOS (HARD-P0-5 / ACC-00-interface.md §4.3).
func egressModeForPolicy(bypassRequested, bypassSupported, strict bool) EgressMode {
	if !bypassRequested {
		return EgressDirectOS
	}
	if strict {
		return EgressBypassStrict
	}
	if !bypassSupported {
		return EgressDirectOS
	}
	return EgressBypassBestEffort
}

// ApplyDirectSSHOverride applies a per-request ConnectionTarget.BypassOverride on top of a
// resolved EgressDirectSSH DialEgressDecision while preserving strictness and DNS policy.
func ApplyDirectSSHOverride(decision DialEgressDecision, bypassSupported, strictEgress bool, override proto.BypassOverride) DialEgressDecision {
	switch override.Effective() {
	case proto.BypassOn:
		if strictEgress || decision.Mode == EgressBypassStrict {
			decision.Mode = EgressBypassStrict
		} else if bypassSupported {
			decision.Mode = EgressBypassBestEffort
		} else {
			decision.Mode = EgressDirectOS
		}
	case proto.BypassOff:
		decision.Mode = EgressDirectOS
	}
	return decision
}

// EffectiveDecision normalizes DialOptions into a DialEgressDecision.
// When o.Decision.Mode is valid it is honored directly; otherwise legacy o.Bypass maps to
// best-effort bypass with AllowPublicDNSFallback strictly disabled by default.
func EffectiveDecision(o DialOptions) DialEgressDecision {
	if o.Decision.Mode.Valid() {
		return o.Decision
	}
	mode := EgressDirectOS
	if o.Bypass {
		mode = EgressBypassBestEffort
	}
	return DialEgressDecision{
		Mode:                   mode,
		AllowPublicDNSFallback: o.Decision.AllowPublicDNSFallback,
		AllowPublicSTUN:        o.Decision.AllowPublicSTUN,
		AllowCoordinatorSTUN:   o.Decision.AllowCoordinatorSTUN,
		CanonicalHostKey:       o.Decision.CanonicalHostKey,
	}
}

func effectivePurpose(p EgressPurpose) EgressPurpose {
	if p.Valid() {
		return p
	}
	return EgressDirectSSH
}

func formatStrictBindErr(purpose EgressPurpose, ifIndex int, err error) error {
	return RouteUnavailable(purpose, fmt.Sprintf("physical interface bind (ifIndex=%d) failed", ifIndex), err)
}
