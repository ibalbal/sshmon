package conn

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"strings"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// PeerRouteState summarizes the current Mesh reachability and capabilities of a
// peer node as observed by magicsock and netd.
type PeerRouteState struct {
	Online              bool
	LAN                 bool   // magicsock active/verified or candidate Kind:"lan" endpoint
	Direct              bool   // magicsock direct non-LAN UDP path
	Relay               bool   // relay available/active
	RelayVia            string // relay region ID/name for RouteStep.Via
	SupportsPeerMetrics bool   // NodeInfo.AllowHostMetrics (for §8 Q1 monitor offload)
	SupportsPeerPTY     bool   // NodeInfo.AllowHostPTY
	SupportsHostSSH     bool   // NodeInfo.AllowHostSSH
}

// PlannerConfig supplies platform capabilities, ssh_config lookup, preferences,
// local node identity, and Mesh peer reachability to RoutePlanner.
type PlannerConfig struct {
	Caps         PlatformCaps
	SSHConfig    SSHConfigResolver
	Preferences  func() Preferences
	SelfNodeID   func() string
	PeerLookup   func(peerNodeID string) (PeerRouteState, bool)
	ManagedHosts func(hostOrAlias string) bool                            // returns true if ProxyJump hop is a managed host
	ResolveIP    func(ctx context.Context, host string) ([]net.IP, error) // optional; default uses net.ParseIP only
}

// RoutePlanner computes ordered RoutePlans for connection Targets.
// All LAN classification, BypassTUN precedence, monitor offloading, and
// OpenSSH fallback decisions live here.
type RoutePlanner struct {
	cfg PlannerConfig
}

var _ Planner = (*RoutePlanner)(nil)

// NewPlanner returns a RoutePlanner configured with cfg.
func NewPlanner(cfg PlannerConfig) *RoutePlanner {
	return &RoutePlanner{cfg: cfg}
}

// Plan delegates to PlanFor(ctx, t, StreamKindPTY) per P1-00 §8 Q1.
func (p *RoutePlanner) Plan(ctx context.Context, t Target) (RoutePlan, error) {
	return p.PlanFor(ctx, t, StreamKindPTY)
}

