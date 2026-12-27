package proto

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"time"
)

// GrantResource is the immutable resource binding frozen on a server-issued Grant (§2.4, §3.4).
type GrantResource struct {
	Kind            AccessResourceKind `json:"kind"`
	HostLocalHostID LocalHostID        `json:"hostLocalHostId"`
	HostNodeID      NodeID             `json:"hostNodeId"`
	HostSessionID   string             `json:"hostSessionId,omitempty"`
	ShellGeneration uint64             `json:"shellGeneration,omitempty"`
}

func (r GrantResource) Validate() error {
	if !r.HostLocalHostID.Valid() {
		return fmt.Errorf("invalid grant resource hostLocalHostId %q", r.HostLocalHostID)
	}
	if !r.HostNodeID.Valid() {
		return fmt.Errorf("invalid grant resource hostNodeId %q", r.HostNodeID)
	}
	switch r.Kind {
	case AccessResourceHost:
		if r.HostSessionID != "" || r.ShellGeneration != 0 {
			return errors.New("host grant resource must not set hostSessionId or shellGeneration")
		}
		return nil
	case AccessResourceTerminalSession:
		if strings.TrimSpace(r.HostSessionID) == "" {
			return errors.New("terminalSession grant resource requires hostSessionId")
		}
		if r.ShellGeneration == 0 {
			return errors.New("terminalSession grant resource requires shellGeneration > 0")
		}
		return nil
	default:
		return fmt.Errorf("invalid grant resource kind %q", r.Kind)
	}
}

// AuthSnapshotPeer describes one authoritative peer entry in AuthSnapshot (§2.8 #1, §3.4, §4.1).
type AuthSnapshotPeer struct {
	Principal            MeshPrincipal     `json:"principal"`
	NodeID               NodeID            `json:"nodeId"`
	PublicKeyFingerprint SHA256Fingerprint `json:"publicKeyFingerprint"`
	Approved             bool              `json:"approved"`
	Online               bool              `json:"online"`
	OnlineSessionID      OnlineSessionID   `json:"onlineSessionId,omitempty"`
	PrivacyMode          PrivacyMode       `json:"privacyMode"`
	PrivacyRevision      uint64            `json:"privacyRevision"`
	RouteEndpoints       []string          `json:"routeEndpoints"`
}

func (p AuthSnapshotPeer) Validate() error {
	if err := p.Principal.Validate(); err != nil {
		return err
	}
	if !p.NodeID.Valid() {
		return fmt.Errorf("invalid peer nodeId %q", p.NodeID)
	}
	if !p.PublicKeyFingerprint.Valid() {
		return fmt.Errorf("invalid peer publicKeyFingerprint %q", p.PublicKeyFingerprint)
	}
	if !p.PrivacyMode.Valid() {
		return fmt.Errorf("invalid peer privacyMode %q", p.PrivacyMode)
	}
	if p.PrivacyRevision == 0 {
		return errors.New("peer privacyRevision must be > 0")
	}
	if p.Online {
		if !p.OnlineSessionID.Valid() {
			return errors.New("online peer requires valid onlineSessionId")
		}
	} else {
		if p.OnlineSessionID != "" {
			return errors.New("offline peer must not carry onlineSessionId")
		}
		if len(p.RouteEndpoints) > 0 {
			return errors.New("offline peer must not carry routeEndpoints")
		}
	}
	if p.PrivacyMode == PrivacyModeRelayOnly && len(p.RouteEndpoints) > 0 {
		return errors.New("relayOnly peer must not carry routeEndpoints")
	}
	for i, ep := range p.RouteEndpoints {
		ap, err := netip.ParseAddrPort(ep)
		if err != nil || !ap.Addr().IsValid() || ap.Port() == 0 {
			return fmt.Errorf("routeEndpoints[%d] invalid addr:port %q", i, ep)
		}
	}
	return nil
}

