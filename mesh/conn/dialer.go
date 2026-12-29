package conn

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// NetDialerConfig wires the platform-specific ways to reach a peer. Every
// field is optional; a route whose dialer is missing fails closed.
type NetDialerConfig struct {
	// MeshSubnet opens a Mesh SUBNET_TCP stream to targetAddr behind peerNodeID
	// (in netd: Daemon.DialPeerSubnetTCP; on iOS: the in-process engine).
	MeshSubnet func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error)
	// MeshHostSSH opens a Mesh HOST_SSH stream to peerNodeID's own sshd.
	MeshHostSSH func(ctx context.Context, peerNodeID string) (net.Conn, error)
	// TCP opens plain or TUN-bypassed TCP. Defaults to bypass.Dial; tests inject
	// an in-memory network here.
	TCP func(ctx context.Context, network, addr string, o bypass.DialOptions) (net.Conn, bypass.Bound, error)
	// EgressPolicy is the single centralized HARD-P0-5 egress policy consulted for direct-SSH dials.
	EgressPolicy bypass.EgressPolicy
	// Timeout bounds one hop dial when the context has no deadline (default 15s).
	Timeout time.Duration
}

// NetDialer is the only place AirTTY opens the first-hop byte stream of a
// connection. It implements Dialer and supplies sshcore.DialOptions.Transport.
type NetDialer struct {
	cfg NetDialerConfig
}

// NewNetDialer returns a dialer with defaults filled in.
func NewNetDialer(cfg NetDialerConfig) *NetDialer {
	if cfg.TCP == nil {
		cfg.TCP = bypass.Dial
	}
	if cfg.Timeout <= 0 {
		cfg.Timeout = 15 * time.Second
	}
	return &NetDialer{cfg: cfg}
}

var _ Dialer = (*NetDialer)(nil)

// Transport adapts the dialer to sshcore's injected first-hop function.
func (d *NetDialer) Transport() sshcore.TransportFunc {
	return func(ctx context.Context, addr string, hint sshcore.TransportHint) (net.Conn, error) {
		c, route, err := d.DialHop(ctx, addr, hint)
		if err == nil && route.BypassTUN {
			c = &interfaceBoundConn{Conn: c, name: route.Interface}
		}
		return c, err
	}
}

type interfaceBoundConn struct {
	net.Conn
	name string
}

func (c *interfaceBoundConn) BoundInterface() (string, bool) { return c.name, true }

// DialHop opens the stream for one hop and reports what actually happened.
// The returned RouteInfo has Kind direct, meshDirect or meshRelay; callers that
// know the whole plan (jump chains, LAN classification) refine it.
func (d *NetDialer) DialHop(ctx context.Context, addr string, hint sshcore.TransportHint) (net.Conn, RouteInfo, error) {
	ctx, cancel := d.withTimeout(ctx)
	defer cancel()

	peerID := strings.TrimSpace(hint.PeerNodeID)
	info := RouteInfo{Engine: proto.EngineSSHCore, RTTms: -1}

	if sshcore.IsHostSSHRoute(hint.PeerRoute) {
		if peerID == "" {
			return nil, RouteInfo{}, errors.New("peerNodeId is required for HOST_SSH route")
		}
		// Fail closed: HOST_SSH never falls back to SUBNET_TCP or local TCP.
		if d.cfg.MeshHostSSH == nil {
			return nil, RouteInfo{}, errors.New("mesh host SSH dialer is not configured")
		}
		c, err := d.cfg.MeshHostSSH(ctx, peerID)
		if err != nil {
			return nil, RouteInfo{}, err
		}
		return c, meshHopRoute(c, peerID, proto.PeerServiceHostSSH), nil
	}

	if peerID != "" {
		// Fail closed: a Mesh target never falls back to local TCP.
		if d.cfg.MeshSubnet == nil {
			return nil, RouteInfo{}, errors.New("mesh subnet dialer is not configured")
		}
		c, err := d.cfg.MeshSubnet(ctx, peerID, addr)
		if err != nil {
			return nil, RouteInfo{}, err
		}
		return c, meshHopRoute(c, peerID, proto.PeerServiceSubnet), nil
	}

	decision := d.resolveDirectSSHDecision(addr, hint)
	if hint.DialCommand != "" {
		if decision.Mode == bypass.EgressBypassStrict {
			return nil, RouteInfo{}, bypass.RouteUnavailable(bypass.EgressDirectSSH, "ProxyCommand cannot satisfy strict TUN bypass", nil)
		}
		c, err := dialProxyCommand(ctx, hint.DialCommand, addr)
		if err != nil {
			return nil, RouteInfo{}, err
		}
		info.Kind, info.ObservedAt = proto.RouteDirect, time.Now()
		return c, info, nil
	}
	c, bound, err := d.cfg.TCP(ctx, "tcp", addr, bypass.DialOptions{
		Bypass:       decision.Mode != bypass.EgressDirectOS,
		SSHTransport: true,
		Purpose:      bypass.EgressDirectSSH,
		Decision:     decision,
	})
	if err != nil {
		return nil, RouteInfo{}, err
	}
	info.Kind = proto.RouteDirect
	info.BypassTUN = bound.Pinned()
	info.Interface = bound.Name
	info.ObservedAt = time.Now()
	return c, info, nil
}

