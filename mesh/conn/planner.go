package conn

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"strings"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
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
	SupportsPeerPTY     bool   // NodeInfo.AllowHostPTY advertises PEER_PTY and PEER_SFTP
	SupportsHostSSH     bool   // NodeInfo.AllowHostSSH
}

// PlannerConfig supplies platform capabilities, ssh_config lookup, preferences,
// local node identity, and Mesh peer reachability to RoutePlanner.
type PlannerConfig struct {
	Caps         PlatformCaps
	SSHConfig    SSHConfigResolver
	Preferences  func() Preferences
	EgressPolicy bypass.EgressPolicy // optional single EgressPolicy; derived from Caps+Preferences when nil
	SelfNodeID   func() string
	PeerLookup   func(peerNodeID string) (PeerRouteState, bool)
	ManagedHosts func(hostOrAlias string) bool                            // returns true if ProxyJump hop is a managed host
	ResolveIP    func(ctx context.Context, host string) ([]net.IP, error) // optional; default uses net.ParseIP only
}

// RoutePlanner computes ordered RoutePlans for ConnectionTargets.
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
func (p *RoutePlanner) Plan(ctx context.Context, t ConnectionTarget) (RoutePlan, error) {
	return p.PlanFor(ctx, t, StreamKindPTY)
}

// PlanFor resolves ConnectionTarget into an ordered list of validated RouteStep candidates
// tailored to the stream kind and any native Mesh service the peer advertises.
func (p *RoutePlanner) PlanFor(ctx context.Context, t ConnectionTarget, kind StreamKind) (RoutePlan, error) {
	// A HOST_SSH route probe must not even contact an SSH agent.
	probe := t.PeerService == proto.PeerServiceHostSSH && t.Engine.Automatic() &&
		(kind == StreamKindMonitor || kind == StreamKindSFTP)
	return p.planFor(ctx, t, kind, &fido2Probe{offline: probe})
}

func (p *RoutePlanner) planFor(ctx context.Context, t ConnectionTarget, kind StreamKind, fido2 *fido2Probe) (RoutePlan, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if kind == "" {
		kind = StreamKindPTY
	}
	if err := validatePlanInput(t, kind); err != nil {
		return RoutePlan{}, err
	}

	resolved, localReason, err := p.prepareTarget(t)
	if err != nil {
		return RoutePlan{}, err
	}
	if localReason != "" {
		return validatedPlan(resolved, []RouteStep{{Kind: proto.RouteLocal}}, localReason)
	}
	if t.Engine == EnginePreferOpenSSH && !p.cfg.Caps.OpenSSH {
		return RoutePlan{}, opensshUnsupported([]EngineReason{EngineReasonPlatformUnsupported})
	}

	options, jumpAliases, err := p.resolveEngines(ctx, &resolved, p.cfg.SSHConfig, fido2)
	if err != nil {
		return RoutePlan{}, err
	}
	selection, err := options.selectEngine(t.Engine)
	if err != nil {
		return RoutePlan{}, err
	}

	var prefs Preferences
	if p.cfg.Preferences != nil {
		prefs = p.cfg.Preferences()
	}

	// Determine the actual transport purpose BEFORE choosing ProxyCommand vs TCP vs Mesh
	// so ProxyCommand never bypasses strict egress and Mesh targets never inherit DirectSSH
	// bypass overrides (HARD-P0-5 / ACC-00-interface.md §4.3).
	isMesh := resolved.PeerNodeID != ""
	var decision bypass.DialEgressDecision
	var bypassOn bool
	if isMesh {
		decision = p.resolveMeshEgress(prefs)
		if decision.Mode == bypass.EgressBypassStrict && !p.cfg.Caps.BypassTUN {
			return RoutePlan{}, bypass.RouteUnavailable(bypass.EgressMeshPeer, "strict Mesh TUN bypass is unsupported on this platform", nil)
		}
		// Mesh socket bypass is owned by MagicSock via EgressMeshPeer, never by DirectSSH
		// RouteStep.BypassTUN.
		bypassOn = false
	} else {
		decision = p.resolveDirectSSHEgress(prefs, resolved)
		if decision.Mode == bypass.EgressBypassStrict {
			if resolved.DialCommand != "" {
				return RoutePlan{}, bypass.RouteUnavailable(bypass.EgressDirectSSH, "ProxyCommand cannot satisfy strict TUN bypass", nil)
			}
			if !p.cfg.Caps.BypassTUN {
				return RoutePlan{}, bypass.RouteUnavailable(bypass.EgressDirectSSH, "strict TUN bypass is unsupported on this platform", nil)
			}
		}
		if resolved.DialCommand != "" && len(resolved.JumpChain) == 0 {
			plan, err := validatedPlan(resolved, []RouteStep{{Kind: proto.RouteDirect, Engine: selection.Engine}},
				formatPlanReason("ProxyCommand", "", selection.Reasons))
			plan.EngineReasons = selection.Reasons
			decCopy := decision
			plan.egress = &decCopy
			return plan, err
		}
		bypassOn = resolved.DialCommand == "" && decision.Mode != bypass.EgressDirectOS
	}

	plan, err := p.planNetworkRoutes(ctx, resolved, kind, selection.Engine, bypassOn, selection.Reasons, len(fido2.unresolved) != 0)
	plan.jumpAliases = jumpAliases
	plan.EngineReasons = selection.Reasons
	decCopy := decision
	plan.egress = &decCopy
	return plan, err
}

