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
	// ControlSocket lets an out-of-daemon client (MAS in-process core) reach
	// Mesh through the local netd. Used only when the Mesh funcs above are nil.
	ControlSocket string
	// TCP opens plain or TUN-bypassed TCP. Defaults to bypass.Dial; tests inject
	// an in-memory network here.
	TCP func(ctx context.Context, network, addr string, o bypass.DialOptions) (net.Conn, bypass.Bound, error)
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
		c, _, err := d.DialHop(ctx, addr, hint)
		return c, err
	}
}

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
		var c net.Conn
		var err error
		switch {
		case d.cfg.MeshHostSSH != nil:
			c, err = d.cfg.MeshHostSSH(ctx, peerID)
		case strings.TrimSpace(d.cfg.ControlSocket) != "":
			c, err = dialMeshHostSSHOverControlSocket(ctx, d.cfg.ControlSocket, peerID)
		default:
			return nil, RouteInfo{}, errors.New("mesh host SSH dialer is not configured")
		}
		if err != nil {
			return nil, RouteInfo{}, err
		}
		info.Kind = meshKindOf(c)
		info.Via = []string{peerID}
		info.PeerService = proto.PeerServiceHostSSH
		info.ObservedAt = time.Now()
		return c, info, nil
	}

	if peerID != "" {
		// Fail closed: a Mesh target never falls back to local TCP.
		var c net.Conn
		var err error
		switch {
		case d.cfg.MeshSubnet != nil:
			c, err = d.cfg.MeshSubnet(ctx, peerID, addr)
		case strings.TrimSpace(d.cfg.ControlSocket) != "":
			c, err = dialMeshSubnetOverControlSocket(ctx, d.cfg.ControlSocket, peerID, addr)
		default:
			return nil, RouteInfo{}, errors.New("mesh subnet dialer is not configured")
		}
		if err != nil {
			return nil, RouteInfo{}, err
		}
		info.Kind = meshKindOf(c)
		info.Via = []string{peerID}
		info.PeerService = proto.PeerServiceSubnet
		info.ObservedAt = time.Now()
		return c, info, nil
	}

	interactive := sshcore.NormalizePoolLane(hint.Lane) == sshcore.PoolLaneInteractive
	c, bound, err := d.cfg.TCP(ctx, "tcp", addr, bypass.DialOptions{Bypass: hint.BypassTUN, Interactive: interactive})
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
func (d *NetDialer) Dial(ctx context.Context, p RoutePlan, lane Lane) (net.Conn, RouteInfo, error) {
	if len(p.Candidates) == 0 {
		return nil, RouteInfo{}, errors.New("route plan has no candidates")
	}
	var errs []error
	for _, step := range p.Candidates {
		if step.Engine != proto.EngineSSHCore || step.Kind == proto.RouteLocal {
			errs = append(errs, fmt.Errorf("%s/%s: %w", step.Kind, step.Engine, ErrNotDialable))
			continue
		}
		req := p.Target.ToConnectionRequest(step)
		addr, viaFirst := firstHopAddr(p.Target)
		hint := sshcore.TransportHint{
			BypassTUN:  step.BypassTUN,
			PeerNodeID: req.PeerNodeID,
			PeerRoute:  req.PeerRoute,
			Lane:       string(lane),
		}
		if viaFirst != "" {
			// The first hop is a jump host reached directly; Mesh applies to the target only.
			hint.PeerNodeID, hint.PeerRoute = "", ""
		}
		c, info, err := d.DialHop(ctx, addr, hint)
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", step.Kind, err))
			continue
		}
		// The plan decided the kind (lan vs direct vs jump); keep the observed
		// facts (binding, mesh link) from the dial.
		info.Kind = refineKind(step.Kind, info.Kind)
		if len(step.Via) > 0 {
			info.Via = append([]string(nil), step.Via...)
		}
		if step.PeerService != "" {
			info.PeerService = step.PeerService
		}
		return c, info, nil
	}
	return nil, RouteInfo{}, errors.Join(errs...)
}

func (d *NetDialer) withTimeout(ctx context.Context) (context.Context, context.CancelFunc) {
	if _, ok := ctx.Deadline(); ok {
		return ctx, func() {}
	}
	return context.WithTimeout(ctx, d.cfg.Timeout)
}

// firstHopAddr returns host:port of the first network hop: the outermost jump
// host when there is a chain, else the target itself.
func firstHopAddr(t Target) (addr, via string) {
	if len(t.JumpChain) > 0 {
		j := t.JumpChain[0]
		a := net.JoinHostPort(strings.TrimSpace(j.Host), strconv.Itoa(normalizePort(j.Port)))
		return a, a
	}
	return net.JoinHostPort(strings.TrimSpace(t.Host), strconv.Itoa(normalizePort(t.Port))), ""
}

func normalizePort(p int) int {
	if p <= 0 || p > 65535 {
		return 22
	}
	return p
}

// meshKindOf reads the Mesh link type a stream reports (direct UDP path or relay).
func meshKindOf(c net.Conn) proto.RouteKind {
	if lt, ok := c.(interface{ MeshLinkType() string }); ok && strings.EqualFold(lt.MeshLinkType(), string(proto.LinkRelay)) {
		return proto.RouteMeshRelay
	}
	return proto.RouteMeshDirect
}

// refineKind keeps the planner's classification except where the dial
// observed something more specific about a Mesh path.
func refineKind(planned, observed proto.RouteKind) proto.RouteKind {
	switch planned {
	case proto.RouteMeshDirect, proto.RouteMeshRelay:
		return observed
	case "":
		return observed
	default:
		return planned
	}
}
