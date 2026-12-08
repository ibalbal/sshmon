package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

// RouteKind describes the transport path selected by the AirTTY connection planner.
// Host-level Mesh service selection (hostSSH vs subnet) is carried separately by PeerService.
type RouteKind string

const (
	RouteLocal      RouteKind = "local"
	RouteDirect     RouteKind = "direct"
	RouteLAN        RouteKind = "lan"
	RouteMeshDirect RouteKind = "meshDirect"
	RouteMeshRelay  RouteKind = "meshRelay"
	RouteJump       RouteKind = "jump"
)

// Valid reports whether k is one of the 6 frozen RouteKind values.
func (k RouteKind) Valid() bool {
	switch k {
	case RouteLocal, RouteDirect, RouteLAN, RouteMeshDirect, RouteMeshRelay, RouteJump:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into RouteKind, rejecting legacy
// or unknown values such as "hostSSH".
func (k *RouteKind) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "route kind")
	if err != nil {
		return err
	}
	v := RouteKind(s)
	if !v.Valid() {
		return fmt.Errorf("invalid route kind %q", s)
	}
	*k = v
	return nil
}

// Engine identifies the SSH implementation selected by the planner.
// RouteLocal uses an empty Engine (""), because netd opens a local PTY directly.
type Engine string

const (
	EngineSSHCore Engine = "sshcore"
	EngineOpenSSH Engine = "openssh"
	// EngineNetd is a native netd-to-netd peer service over Mesh (no sshd).
	// Only valid with PeerServicePeer on lan/meshDirect/meshRelay.
	EngineNetd Engine = "netd"
)

// Valid reports whether e is a recognized Engine value (including "" for RouteLocal).
func (e Engine) Valid() bool {
	switch e {
	case "", EngineSSHCore, EngineOpenSSH, EngineNetd:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into Engine.
func (e *Engine) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "engine")
	if err != nil {
		return err
	}
	v := Engine(s)
	if !v.Valid() {
		return fmt.Errorf("invalid engine %q", s)
	}
	*e = v
	return nil
}

// BypassOverride leaves TUN bypass policy inherited or explicitly enables/disables it.
// Precedence: Target.BypassOverride -> preferences.perHost[serverId] -> preferences.bypassTUN.
// Empty string "" is normalized to BypassInherit; any other unknown value is invalid (HTTP 400).
type BypassOverride string

const (
	BypassInherit BypassOverride = "inherit"
	BypassOn      BypassOverride = "on"
	BypassOff     BypassOverride = "off"
)

// Valid reports whether b is empty (equivalent to inherit) or one of inherit/on/off.
func (b BypassOverride) Valid() bool {
	switch b {
	case "", BypassInherit, BypassOn, BypassOff:
		return true
	default:
		return false
	}
}

// Effective returns BypassInherit when b is empty, otherwise b.
func (b BypassOverride) Effective() BypassOverride {
	if b == "" {
		return BypassInherit
	}
	return b
}

// UnmarshalJSON decodes a strict JSON string into BypassOverride, normalizing ""
// to BypassInherit and rejecting non-string tokens or unrecognized values.
func (b *BypassOverride) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "bypassOverride")
	if err != nil {
		return err
	}
	v := BypassOverride(s)
	if !v.Valid() {
		return fmt.Errorf("invalid bypassOverride %q", s)
	}
	*b = v.Effective()
	return nil
}

// PeerService identifies the target service on a Mesh peer.
// Set only for Mesh targets; non-Mesh targets leave it empty.
type PeerService string

const (
	PeerServiceHostSSH PeerService = "hostSSH"
	PeerServiceSubnet  PeerService = "subnet"
	// PeerServicePeer targets the peer's own netd services (PEER_PTY,
	// PEER_METRICS, PEER_EXEC) without any sshd.
	PeerServicePeer PeerService = "peer"
)

// Valid reports whether p is empty or one of hostSSH/subnet/peer.
func (p PeerService) Valid() bool {
	switch p {
	case "", PeerServiceHostSSH, PeerServiceSubnet, PeerServicePeer:
		return true
	default:
		return false
	}
}