// Dial tries the plan's sshcore candidates in order and returns the first
// stream that opens. For jump routes the stream reaches the outermost jump host;
// sshcore tunnels the remaining hops over SSH.
func (d *NetDialer) Dial(ctx context.Context, p RoutePlan) (net.Conn, RouteInfo, error) {
	if len(p.Candidates) == 0 {
		return nil, RouteInfo{}, errors.New("route plan has no candidates")
	}
	var errs []error
	for _, step := range p.Candidates {
		if step.Engine != proto.EngineSSHCore || step.Kind == proto.RouteLocal {
			errs = append(errs, fmt.Errorf("%s/%s: %w", step.Kind, step.Engine, ErrNotDialable))
			continue
		}
		c, info, err := d.dialPlanStep(ctx, p, step)
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", step.Kind, err))
			continue
		}
		return c, info, nil
	}
	return nil, RouteInfo{}, errors.Join(errs...)
}

// DialOpenSSH opens the preferred first hop for the authenticated OpenSSH helper.
// It returns the raw transport, leaving SSH handshakes and jump forwarding to
// the caller's OpenSSH process.
func (d *NetDialer) DialOpenSSH(ctx context.Context, p RoutePlan) (net.Conn, RouteInfo, error) {
	if len(p.Candidates) == 0 {
		return nil, RouteInfo{}, errors.New("route plan has no candidates")
	}
	step := p.Candidates[0]
	if step.Engine != proto.EngineOpenSSH || step.Kind == proto.RouteLocal {
		return nil, RouteInfo{}, ErrNotDialable
	}
	return d.dialPlanStep(ctx, p, step)
}

func (d *NetDialer) resolveDirectSSHDecision(addr string, hint sshcore.TransportHint) bypass.DialEgressDecision {
	hostKey := strings.TrimSpace(hint.CanonicalHostKey)
	if hostKey == "" {
		if h, portStr, err := net.SplitHostPort(strings.TrimSpace(addr)); err == nil {
			p, _ := strconv.Atoi(portStr)
			hostKey = bypass.CanonicalDirectSSHHostKey("", h, p)
		}
	}
	// Primary path: honor the single immutable decision stamped by Planner/RequestBuilder.
	if hint.EgressMode.Valid() {
		return bypass.DialEgressDecision{
			Mode:                   hint.EgressMode,
			AllowPublicDNSFallback: hint.AllowPublicDNSFallback,
			AllowCoordinatorSTUN:   true,
			CanonicalHostKey:       hostKey,
		}
	}
	// Fallback for direct DialHop callers without a planned EgressMode: consult the single EgressPolicy.
	if d.cfg.EgressPolicy != nil {
		dec := d.cfg.EgressPolicy.ResolveDialPolicy(bypass.EgressDirectSSH, hostKey)
		if hint.AllowPublicDNSFallback {
			dec.AllowPublicDNSFallback = true
		}
		dec.CanonicalHostKey = hostKey
		return dec
	}
	mode := bypass.EgressDirectOS
	if hint.BypassTUN {
		mode = bypass.EgressBypassBestEffort
	}
	return bypass.DialEgressDecision{
		Mode:                   mode,
		AllowPublicDNSFallback: hint.AllowPublicDNSFallback,
		AllowCoordinatorSTUN:   true,
		CanonicalHostKey:       hostKey,
	}
}