func (p *AuthSnapshotPeer) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"principal": {}, "nodeId": {}, "publicKeyFingerprint": {},
		"approved": {}, "online": {}, "onlineSessionId": {},
		"privacyMode": {}, "privacyRevision": {}, "routeEndpoints": {},
	}); err != nil {
		return err
	}
	var raw struct {
		Principal            *MeshPrincipal     `json:"principal"`
		NodeID               *NodeID            `json:"nodeId"`
		PublicKeyFingerprint *SHA256Fingerprint `json:"publicKeyFingerprint"`
		Approved             *bool              `json:"approved"`
		Online               *bool              `json:"online"`
		OnlineSessionID      *OnlineSessionID   `json:"onlineSessionId,omitempty"`
		PrivacyMode          *PrivacyMode       `json:"privacyMode"`
		PrivacyRevision      *uint64            `json:"privacyRevision"`
		RouteEndpoints       *[]string          `json:"routeEndpoints"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.Principal == nil || raw.NodeID == nil || raw.PublicKeyFingerprint == nil ||
		raw.Approved == nil || raw.Online == nil || raw.PrivacyMode == nil ||
		raw.PrivacyRevision == nil || raw.RouteEndpoints == nil || *raw.RouteEndpoints == nil {
		return errors.New("authSnapshotPeer missing required field or null routeEndpoints")
	}
	out := AuthSnapshotPeer{
		Principal:            *raw.Principal,
		NodeID:               *raw.NodeID,
		PublicKeyFingerprint: *raw.PublicKeyFingerprint,
		Approved:             *raw.Approved,
		Online:               *raw.Online,
		PrivacyMode:          *raw.PrivacyMode,
		PrivacyRevision:      *raw.PrivacyRevision,
		RouteEndpoints:       *raw.RouteEndpoints,
	}
	if raw.OnlineSessionID != nil {
		out.OnlineSessionID = *raw.OnlineSessionID
	}
	if err := out.Validate(); err != nil {
		return err
	}
	*p = out
	return nil
}

// AuthSnapshotGrant describes one authoritative share grant in AuthSnapshot (§2.8 #1, §3.4).
type AuthSnapshotGrant struct {
	ShareID                ShareID        `json:"shareId"`
	GrantID                GrantID        `json:"grantId"`
	GranteePrincipal       MeshPrincipal  `json:"granteePrincipal"`
	Resource               GrantResource  `json:"resource"`
	Capabilities           []CapabilityID `json:"capabilities"`
	AllowedPorts           []uint16       `json:"allowedPorts,omitempty"`
	AllowedCIDRs           []string       `json:"allowedCidrs,omitempty"`
	MaxConcurrentAccess    int            `json:"maxConcurrentAccess"`
	RequireConfirmEachTime bool           `json:"requireConfirmEachTime"`
	CrossAccountRelayOnly  bool           `json:"crossAccountRelayOnly"`
	GrantExpiresAt         time.Time      `json:"grantExpiresAt"`
}

func (g AuthSnapshotGrant) Validate() error {
	if !g.ShareID.Valid() {
		return fmt.Errorf("invalid grant shareId %q", g.ShareID)
	}
	if !g.GrantID.Valid() {
		return fmt.Errorf("invalid grant grantId %q", g.GrantID)
	}
	if err := g.GranteePrincipal.Validate(); err != nil {
		return err
	}
	if err := g.Resource.Validate(); err != nil {
		return err
	}
	if len(g.Capabilities) == 0 {
		return errors.New("grant requires at least one capability")
	}
	if g.MaxConcurrentAccess < 0 {
		return errors.New("grant maxConcurrentAccess must be >= 0")
	}
	if g.GrantExpiresAt.IsZero() {
		return errors.New("grant grantExpiresAt is required")
	}
	seenCaps := make(map[CapabilityID]struct{}, len(g.Capabilities))
	var needPorts, needCIDRs bool
	for _, capID := range g.Capabilities {
		if !capID.Valid() {
			return fmt.Errorf("invalid grant capability %q", capID)
		}
		if _, dup := seenCaps[capID]; dup {
			return fmt.Errorf("duplicate grant capability %q", capID)
		}
		seenCaps[capID] = struct{}{}
		if g.Resource.Kind == AccessResourceTerminalSession && !capID.AllowedInSingleSessionShare() {
			return fmt.Errorf("capability %q is forbidden in single-session grant", capID)
		}
		if capID == CapPortForward {
			needPorts = true
		}
		if capID == CapLANAccess {
			needPorts = true
			needCIDRs = true
		}
	}
	for i, p := range g.AllowedPorts {
		if p == 0 {
			return fmt.Errorf("grant allowedPorts[%d] must be 1..65535", i)
		}
	}
	for i, cidr := range g.AllowedCIDRs {
		if _, err := netip.ParsePrefix(cidr); err != nil {
			return fmt.Errorf("grant allowedCidrs[%d] invalid CIDR %q: %w", i, cidr, err)
		}
	}
	if needPorts && len(g.AllowedPorts) == 0 {
		return errors.New("grant with port.forward or lan.access requires allowedPorts")
	}
	if needCIDRs && len(g.AllowedCIDRs) == 0 {
		return errors.New("grant with lan.access requires allowedCidrs")
	}
	return nil
}

func (g *AuthSnapshotGrant) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"shareId": {}, "grantId": {}, "granteePrincipal": {}, "resource": {},
		"capabilities": {}, "allowedPorts": {}, "allowedCidrs": {},
		"maxConcurrentAccess": {}, "requireConfirmEachTime": {},
		"crossAccountRelayOnly": {}, "grantExpiresAt": {},
	}); err != nil {
		return err
	}
	var raw struct {
		ShareID                *ShareID        `json:"shareId"`
		GrantID                *GrantID        `json:"grantId"`
		GranteePrincipal       *MeshPrincipal  `json:"granteePrincipal"`
		Resource               *GrantResource  `json:"resource"`
		Capabilities           *[]CapabilityID `json:"capabilities"`
		AllowedPorts           []uint16        `json:"allowedPorts,omitempty"`
		AllowedCIDRs           []string        `json:"allowedCidrs,omitempty"`
		MaxConcurrentAccess    *int            `json:"maxConcurrentAccess"`
		RequireConfirmEachTime *bool           `json:"requireConfirmEachTime"`
		CrossAccountRelayOnly  *bool           `json:"crossAccountRelayOnly"`
		GrantExpiresAt         *time.Time      `json:"grantExpiresAt"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.ShareID == nil || raw.GrantID == nil || raw.GranteePrincipal == nil ||
		raw.Resource == nil || raw.Capabilities == nil || *raw.Capabilities == nil ||
		raw.MaxConcurrentAccess == nil || raw.RequireConfirmEachTime == nil ||
		raw.CrossAccountRelayOnly == nil || raw.GrantExpiresAt == nil {
		return errors.New("authSnapshotGrant missing required field")
	}
	out := AuthSnapshotGrant{
		ShareID:                *raw.ShareID,
		GrantID:                *raw.GrantID,
		GranteePrincipal:       *raw.GranteePrincipal,
		Resource:               *raw.Resource,
		Capabilities:           *raw.Capabilities,
		AllowedPorts:           raw.AllowedPorts,
		AllowedCIDRs:           raw.AllowedCIDRs,
		MaxConcurrentAccess:    *raw.MaxConcurrentAccess,
		RequireConfirmEachTime: *raw.RequireConfirmEachTime,
		CrossAccountRelayOnly:  *raw.CrossAccountRelayOnly,
		GrantExpiresAt:         *raw.GrantExpiresAt,
	}
	if err := out.Validate(); err != nil {
		return err
	}
	*g = out
	return nil
}