// PlanFor resolves Target into an ordered list of validated RouteStep candidates
// tailored to stream kind (for example, offloading monitor streams on hostSSH
// peers that advertise PEER_METRICS to EngineNetd / PeerServicePeer).
func (p *RoutePlanner) PlanFor(ctx context.Context, t Target, kind StreamKind) (RoutePlan, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if kind == "" {
		kind = StreamKindPTY
	}
	if !kind.Valid() {
		return RoutePlan{}, fmt.Errorf("%w: invalid stream kind %q", ErrInvalidTarget, kind)
	}
	if !t.BypassOverride.Valid() {
		return RoutePlan{}, fmt.Errorf("%w: invalid bypassOverride %q", ErrInvalidTarget, t.BypassOverride)
	}
	if !t.PeerService.Valid() {
		return RoutePlan{}, fmt.Errorf("%w: invalid peerService %q", ErrInvalidTarget, t.PeerService)
	}
	if t.Port < 0 || t.Port > 65535 {
		return RoutePlan{}, fmt.Errorf("%w: invalid port %d", ErrInvalidTarget, t.Port)
	}
	if err := checkTargetControlChars(t); err != nil {
		return RoutePlan{}, err
	}

	explicitKeyConfig := len(t.IdentityFiles) > 0 ||
		strings.TrimSpace(t.PrivateKeyPath) != "" ||
		strings.TrimSpace(t.PrivateKeyPEM) != ""
	resolved := clonePlannerTarget(t)

	// Local targets (P1-00 §8 Q1).
	if resolved.Local {
		if resolved.Host != "" || resolved.PeerNodeID != "" || len(resolved.JumpChain) > 0 || resolved.PeerService != "" {
			return RoutePlan{}, fmt.Errorf("%w: local target must not set host, peerNodeId, peerService, or jumpChain", ErrInvalidTarget)
		}
		return validatedPlan(resolved, []RouteStep{{Kind: proto.RouteLocal}}, "local target")
	}
	if resolved.PeerNodeID != "" && p.cfg.SelfNodeID != nil {
		if self := strings.TrimSpace(p.cfg.SelfNodeID()); self != "" && strings.EqualFold(resolved.PeerNodeID, self) {
			return validatedPlan(resolved, []RouteStep{{Kind: proto.RouteLocal}}, fmt.Sprintf("local node (%s)", resolved.PeerNodeID))
		}
	}

	// ssh_config resolution (P1-00 §8 Q19): NEVER call SSHConfig when alias is empty.
	var sshCfg SSHConfigResult
	var mergedSSHConfigIdentities bool
	if resolved.SSHConfigAlias != "" && p.cfg.SSHConfig != nil {
		cfgRes, err := p.cfg.SSHConfig.Resolve(ctx, resolved.SSHConfigAlias, resolved.Username)
		if err != nil {
			return RoutePlan{}, fmt.Errorf("resolve ssh_config alias %q: %w", resolved.SSHConfigAlias, err)
		}
		sshCfg = cfgRes
		mergedSSHConfigIdentities, err = mergeSSHConfig(&resolved, sshCfg, explicitKeyConfig)
		if err != nil {
			return RoutePlan{}, err
		}
	}

	if err := validateResolvedTarget(&resolved); err != nil {
		return RoutePlan{}, err
	}

	peerID := resolved.PeerNodeID
	svc := resolved.PeerService

	var prefs Preferences
	if p.cfg.Preferences != nil {
		prefs = p.cfg.Preferences()
	}
	bypass := ResolveBypassTUN(p.cfg.Caps, prefs, resolved.ServerID, resolved.BypassOverride)

	// OpenSSH fallback detection (P1-02 §A).
	engine := proto.EngineSSHCore
	var fallbackTriggers []string
	if svc != proto.PeerServicePeer {
		fallbackTriggers = detectOpenSSHFallback(resolved, sshCfg, mergedSSHConfigIdentities, p.cfg.ManagedHosts)
		if len(fallbackTriggers) > 0 {
			if !p.cfg.Caps.OpenSSH {
				return RoutePlan{Target: resolved, Reason: ReasonOpenSSHUnsupported}, ErrOpenSSHUnsupported
			}
			engine = proto.EngineOpenSSH
		}
	}

	// Snapshot Mesh peer state once for monitor offload and candidate ordering.
	var peerState PeerRouteState
	var peerFound bool
	if peerID != "" && len(resolved.JumpChain) == 0 && p.cfg.PeerLookup != nil {
		peerState, peerFound = p.cfg.PeerLookup(peerID)
	}

	// Monitor offloading (P1-00 §8 Q1).
	offloadedMonitor := false
	if kind == StreamKindMonitor && peerID != "" && svc == proto.PeerServiceHostSSH &&
		len(resolved.JumpChain) == 0 && engine == proto.EngineSSHCore &&
		peerFound && peerState.SupportsPeerMetrics {
		svc = proto.PeerServicePeer
		engine = proto.EngineNetd
		bypass = false
		offloadedMonitor = true
	}

	candidates, baseReason, err := p.buildCandidates(ctx, resolved, peerID, svc, engine, bypass, peerState, peerFound)
	if err != nil {
		return RoutePlan{Target: resolved, Reason: baseReason}, err
	}
	return validatedPlan(resolved, candidates, formatPlanReason(baseReason, offloadedMonitor, fallbackTriggers))
}

