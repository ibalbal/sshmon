package conn

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"strings"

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
// tailored to the stream kind and any native Mesh service the peer advertises.
func (p *RoutePlanner) PlanFor(ctx context.Context, t Target, kind StreamKind) (RoutePlan, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if kind == "" {
		kind = StreamKindPTY
	}
	if err := validatePlanInput(t, kind); err != nil {
		return RoutePlan{}, err
	}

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

	sshCfg, mergedSSHConfigIdentities, err := p.resolveTarget(ctx, &resolved)
	if err != nil {
		return RoutePlan{}, err
	}

	jumpAliases, err := p.resolveSSHProxy(ctx, &resolved, sshCfg)
	if err == ErrOpenSSHUnsupported {
		return RoutePlan{Target: resolved, Reason: ReasonOpenSSHUnsupported}, err
	}
	if err != nil {
		return RoutePlan{}, err
	}

	engine := proto.EngineSSHCore
	var fallbackTriggers []string
	if resolved.PeerService != proto.PeerServicePeer {
		fallbackTriggers = detectOpenSSHFallback(ctx, resolved, sshCfg, mergedSSHConfigIdentities, jumpAliases, p.cfg.ManagedHosts)
		if len(fallbackTriggers) > 0 {
			if !p.cfg.Caps.OpenSSH {
				return RoutePlan{Target: resolved, Reason: ReasonOpenSSHUnsupported}, ErrOpenSSHUnsupported
			}
			engine = proto.EngineOpenSSH
		}
	}
	if resolved.DialCommand != "" && len(resolved.JumpChain) == 0 {
		return validatedPlan(resolved, []RouteStep{{Kind: proto.RouteDirect, Engine: engine}}, formatPlanReason("ProxyCommand", "", fallbackTriggers))
	}

	var prefs Preferences
	if p.cfg.Preferences != nil {
		prefs = p.cfg.Preferences()
	}
	bypass := resolved.DialCommand == "" && ResolveBypassTUN(p.cfg.Caps, prefs, resolved.ServerID, resolved.BypassOverride)

	plan, err := p.planNetworkRoutes(ctx, resolved, kind, engine, bypass, fallbackTriggers)
	plan.jumpAliases = jumpAliases
	return plan, err
}

func (p *RoutePlanner) resolveSSHProxy(ctx context.Context, target *Target, cfg SSHConfigResult) ([]string, error) {
	if target.PeerService == proto.PeerServicePeer {
		return nil, nil
	}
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
		return p.resolveProxyJump(ctx, target, jump)
	}
	return nil, nil
}

func (p *RoutePlanner) planNetworkRoutes(ctx context.Context, resolved Target, kind StreamKind, engine Engine, bypass bool, fallbackTriggers []string) (RoutePlan, error) {
	peerID, svc := resolved.PeerNodeID, resolved.PeerService

	// Snapshot Mesh peer state once for native service selection and route ordering.
	var peerState PeerRouteState
	var peerFound bool
	if peerID != "" && len(resolved.JumpChain) == 0 && p.cfg.PeerLookup != nil {
		peerState, peerFound = p.cfg.PeerLookup(peerID)
	}

	// Native services for hostSSH targets follow P1-00 Q1/Q35.
	var offloadReason string
	if svc == proto.PeerServiceHostSSH && engine == proto.EngineSSHCore && peerFound {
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
	return validatedPlan(resolved, candidates, formatPlanReason(baseReason, offloadReason, fallbackTriggers))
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

func detectOpenSSHFallback(ctx context.Context, t Target, sshCfg SSHConfigResult, mergedSSHConfigIdentities bool, jumpAliases []string, managed func(string) bool) []string {
	var triggers []string
	for _, alias := range jumpAliases {
		if managed == nil || !managed(alias) {
			triggers = append(triggers, "ProxyJump")
			break
		}
	}
	if requiresOpenSSHFIDO2(ctx, t, sshCfg, mergedSSHConfigIdentities) {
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

func formatPlanReason(base, offloadReason string, fallbackTriggers []string) string {
	parts := []string{base}
	if offloadReason != "" {
		parts = append(parts, offloadReason)
	}
	if len(fallbackTriggers) > 0 {
		parts = append(parts, "openssh fallback: "+strings.Join(fallbackTriggers, ", "))
	}
	return strings.Join(parts, "; ")
}