func (d *NetDialer) dialPlanStep(ctx context.Context, plan RoutePlan, step RouteStep) (net.Conn, RouteInfo, error) {
	req := BuildReconnectRequest(plan, step)
	c, info, err := d.DialHop(ctx, firstHopAddr(plan.Target), sshcore.TransportHint{
		BypassTUN:              req.BypassTUN,
		EgressMode:             req.EgressMode,
		AllowPublicDNSFallback: req.AllowPublicDNSFallback,
		CanonicalHostKey:       req.CanonicalHostKey,
		PeerNodeID:             req.PeerNodeID,
		PeerRoute:              req.PeerRoute,
		DialCommand:            req.DialCommand,
	})
	if err != nil {
		return nil, RouteInfo{}, err
	}
	info.Engine = step.Engine
	// The plan distinguishes LAN and jump routes. Preserve the actual Mesh
	// link and socket binding observed by the first-hop dial.
	info.Kind = refineKind(step.Kind, info.Kind)
	if step.Kind == proto.RouteJump || (step.Kind == info.Kind && len(info.Via) < len(step.Via)) {
		info.Via = append([]string(nil), step.Via...)
	}
	if step.PeerService != "" {
		info.PeerService = step.PeerService
	}
	return c, info, nil
}

func meshHopRoute(c net.Conn, peerID string, service PeerService) RouteInfo {
	info := RouteInfo{Kind: proto.RouteMeshDirect, Via: []string{peerID}}
	if source, ok := c.(interface {
		ObserveMeshRoute() (proto.RouteInfo, <-chan struct{})
	}); ok {
		if observed, _ := source.ObserveMeshRoute(); observed.Kind != "" {
			info = observed
		}
	}
	info.Engine, info.RTTms, info.PeerService = proto.EngineSSHCore, -1, service
	if info.ObservedAt.IsZero() {
		info.ObservedAt = time.Now()
	}
	return info
}

func (d *NetDialer) withTimeout(ctx context.Context) (context.Context, context.CancelFunc) {
	if _, ok := ctx.Deadline(); ok {
		return ctx, func() {}
	}
	return context.WithTimeout(ctx, d.cfg.Timeout)
}

// firstHopAddr returns host:port of the first network hop: the outermost jump
// host when there is a chain, else the target itself.
func firstHopAddr(t ConnectionTarget) string {
	if len(t.JumpChain) > 0 {
		j := t.JumpChain[0]
		return net.JoinHostPort(stripIPv6Brackets(strings.TrimSpace(j.Host)), strconv.Itoa(normalizePort(j.Port)))
	}
	return net.JoinHostPort(stripIPv6Brackets(strings.TrimSpace(t.Host)), strconv.Itoa(normalizePort(t.Port)))
}

func normalizePort(p int) int {
	if p <= 0 || p > 65535 {
		return 22
	}
	return p
}

// refineKind keeps the planner's classification except where the dial
// observed something more specific about a Mesh path.
func refineKind(planned, observed proto.RouteKind) proto.RouteKind {
	switch planned {
	case proto.RouteMeshDirect, proto.RouteMeshRelay:
		return observed
	case proto.RouteLAN:
		if observed == proto.RouteMeshRelay {
			return observed
		}
		return planned
	case "":
		return observed
	default:
		return planned
	}
}