// AuthSnapshotViewer supplies trusted local identity and privacy context for D17 / Relay-Only validation (§4.1).
type AuthSnapshotViewer struct {
	Principal   MeshPrincipal
	PrivacyMode PrivacyMode
}

func (v AuthSnapshotViewer) Validate() error {
	if err := v.Principal.Validate(); err != nil {
		return err
	}
	if !v.PrivacyMode.Valid() {
		return fmt.Errorf("invalid viewer privacyMode %q", v.PrivacyMode)
	}
	return nil
}

// AuthSnapshot is the whole-snapshot authorization projection bound to one OnlineSessionID and 120s lease (§2.8 #1, §3.4).
type AuthSnapshot struct {
	OnlineSessionID OnlineSessionID     `json:"onlineSessionId"`
	AuthRevision    uint64              `json:"authRevision"`
	LeaseExpiresAt  time.Time           `json:"leaseExpiresAt"`
	Peers           []AuthSnapshotPeer  `json:"peers"`
	Grants          []AuthSnapshotGrant `json:"grants"`
}

func (s AuthSnapshot) Validate() error {
	if !s.OnlineSessionID.Valid() {
		return fmt.Errorf("invalid authSnapshot onlineSessionId %q", s.OnlineSessionID)
	}
	if s.AuthRevision == 0 {
		return errors.New("authSnapshot authRevision must be > 0")
	}
	if s.LeaseExpiresAt.IsZero() {
		return errors.New("authSnapshot leaseExpiresAt is required")
	}
	type peerKey struct {
		principal MeshPrincipal
		nodeID    NodeID
	}
	seenPeers := make(map[peerKey]struct{}, len(s.Peers))
	for i, peer := range s.Peers {
		if err := peer.Validate(); err != nil {
			return fmt.Errorf("peers[%d]: %w", i, err)
		}
		k := peerKey{principal: peer.Principal, nodeID: peer.NodeID}
		if _, dup := seenPeers[k]; dup {
			return fmt.Errorf("duplicate peer entry (%s, %s)", peer.Principal.UserID, peer.NodeID)
		}
		seenPeers[k] = struct{}{}
	}
	seenGrants := make(map[GrantID]struct{}, len(s.Grants))
	relayOnlyPrincipals := make(map[MeshPrincipal]struct{})
	for i, grant := range s.Grants {
		if err := grant.Validate(); err != nil {
			return fmt.Errorf("grants[%d]: %w", i, err)
		}
		if _, dup := seenGrants[grant.GrantID]; dup {
			return fmt.Errorf("duplicate grantId %q", grant.GrantID)
		}
		seenGrants[grant.GrantID] = struct{}{}
		if grant.CrossAccountRelayOnly {
			relayOnlyPrincipals[grant.GranteePrincipal] = struct{}{}
		}
	}
	for i, peer := range s.Peers {
		if _, relayOnly := relayOnlyPrincipals[peer.Principal]; relayOnly && len(peer.RouteEndpoints) > 0 {
			return fmt.Errorf("peers[%d]: cross-account relay-only peer %s must have empty routeEndpoints", i, peer.NodeID)
		}
	}
	return nil
}