func (p *RoutePlanner) resolveSSHProxy(ctx context.Context, target *ConnectionTarget, cfg SSHConfigResult, lookup SSHConfigResolver) ([]string, error) {
	// Explicit Mesh and jump routes take precedence over ssh_config transport.
	hasExplicitPath := target.PeerNodeID != "" || len(target.JumpChain) != 0
	if proxy := effectiveProxy(cfg.ProxyCommand); proxy != "" {
		if !p.cfg.Caps.OpenSSH {
			return nil, ErrOpenSSHUnsupported
		}
		if !hasExplicitPath {
			var err error
			target.DialCommand, err = expandProxyCommand(proxy, *target)
			return nil, err
		}
	} else if jump := effectiveProxy(cfg.ProxyJump); jump != "" && !hasExplicitPath {
		return p.resolveProxyJump(ctx, target, jump, lookup)
	}
	return nil, nil
}

func (p *RoutePlanner) planNetworkRoutes(ctx context.Context, resolved ConnectionTarget, kind StreamKind, engine Engine, bypass bool, engineReasons []EngineReason, fido2Undetermined bool) (RoutePlan, error) {
	peerID, svc := resolved.PeerNodeID, resolved.PeerService

	// Snapshot Mesh peer state once for native service selection and route ordering.
	var peerState PeerRouteState
	var peerFound bool
	if peerID != "" && len(resolved.JumpChain) == 0 && p.cfg.PeerLookup != nil {
		peerState, peerFound = p.cfg.PeerLookup(peerID)
	}

	// Native services for hostSSH targets follow P1-00 Q1/Q35.
	var offloadReason string
	// An undetermined FIDO2 identity may still need OpenSSH, which never
	// offloads: keep the request on local SSH rather than guess a peer.
	if svc == proto.PeerServiceHostSSH && engine == proto.EngineSSHCore && resolved.Engine.automatic() && peerFound && !fido2Undetermined {
		switch {
		case kind == StreamKindMonitor && peerState.SupportsPeerMetrics:
			offloadReason = "monitor offloaded from hostSSH to peer metrics (netd)"
		case kind == StreamKindSFTP && peerState.SupportsPeerPTY:
			offloadReason = "sftp offloaded from hostSSH to peer sftp (netd)"
		}
		if offloadReason != "" {
			svc = proto.PeerServicePeer
		}
	}

	candidates, baseReason, err := p.buildCandidates(ctx, resolved, peerID, svc, engine, bypass, peerState, peerFound)
	if err != nil {
		return RoutePlan{Target: resolved, Reason: baseReason}, err
	}
	return validatedPlan(resolved, candidates, formatPlanReason(baseReason, offloadReason, engineReasons))
}

