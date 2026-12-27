package proto

import (
	"errors"
	"fmt"
	"strings"
)

// EgressPurpose classifies every outbound network dial for centralized HARD-P0-5 egress policy (§4.3).
type EgressPurpose string

const (
	EgressDirectSSH    EgressPurpose = "directSSH"
	EgressMeshPeer     EgressPurpose = "meshPeer"
	EgressCoordination EgressPurpose = "coordination"
	EgressRelayUDP     EgressPurpose = "relayUDP"
	EgressRelayWSS     EgressPurpose = "relayWSS"
	EgressSTUN         EgressPurpose = "stun"
	EgressDNS          EgressPurpose = "dns"
)

func (p EgressPurpose) Valid() bool {
	switch p {
	case EgressDirectSSH, EgressMeshPeer, EgressCoordination,
		EgressRelayUDP, EgressRelayWSS, EgressSTUN, EgressDNS:
		return true
	default:
		return false
	}
}

func (p *EgressPurpose) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "egressPurpose")
	if err != nil {
		return err
	}
	purpose := EgressPurpose(v)
	if !purpose.Valid() {
		return fmt.Errorf("invalid egressPurpose %q", v)
	}
	*p = purpose
	return nil
}

// EgressMode specifies how a socket binds relative to TUN/VPN interfaces (§4.3).
type EgressMode string

const (
	EgressBypassStrict     EgressMode = "bypassStrict"
	EgressBypassBestEffort EgressMode = "bypassBestEffort"
	EgressDirectOS         EgressMode = "directOS"
)

func (m EgressMode) Valid() bool {
	return m == EgressBypassStrict || m == EgressBypassBestEffort || m == EgressDirectOS
}

func (m *EgressMode) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "egressMode")
	if err != nil {
		return err
	}
	mode := EgressMode(v)
	if !mode.Valid() {
		return fmt.Errorf("invalid egressMode %q", v)
	}
	*m = mode
	return nil
}

// DialEgressDecision is returned by EgressPolicy.ResolveDialPolicy (§4.3).
type DialEgressDecision struct {
	Mode                   EgressMode `json:"mode"`
	AllowPublicDNSFallback bool       `json:"allowPublicDnsFallback"`
	AllowPublicSTUN        bool       `json:"allowPublicStun"`
	AllowCoordinatorSTUN   bool       `json:"allowCoordinatorStun"`
	CanonicalHostKey       string     `json:"canonicalHostKey,omitempty"`
}

func (d DialEgressDecision) Validate() error {
	if !d.Mode.Valid() {
		return fmt.Errorf("invalid egress mode %q", d.Mode)
	}
	return nil
}

// ValidateForPurpose verifies canonicalHostKey matches §4.3 (non-empty for directSSH, empty for global Mesh purposes).
func (d DialEgressDecision) ValidateForPurpose(purpose EgressPurpose) error {
	if !purpose.Valid() {
		return fmt.Errorf("invalid egress purpose %q", purpose)
	}
	if err := d.Validate(); err != nil {
		return err
	}
	if purpose == EgressDirectSSH {
		if strings.TrimSpace(d.CanonicalHostKey) == "" {
			return errors.New("directSSH egress decision requires canonicalHostKey")
		}
	} else if d.CanonicalHostKey != "" {
		return fmt.Errorf("egress purpose %q must not set canonicalHostKey", purpose)
	}
	return nil
}

// EgressPolicy is owned exclusively by HARD-P0-5 and consumed read-only by ACC (§4.3).
type EgressPolicy interface {
	ResolveDialPolicy(purpose EgressPurpose, canonicalHostKey string) DialEgressDecision
}

// ConnectionScopeKind distinguishes local direct connections from Mesh-dependent ones (§5.1).
type ConnectionScopeKind string

const (
	ScopeLocal ConnectionScopeKind = "local"
	ScopeMesh  ConnectionScopeKind = "mesh"
)

func (k ConnectionScopeKind) Valid() bool {
	return k == ScopeLocal || k == ScopeMesh
}

func (k *ConnectionScopeKind) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "connectionScopeKind")
	if err != nil {
		return err
	}
	kind := ConnectionScopeKind(v)
	if !kind.Valid() {
		return fmt.Errorf("invalid connectionScopeKind %q", v)
	}
	*k = kind
	return nil
}

// ConnScopeKey is a pure comparable value type used as a ConnKey prefix (§5.1).
type ConnScopeKey struct {
	Kind              ConnectionScopeKind `json:"kind"`
	LocalHostID       LocalHostID         `json:"localHostId"`
	ServerFingerprint SHA256Fingerprint   `json:"serverFingerprint,omitempty"`
	UserID            string              `json:"userId,omitempty"`
	OnlineSessionID   OnlineSessionID     `json:"onlineSessionId,omitempty"`
}

// LocalConnScopeKey constructs a local scope key unaffected by Mesh logout or account switch.
func LocalConnScopeKey(localHostID LocalHostID) ConnScopeKey {
	return ConnScopeKey{Kind: ScopeLocal, LocalHostID: localHostID}
}

// MeshConnScopeKey constructs a Mesh scope key bound to a specific MeshPrincipal and OnlineSessionID.
func MeshConnScopeKey(localHostID LocalHostID, principal MeshPrincipal, onlineSessionID OnlineSessionID) ConnScopeKey {
	return ConnScopeKey{
		Kind:              ScopeMesh,
		LocalHostID:       localHostID,
		ServerFingerprint: principal.ServerFingerprint,
		UserID:            principal.UserID,
		OnlineSessionID:   onlineSessionID,
	}
}

func (k ConnScopeKey) Validate() error {
	if !k.LocalHostID.Valid() {
		return fmt.Errorf("invalid connScopeKey localHostId %q", k.LocalHostID)
	}
	switch k.Kind {
	case ScopeLocal:
		if k.ServerFingerprint != "" || k.UserID != "" || k.OnlineSessionID != "" {
			return errors.New("local connScopeKey must not set serverFingerprint, userId, or onlineSessionId")
		}
		return nil
	case ScopeMesh:
		if !k.ServerFingerprint.Valid() {
			return fmt.Errorf("mesh connScopeKey requires valid serverFingerprint, got %q", k.ServerFingerprint)
		}
		if !ValidImmutableUserID(k.UserID) {
			return fmt.Errorf("mesh connScopeKey requires valid userId, got %q", k.UserID)
		}
		if !k.OnlineSessionID.Valid() {
			return fmt.Errorf("mesh connScopeKey requires valid onlineSessionId, got %q", k.OnlineSessionID)
		}
		return nil
	default:
		return fmt.Errorf("invalid connScopeKey kind %q", k.Kind)
	}
}