// ValidateForViewer enforces trusted viewer-derived D17 cross-account relay-only and viewer relayOnly invariants (§4.1).
// Unlike Validate(), it derives cross-account restrictions from viewer.Principal rather than trusting grant flags.
func (s AuthSnapshot) ValidateForViewer(viewer AuthSnapshotViewer) error {
	if err := viewer.Validate(); err != nil {
		return err
	}
	if err := s.Validate(); err != nil {
		return err
	}
	for i, grant := range s.Grants {
		if grant.GranteePrincipal != viewer.Principal && !grant.CrossAccountRelayOnly {
			return fmt.Errorf("grants[%d]: cross-account grant %s must set crossAccountRelayOnly=true", i, grant.GrantID)
		}
	}
	for i, peer := range s.Peers {
		if viewer.PrivacyMode == PrivacyModeRelayOnly && len(peer.RouteEndpoints) > 0 {
			return fmt.Errorf("peers[%d]: viewer in relayOnly mode forbids routeEndpoints on peer %s", i, peer.NodeID)
		}
		if peer.Principal != viewer.Principal && len(peer.RouteEndpoints) > 0 {
			return fmt.Errorf("peers[%d]: cross-account peer %s must have empty routeEndpoints (D17)", i, peer.NodeID)
		}
	}
	return nil
}

func (s *AuthSnapshot) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"onlineSessionId": {}, "authRevision": {}, "leaseExpiresAt": {},
		"peers": {}, "grants": {},
	}); err != nil {
		return err
	}
	var raw struct {
		OnlineSessionID *OnlineSessionID     `json:"onlineSessionId"`
		AuthRevision    *uint64              `json:"authRevision"`
		LeaseExpiresAt  *time.Time           `json:"leaseExpiresAt"`
		Peers           *[]AuthSnapshotPeer  `json:"peers"`
		Grants          *[]AuthSnapshotGrant `json:"grants"`
	}
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	if raw.OnlineSessionID == nil || raw.AuthRevision == nil || raw.LeaseExpiresAt == nil ||
		raw.Peers == nil || *raw.Peers == nil || raw.Grants == nil || *raw.Grants == nil {
		return errors.New("authSnapshot missing required field or null peers/grants")
	}
	out := AuthSnapshot{
		OnlineSessionID: *raw.OnlineSessionID,
		AuthRevision:    *raw.AuthRevision,
		LeaseExpiresAt:  *raw.LeaseExpiresAt,
		Peers:           *raw.Peers,
		Grants:          *raw.Grants,
	}
	if err := out.Validate(); err != nil {
		return err
	}
	*s = out
	return nil
}