// UnmarshalJSON decodes a strict JSON string into PeerService.
func (p *PeerService) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "peerService")
	if err != nil {
		return err
	}
	v := PeerService(s)
	if !v.Valid() {
		return fmt.Errorf("invalid peerService %q", s)
	}
	*p = v
	return nil
}

// RouteInfo reports an observed route, rather than an intended preference.
// For Kind == RouteLocal, Engine is empty and omitted on the wire.
type RouteInfo struct {
	Kind        RouteKind   `json:"kind"`
	Engine      Engine      `json:"engine,omitempty"`
	Via         []string    `json:"via,omitempty"` // Outermost to innermost.
	RTTms       int         `json:"rttMs"`         // -1 means unknown.
	BypassTUN   bool        `json:"bypassTUN"`     // True only if actually bound.
	Interface   string      `json:"interface,omitempty"`
	PeerService PeerService `json:"peerService,omitempty"` // Set only for Mesh targets.
	ObservedAt  time.Time   `json:"observedAt"`
}

// Validate checks frozen Kind/Engine/PeerService combinations and RTT bounds.
func (r RouteInfo) Validate() error {
	if err := validateKindEnginePeerService(r.Kind, r.Engine, r.PeerService); err != nil {
		return err
	}
	if r.RTTms < -1 {
		return fmt.Errorf("rttMs must be >= -1, got %d", r.RTTms)
	}
	if r.Kind == RouteLocal && (r.BypassTUN || r.Interface != "" || len(r.Via) > 0) {
		return errors.New("local route cannot set bypassTUN, interface, or via")
	}
	return nil
}

// RouteStep is one candidate in dialing order, with bypass policy resolved.
// For Kind == RouteLocal, Engine is empty and omitted on the wire.
type RouteStep struct {
	Kind        RouteKind   `json:"kind"`
	Engine      Engine      `json:"engine,omitempty"`
	Via         []string    `json:"via,omitempty"`
	BypassTUN   bool        `json:"bypassTUN"`
	PeerService PeerService `json:"peerService,omitempty"`
}

// Validate checks frozen Kind/Engine/PeerService combinations.
func (s RouteStep) Validate() error {
	if err := validateKindEnginePeerService(s.Kind, s.Engine, s.PeerService); err != nil {
		return err
	}
	if s.Kind == RouteLocal && (s.BypassTUN || len(s.Via) > 0) {
		return errors.New("local route step cannot set bypassTUN or via")
	}
	return nil
}

func validateKindEnginePeerService(kind RouteKind, engine Engine, svc PeerService) error {
	if !kind.Valid() {
		return fmt.Errorf("invalid route kind %q", kind)
	}
	if !engine.Valid() {
		return fmt.Errorf("invalid engine %q", engine)
	}
	if !svc.Valid() {
		return fmt.Errorf("invalid peerService %q", svc)
	}
	if kind == RouteLocal {
		if engine != "" {
			return fmt.Errorf("local route must have empty engine, got %q", engine)
		}
		if svc != "" {
			return fmt.Errorf("local route must have empty peerService, got %q", svc)
		}
		return nil
	}
	if engine == EngineNetd || svc == PeerServicePeer {
		if engine != EngineNetd || svc != PeerServicePeer {
			return fmt.Errorf("engine netd and peerService peer must be used together (got engine %q, peerService %q)", engine, svc)
		}
		if kind != RouteLAN && kind != RouteMeshDirect && kind != RouteMeshRelay {
			return fmt.Errorf("engine netd requires a lan/meshDirect/meshRelay route, got %q", kind)
		}
		return nil
	}
	if engine != EngineSSHCore && engine != EngineOpenSSH {
		return fmt.Errorf("route kind %q requires engine sshcore or openssh, got %q", kind, engine)
	}
	if kind == RouteDirect && svc != "" {
		return fmt.Errorf("direct route must not set peerService %q", svc)
	}
	return nil
}

func unmarshalStrictJSONString(data []byte, field string) (string, error) {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || trimmed[0] != '"' {
		return "", fmt.Errorf("%s must be a JSON string", field)
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err != nil {
		return "", fmt.Errorf("invalid %s: %w", field, err)
	}
	return s, nil
}