func (p *RoutePlanner) buildCandidates(ctx context.Context, resolved Target, peerID string, svc PeerService, engine Engine, bypass bool, peerState PeerRouteState, peerFound bool) ([]RouteStep, string, error) {
	if len(resolved.JumpChain) > 0 {
		via := make([]string, len(resolved.JumpChain))
		for i, hop := range resolved.JumpChain {
			if i == 0 && hop.Host == "" && peerID != "" && svc == proto.PeerServiceHostSSH {
				via[i] = peerID
				continue
			}
			via[i] = net.JoinHostPort(stripIPv6Brackets(hop.Host), strconv.Itoa(normalizePort(hop.Port)))
		}
		reason := fmt.Sprintf("jump chain (%d hops)", len(via))
		if len(via) == 1 {
			reason = "jump chain (1 hop)"
		}
		if peerID != "" {
			reason += fmt.Sprintf(" via mesh %s (%s)", peerID, svc)
		}
		return []RouteStep{{Kind: proto.RouteJump, Engine: engine, Via: via, BypassTUN: bypass, PeerService: svc}}, reason, nil
	}

	if peerID != "" {
		if svc == proto.PeerServicePeer {
			engine = proto.EngineNetd
			bypass = false
		}
		meshStep := func(k RouteKind, via ...string) RouteStep {
			return RouteStep{Kind: k, Engine: engine, Via: via, BypassTUN: bypass, PeerService: svc}
		}
		var candidates []RouteStep
		if p.cfg.PeerLookup == nil {
			candidates = []RouteStep{meshStep(proto.RouteMeshDirect, peerID), meshStep(proto.RouteMeshRelay, peerID)}
		} else {
			if !peerFound || (!peerState.Online && !peerState.LAN && !peerState.Direct && !peerState.Relay) {
				reason := fmt.Sprintf("mesh peer %s offline or no reachable path", peerID)
				if !peerFound {
					reason = fmt.Sprintf("mesh peer %s not found", peerID)
				}
				return nil, reason, fmt.Errorf("%w: peer %s", ErrRouteUnavailable, peerID)
			}
			relayVia := []string{peerID}
			if rv := strings.TrimSpace(peerState.RelayVia); rv != "" {
				relayVia = []string{rv, peerID}
			}
			if peerState.LAN {
				candidates = append(candidates, meshStep(proto.RouteLAN, peerID))
			}
			if peerState.Direct {
				candidates = append(candidates, meshStep(proto.RouteMeshDirect, peerID))
			}
			if peerState.Relay {
				candidates = append(candidates, meshStep(proto.RouteMeshRelay, append([]string(nil), relayVia...)...))
			}
			if len(candidates) == 0 {
				candidates = []RouteStep{meshStep(proto.RouteMeshDirect, peerID), meshStep(proto.RouteMeshRelay, append([]string(nil), relayVia...)...)}
			}
		}
		names := make([]string, len(candidates))
		for i, c := range candidates {
			names[i] = string(c.Kind)
		}
		return candidates, fmt.Sprintf("mesh peer %s (%s: %s)", peerID, svc, strings.Join(names, " -> ")), nil
	}

	routeKind := proto.RouteDirect
	reason := "direct TCP"
	if p.isLANHost(ctx, resolved.Host) {
		routeKind = proto.RouteLAN
		reason = "LAN private/local address"
	}
	return []RouteStep{{Kind: routeKind, Engine: engine, BypassTUN: bypass}}, reason, nil
}

func validatedPlan(resolved Target, candidates []RouteStep, reason string) (RoutePlan, error) {
	for i, step := range candidates {
		if err := step.Validate(); err != nil {
			return RoutePlan{}, fmt.Errorf("%w: candidate %d invalid: %v", ErrInvalidTarget, i, err)
		}
	}
	return RoutePlan{Target: resolved, Candidates: candidates, Reason: reason}, nil
}

// ResolveBypassTUN computes the effective TUN bypass flag using the frozen
// precedence: PlatformCaps.BypassTUN -> Target.BypassOverride ->
// Preferences.PerHost[serverID] -> Preferences.BypassTUN.
func ResolveBypassTUN(caps PlatformCaps, prefs Preferences, serverID string, override BypassOverride) bool {
	if !caps.BypassTUN {
		return false
	}
	if v, ok := explicitBypass(override); ok {
		return v
	}
	if id := strings.TrimSpace(serverID); id != "" && prefs.PerHost != nil {
		if v, ok := explicitBypass(prefs.PerHost[id]); ok {
			return v
		}
	}
	return prefs.BypassTUN
}

func explicitBypass(b BypassOverride) (val, ok bool) {
	switch b.Effective() {
	case proto.BypassOn:
		return true, true
	case proto.BypassOff:
		return false, true
	default:
		return false, false
	}
}

// IsPrivateOrLANIP reports whether ip is a private (RFC 1918 / RFC 4193 ULA),
// link-local unicast (169.254.0.0/16, fe80::/10), or loopback address.
func IsPrivateOrLANIP(ip net.IP) bool {
	return ip != nil && (ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLoopback())
}

func (p *RoutePlanner) isLANHost(ctx context.Context, host string) bool {
	raw := stripIPv6Brackets(host)
	if pct := strings.IndexByte(raw, '%'); pct >= 0 {
		raw = raw[:pct]
	}
	if ip := net.ParseIP(raw); ip != nil {
		return IsPrivateOrLANIP(ip)
	}
	if p.cfg.ResolveIP == nil {
		return false
	}
	ips, err := p.cfg.ResolveIP(ctx, host)
	if err != nil {
		return false
	}
	for _, ip := range ips {
		if IsPrivateOrLANIP(ip) {
			return true
		}
	}
	return false
}