func (p *RoutePlanner) buildCandidates(ctx context.Context, resolved ConnectionTarget, peerID string, svc PeerService, engine Engine, bypass bool, peerState PeerRouteState, peerFound bool) ([]RouteStep, string, error) {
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

func validatedPlan(resolved ConnectionTarget, candidates []RouteStep, reason string) (RoutePlan, error) {
	for i, step := range candidates {
		if err := step.Validate(); err != nil {
			return RoutePlan{}, fmt.Errorf("%w: candidate %d invalid: %v", ErrInvalidTarget, i, err)
		}
	}
	return RoutePlan{Target: resolved, Candidates: candidates, Reason: reason}, nil
}

// EgressPolicySnapshot converts PlatformCaps and Preferences into a bypass.PolicySnapshot.
func EgressPolicySnapshot(caps PlatformCaps, prefs Preferences) bypass.PolicySnapshot {
	return bypass.PolicySnapshot{
		BypassTUNSupported:     caps.BypassTUN,
		DirectSSHBypass:        prefs.BypassTUN,
		DirectSSHPerHost:       prefs.PerHost,
		MeshBypass:             prefs.MeshBypassTUN,
		StrictEgress:           prefs.StrictEgress,
		AllowPublicDNSFallback: prefs.AllowPublicDNSFallback,
	}
}

func (p *RoutePlanner) resolveMeshEgress(prefs Preferences) bypass.DialEgressDecision {
	policy := p.cfg.EgressPolicy
	if policy == nil {
		policy = bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(p.cfg.Caps, prefs)
		})
	}
	return policy.ResolveDialPolicy(bypass.EgressMeshPeer, "")
}

func (p *RoutePlanner) resolveDirectSSHEgress(prefs Preferences, target ConnectionTarget) bypass.DialEgressDecision {
	hostKey := bypass.CanonicalDirectSSHHostKey(target.ServerID, target.Host, target.Port)
	policy := p.cfg.EgressPolicy
	if policy == nil {
		policy = bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return EgressPolicySnapshot(p.cfg.Caps, prefs)
		})
	}
	decision := policy.ResolveDialPolicy(bypass.EgressDirectSSH, hostKey)
	strictEgress := prefs.StrictEgress
	if sr, ok := policy.(interface{ StrictEgressEnabled() bool }); ok {
		strictEgress = sr.StrictEgressEnabled()
	}
	return bypass.ApplyDirectSSHOverride(decision, p.cfg.Caps.BypassTUN, strictEgress, target.BypassOverride)
}

// ResolveDirectSSHEgress resolves the full DialEgressDecision for one direct-SSH target.
func ResolveDirectSSHEgress(caps PlatformCaps, prefs Preferences, serverID, host string, port int, override BypassOverride) bypass.DialEgressDecision {
	hostKey := bypass.CanonicalDirectSSHHostKey(serverID, host, port)
	policy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
		return EgressPolicySnapshot(caps, prefs)
	})
	decision := policy.ResolveDialPolicy(bypass.EgressDirectSSH, hostKey)
	return bypass.ApplyDirectSSHOverride(decision, caps.BypassTUN, prefs.StrictEgress, override)
}

// ResolveBypassTUN computes the effective direct-SSH TUN bypass flag using the frozen
// precedence: PlatformCaps.BypassTUN -> ConnectionTarget.BypassOverride ->
// Preferences.PerHost[serverID] -> Preferences.BypassTUN.
func ResolveBypassTUN(caps PlatformCaps, prefs Preferences, serverID string, override BypassOverride) bool {
	decision := ResolveDirectSSHEgress(caps, prefs, serverID, "", 0, override)
	return decision.Mode != bypass.EgressDirectOS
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

func effectiveProxy(value string) string {
	value = strings.TrimSpace(value)
	if strings.EqualFold(value, "none") {
		return ""
	}
	return value
}

func stripIPv6Brackets(host string) string {
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") {
		return host[1 : len(host)-1]
	}
	return host
}

func formatPlanReason(base, offloadReason string, engineReasons []EngineReason) string {
	parts := []string{base}
	if offloadReason != "" {
		parts = append(parts, offloadReason)
	}
	if len(engineReasons) > 0 && engineReasons[0] != EngineReasonMeshPeer {
		codes := make([]string, len(engineReasons))
		for i, reason := range engineReasons {
			codes[i] = string(reason)
		}
		parts = append(parts, fmt.Sprintf("openssh fallback: %s", strings.Join(codes, ", ")))
	}
	return strings.Join(parts, "; ")
}