func mergeSSHConfig(resolved *Target, sshCfg SSHConfigResult, explicitKeyConfig bool) (bool, error) {
	mergeField := func(dst *string, raw, name string) error {
		if *dst != "" {
			return nil
		}
		if v := strings.TrimSpace(raw); v != "" {
			if strings.ContainsAny(v, "\r\n\x00") {
				return fmt.Errorf("%w: resolved %s contains control characters", ErrInvalidTarget, name)
			}
			*dst = v
		}
		return nil
	}
	if err := mergeField(&resolved.Host, sshCfg.Hostname, "hostname"); err != nil {
		return false, err
	}
	if resolved.Port == 0 && sshCfg.Port > 0 && sshCfg.Port <= 65535 {
		resolved.Port = sshCfg.Port
	}
	if err := mergeField(&resolved.Username, sshCfg.User, "user"); err != nil {
		return false, err
	}
	mergedIdentities := false
	if !explicitKeyConfig && len(sshCfg.IdentityFiles) > 0 {
		resolved.IdentityFiles = append([]string(nil), sshCfg.IdentityFiles...)
		mergedIdentities = true
	}
	if strings.TrimSpace(resolved.IdentityAgent) == "" {
		resolved.IdentityAgent = strings.TrimSpace(sshCfg.IdentityAgent)
	}
	return mergedIdentities, nil
}

func validateResolvedTarget(resolved *Target) error {
	peerID, host, svc := resolved.PeerNodeID, resolved.Host, resolved.PeerService
	if peerID == "" && svc != "" {
		return fmt.Errorf("%w: peerService %q requires peerNodeId", ErrInvalidTarget, svc)
	}
	if peerID == "" && host == "" {
		return fmt.Errorf("%w: host or peerNodeId is required", ErrInvalidTarget)
	}
	if peerID != "" && svc == "" {
		if host == "" {
			return fmt.Errorf("%w: peerService is required when peerNodeId is set without host", ErrInvalidTarget)
		}
		svc = proto.PeerServiceSubnet
		resolved.PeerService = svc
	}
	if svc == proto.PeerServiceSubnet && host == "" && len(resolved.JumpChain) == 0 {
		return fmt.Errorf("%w: subnet peerService requires host or jumpChain", ErrInvalidTarget)
	}
	if svc == proto.PeerServicePeer && len(resolved.JumpChain) > 0 {
		return fmt.Errorf("%w: peer service cannot be used with jumpChain", ErrInvalidTarget)
	}
	if resolved.Port == 0 && svc != proto.PeerServicePeer {
		resolved.Port = 22
	}
	if resolved.Username == "" && resolved.SSHConfigAlias == "" && svc != proto.PeerServicePeer {
		return fmt.Errorf("%w: username is required unless sshConfigAlias is set", ErrInvalidTarget)
	}
	if strings.HasPrefix(resolved.Host, "-") || strings.HasPrefix(resolved.Username, "-") {
		return fmt.Errorf("%w: host and username must not start with '-'", ErrInvalidTarget)
	}
	if peerID != "" && (strings.HasPrefix(peerID, "-") || strings.ContainsAny(peerID, " \t")) {
		return fmt.Errorf("%w: invalid peerNodeId %q", ErrInvalidTarget, peerID)
	}
	return validateJumpChainForPlan(resolved.JumpChain, peerID, svc)
}

func checkTargetControlChars(t Target) error {
	for _, f := range [4][2]string{{"host", t.Host}, {"username", t.Username}, {"peerNodeId", t.PeerNodeID}, {"sshConfigAlias", t.SSHConfigAlias}} {
		if strings.ContainsAny(f[1], "\r\n\x00") {
			return fmt.Errorf("%w: %s contains control characters", ErrInvalidTarget, f[0])
		}
	}
	for i, hop := range t.JumpChain {
		if strings.ContainsAny(hop.Host, "\r\n\x00") || strings.ContainsAny(hop.Username, "\r\n\x00") {
			return fmt.Errorf("%w: jump hop %d contains control characters", ErrInvalidTarget, i+1)
		}
	}
	return nil
}

func clonePlannerTarget(t Target) Target {
	out := t
	out.ServerID = strings.TrimSpace(t.ServerID)
	out.Host = strings.TrimSpace(t.Host)
	out.Username = strings.TrimSpace(t.Username)
	out.PeerNodeID = strings.TrimSpace(t.PeerNodeID)
	out.SSHConfigAlias = strings.TrimSpace(t.SSHConfigAlias)
	out.BypassOverride = t.BypassOverride.Effective()
	if t.IdentityFiles != nil {
		out.IdentityFiles = append([]string(nil), t.IdentityFiles...)
	}
	if t.ExternalKeys != nil {
		out.ExternalKeys = append([]sshcore.ExternalKeySpec(nil), t.ExternalKeys...)
	}
	if t.JumpChain != nil {
		out.JumpChain = make([]sshcore.JumpConfig, len(t.JumpChain))
		for i, hop := range t.JumpChain {
			hop.Host = strings.TrimSpace(hop.Host)
			hop.Username = strings.TrimSpace(hop.Username)
			if hop.IdentityFiles != nil {
				hop.IdentityFiles = append([]string(nil), hop.IdentityFiles...)
			}
			if hop.ExternalKeys != nil {
				hop.ExternalKeys = append([]sshcore.ExternalKeySpec(nil), hop.ExternalKeys...)
			}
			out.JumpChain[i] = hop
		}
	}
	return out
}

func validateJumpChainForPlan(chain []sshcore.JumpConfig, peerID string, svc PeerService) error {
	if len(chain) > sshcore.MaxJumpChainHops {
		return fmt.Errorf("%w: jump chain exceeds %d hops", ErrInvalidTarget, sshcore.MaxJumpChainHops)
	}
	for i, hop := range chain {
		if hop.Port < 0 || hop.Port > 65535 {
			return fmt.Errorf("%w: jump hop %d has invalid port %d", ErrInvalidTarget, i+1, hop.Port)
		}
		allowEmptyHost := i == 0 && peerID != "" && svc == proto.PeerServiceHostSSH
		if (!allowEmptyHost && hop.Host == "") || strings.HasPrefix(hop.Host, "-") {
			return fmt.Errorf("%w: jump hop %d has invalid host", ErrInvalidTarget, i+1)
		}
		if hop.Username == "" || strings.HasPrefix(hop.Username, "-") {
			return fmt.Errorf("%w: jump hop %d has invalid username", ErrInvalidTarget, i+1)
		}
	}
	return nil
}

func detectOpenSSHFallback(t Target, sshCfg SSHConfigResult, mergedSSHConfigIdentities bool, managed func(string) bool) []string {
	var triggers []string
	if v := strings.TrimSpace(sshCfg.ProxyCommand); v != "" && !strings.EqualFold(v, "none") {
		triggers = append(triggers, "ProxyCommand")
	}
	if v := strings.TrimSpace(sshCfg.ProxyJump); v != "" && !strings.EqualFold(v, "none") {
		for _, rawHop := range strings.Split(v, ",") {
			tok := strings.TrimSpace(rawHop)
			if tok == "" {
				continue
			}
			if hopHost := extractProxyJumpHost(tok); hopHost == "" || managed == nil || !managed(hopHost) {
				triggers = append(triggers, "ProxyJump")
				break
			}
		}
	}
	if isEffectiveSecurityKeyProvider(strings.TrimSpace(sshCfg.SecurityKeyProvider)) {
		triggers = append(triggers, "SecurityKeyProvider")
	}
	if hasSKKey(t, sshCfg, mergedSSHConfigIdentities) {
		triggers = append(triggers, "FIDO2/sk-key")
	}
	if sshCfg.GSSAPIAuthentication {
		triggers = append(triggers, "GSSAPIAuthentication")
	}
	if v := strings.TrimSpace(sshCfg.PKCS11Provider); v != "" && !strings.EqualFold(v, "none") {
		triggers = append(triggers, "PKCS11Provider")
	}
	return triggers
}

func stripIPv6Brackets(host string) string {
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") {
		return host[1 : len(host)-1]
	}
	return host
}

func formatPlanReason(base string, offloadedMonitor bool, fallbackTriggers []string) string {
	parts := []string{base}
	if offloadedMonitor {
		parts = append(parts, "monitor offloaded from hostSSH to peer metrics (netd)")
	}
	if len(fallbackTriggers) > 0 {
		parts = append(parts, "openssh fallback: "+strings.Join(fallbackTriggers, ", "))
	}
	return strings.Join(parts, "; ")
}
