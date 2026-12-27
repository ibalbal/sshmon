package bypass

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"time"

	"sshmon/mesh/conn/sockopt"
)

type egressDialRuntime struct {
	supportsBind       func() bool
	routingSnapshot    func() RoutingSnapshot
	physicalInterfaces func() []physicalIfaceInfo
	platformBestRoute  func(netip.Addr) (routeEntry, bool)
	systemLookupNetIP  func(ctx context.Context, ipNet, host string) ([]netip.Addr, error)
	localDNSServers    func() []string
	publicDNSServers   func() []string
	queryDNSServer     func(ctx context.Context, dnsServer, ipNet, host string, strict bool, purpose EgressPurpose) ([]netip.Addr, error)
	dial               func(ctx context.Context, network, addr string, control func(string, string, syscall.RawConn) error, sshTransport bool) (net.Conn, error)
	bindControl        func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error
	boundForIndex      func(ifIdx int) Bound
	skipDNSCache       bool
}

func prodEgressRuntime() egressDialRuntime {
	return egressDialRuntime{
		supportsBind:       SupportsPhysicalInterfaceBind,
		routingSnapshot:    CurrentRoutingSnapshot,
		physicalInterfaces: getPhysicalInterfacesCached,
		platformBestRoute:  lookupPlatformBestRoute,
		systemLookupNetIP: func(ctx context.Context, ipNet, host string) ([]netip.Addr, error) {
			return net.DefaultResolver.LookupNetIP(ctx, ipNet, host)
		},
		localDNSServers:  getLocalNonFakeDNSServers,
		publicDNSServers: func() []string { return append([]string(nil), bypassFallbackDNSServers...) },
		dial:             prodPlainDial,
		bindControl: func(ifIdx int, strict bool, purpose EgressPurpose) func(string, string, syscall.RawConn) error {
			if strict {
				return makeStrictBindInterfaceControl(ifIdx, purpose)
			}
			return makeBindInterfaceControl(ifIdx)
		},
		boundForIndex: boundFor,
	}
}

func prodPlainDial(ctx context.Context, network, addr string, control func(string, string, syscall.RawConn) error, sshTransport bool) (net.Conn, error) {
	dialControl := control
	if sshTransport {
		dialControl = func(network, address string, raw syscall.RawConn) error {
			if control != nil {
				if err := control(network, address, raw); err != nil {
					return err
				}
			}
			return sockopt.SSHTransportTCPControl(network, address, raw)
		}
	}
	d := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second, Control: dialControl}
	return d.DialContext(ctx, network, addr)
}

// resolveBindInterfaceForTarget determines whether targetIP must be pinned to a physical NIC.
// Strict mode uses dedicated resolveStrictPhysicalInterface (never best-effort TUN exemptions).
func resolveBindInterfaceForTarget(
	snap RoutingSnapshot,
	ifaces []physicalIfaceInfo,
	bestRoute func(netip.Addr) (routeEntry, bool),
	targetIP netip.Addr,
	strict bool,
	purpose EgressPurpose,
) (ifIdx int, needBind bool, err error) {
	if strict {
		return resolveStrictPhysicalInterface(snap, ifaces, bestRoute, targetIP, purpose)
	}
	u := targetIP.Unmap()
	if !u.IsValid() || u.IsLoopback() || u.IsUnspecified() || u.IsMulticast() || u.IsLinkLocalUnicast() || isFakeIP(u) {
		return 0, false, nil
	}

	entries := snap.entriesForFamily(u.Is6())
	var chosen routeEntry
	var found bool
	if bestRoute != nil {
		chosen, found = bestRoute(u)
	}
	if !found {
		chosen, found = lookupRoute(entries, u)
	}
	if !found {
		return 0, false, nil
	}
	if !decideBypassForChosenRoute(entries, chosen, u) {
		return 0, false, nil
	}
	if !snap.hasPhysicalDefault(u.Is6()) {
		return 0, false, nil
	}
	idx, _ := selectPhysicalInterfaceFromList(ifaces, u, u.Is6())
	if idx <= 0 {
		return 0, false, nil
	}
	return idx, true, nil
}

// resolveStrictPhysicalInterface proves a concrete physical egress interface for targetIP
// under EgressBypassStrict. Unlike best-effort bypass, narrow virtual/TUN routes (such as
// 10.0.0.0/8 or 100.64.0.0/10 on utun) are NEVER exempted: any non-loopback destination
// MUST bind strictly to a proven physical interface or fail closed with ErrRouteUnavailable.
func resolveStrictPhysicalInterface(
	snap RoutingSnapshot,
	ifaces []physicalIfaceInfo,
	bestRoute func(netip.Addr) (routeEntry, bool),
	targetIP netip.Addr,
	purpose EgressPurpose,
) (ifIdx int, needBind bool, err error) {
	u := targetIP.Unmap()
	if !u.IsValid() {
		return 0, false, RouteUnavailable(purpose, "invalid destination IP", nil)
	}
	if isFakeIP(u) {
		return 0, false, RouteUnavailable(purpose, "fake-IP address cannot bypass TUN in strict egress mode", nil)
	}
	if u.IsLoopback() {
		return 0, false, nil
	}
	if u.IsUnspecified() || u.IsMulticast() {
		return 0, false, RouteUnavailable(purpose, "non-unicast destination rejected in strict egress mode", nil)
	}

	wantV6 := u.Is6()
	entries := snap.entriesForFamily(wantV6)
	var chosen routeEntry
	var found bool
	if bestRoute != nil {
		chosen, found = bestRoute(u)
	}
	if !found {
		chosen, found = lookupRoute(entries, u)
	}

	// 1. If the OS route selects a non-virtual interface that exists as an active physical NIC
	//    for this family, explicitly pin to it so a concurrent TUN activation cannot hijack it.
	if found && !chosen.isVirtual() {
		if idx := matchPhysicalInterfaceByName(ifaces, chosen.iface, wantV6); idx > 0 {
			return idx, true, nil
		}
	}

	// 2. If targetIP falls directly inside a physical interface's attached subnet, pin to it
	//    even if a virtual interface installed an overlapping narrow route (e.g. 10.0.0.0/8).
	if idx := selectPhysicalInterfaceForDirectSubnet(ifaces, u, wantV6); idx > 0 {
		return idx, true, nil
	}

	// 3. Otherwise (narrow or broad virtual/TUN route, or non-local target), require a proven
	//    physical default uplink when the routing table is present, plus a bindable physical NIC.
	if len(entries) > 0 && !snap.hasPhysicalDefault(wantV6) {
		return 0, false, RouteUnavailable(purpose, "no physical default uplink for strict TUN bypass", nil)
	}
	idx, _ := selectPhysicalInterfaceFromList(ifaces, u, wantV6)
	if idx <= 0 {
		return 0, false, RouteUnavailable(purpose, "no bindable physical interface for strict TUN bypass", nil)
	}
	return idx, true, nil
}

func matchPhysicalInterfaceByName(ifaces []physicalIfaceInfo, name string, wantV6 bool) int {
	want := strings.ToLower(strings.TrimSpace(name))
	if want == "" {
		return 0
	}
	for _, iface := range ifaces {
		if strings.ToLower(strings.TrimSpace(iface.Name)) != want || iface.Index <= 0 {
			continue
		}
		if wantV6 && len(iface.IPv6) > 0 {
			return iface.Index
		}
		if !wantV6 && len(iface.IPv4) > 0 {
			return iface.Index
		}
	}
	return 0
}

func selectPhysicalInterfaceForDirectSubnet(ifaces []physicalIfaceInfo, targetIP netip.Addr, wantV6 bool) int {
	bestBits := -1
	bestIdx := 0
	for _, iface := range ifaces {
		if iface.Index <= 0 {
			continue
		}
		prefixes := iface.IPv4
		if wantV6 {
			prefixes = iface.IPv6
		}
		for _, pfx := range prefixes {
			if pfx.Contains(targetIP) && pfx.Bits() > bestBits {
				bestBits = pfx.Bits()
				bestIdx = iface.Index
			}
		}
	}
	return bestIdx
}

// ResolveStrictPhysicalInterfaceLive resolves the required physical interface bind for targetIP
// under EgressBypassStrict against live host routing/interface state (shared by TCP, DNS, and
// MagicSock auxiliary UDP sockets).
func ResolveStrictPhysicalInterfaceLive(targetIP netip.Addr, purpose EgressPurpose) (ifIdx int, needBind bool, err error) {
	u := targetIP.Unmap()
	if u.IsValid() && u.IsLoopback() {
		return 0, false, nil
	}
	if !SupportsPhysicalInterfaceBind() {
		return 0, false, RouteUnavailable(purpose, "physical interface binding unavailable", nil)
	}
	return resolveStrictPhysicalInterface(CurrentRoutingSnapshot(), getPhysicalInterfacesCached(), lookupPlatformBestRoute, u, purpose)
}

// StrictMeshUDPBindCheck evaluates MagicSock's shared UDP socket for address family v6
// under EgressBypassStrict. Unlike best-effort bypass, strict mode ALWAYS proves and pins
// to a physical default uplink (even when only narrow virtual routes or no proxy TUN exist)
// and fails closed with ErrRouteUnavailable when no physical default uplink exists.
func StrictMeshUDPBindCheck(snap RoutingSnapshot, ifaces []physicalIfaceInfo, v6 bool) (ifIdx int, needBind bool, err error) {
	entries := snap.entriesForFamily(v6)
	if len(entries) > 0 && !snap.hasPhysicalDefault(v6) {
		return 0, false, RouteUnavailable(EgressMeshPeer, "no physical default uplink for strict UDP bypass", nil)
	}
	idx, _ := selectPhysicalInterfaceFromList(ifaces, netip.Addr{}, v6)
	if idx <= 0 {
		return 0, false, RouteUnavailable(EgressMeshPeer, "no bindable physical interface for strict UDP bypass", nil)
	}
	return idx, true, nil
}

// StrictMeshUDPBindCheckLive runs StrictMeshUDPBindCheck against the current cached host state.
func StrictMeshUDPBindCheckLive(snap RoutingSnapshot, v6 bool) (ifIdx int, needBind bool, err error) {
	if !SupportsPhysicalInterfaceBind() {
		return 0, false, RouteUnavailable(EgressMeshPeer, "physical interface binding unavailable", nil)
	}
	return StrictMeshUDPBindCheck(snap, getPhysicalInterfacesCached(), v6)
}

// ResolveUDPAddrWithDecision resolves addr for UDP dialing according to decision.
// Under EgressBypassStrict, DNS failure or missing physical-bind support fails closed
// with ErrRouteUnavailable instead of falling back to OS/TUN resolution.
func ResolveUDPAddrWithDecision(ctx context.Context, network, addr string, purpose EgressPurpose, decision DialEgressDecision) (*net.UDPAddr, error) {
	return resolveUDPAddrWithRuntime(ctx, prodEgressRuntime(), network, addr, effectivePurpose(purpose), decision)
}

func resolveUDPAddrWithRuntime(ctx context.Context, rt egressDialRuntime, network, addr string, purpose EgressPurpose, decision DialEgressDecision) (*net.UDPAddr, error) {
	if !decision.Mode.Valid() || decision.Mode == EgressDirectOS {
		return net.ResolveUDPAddr(network, addr)
	}
	strict := decision.Mode == EgressBypassStrict
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return nil, fmt.Errorf("invalid port %q", portStr)
	}
	if strict {
		if lb, ok := strictLoopbackLiteral(ipNetworkForProto(network), host); ok {
			return &net.UDPAddr{IP: lb.AsSlice(), Port: port}, nil
		}
	} else if isLoopbackHost(host) {
		return net.ResolveUDPAddr(network, addr)
	}
	if !rt.supportsBind() {
		if strict {
			return nil, RouteUnavailable(purpose, "physical interface binding unavailable", nil)
		}
		return net.ResolveUDPAddr(network, addr)
	}
	addrs, err := resolveHostWithRuntime(ctx, rt, ipNetworkForProto(network), host, purpose, decision)
	if err != nil || len(addrs) == 0 {
		if strict {
			if errors.Is(err, ErrRouteUnavailable) {
				return nil, err
			}
			return nil, RouteUnavailable(purpose, "strict UDP DNS resolution failed", err)
		}
		return net.ResolveUDPAddr(network, addr)
	}
	chosen := addrs[0]
	if strict && isFakeIP(chosen) {
		return nil, RouteUnavailable(purpose, "fake-IP address cannot bypass TUN", nil)
	}
	if strict && chosen.IsLoopback() {
		return nil, RouteUnavailable(purpose, "DNS-resolved loopback address rejected in strict egress mode", nil)
	}
	return &net.UDPAddr{IP: chosen.AsSlice(), Port: port}, nil
}

func dialWithRuntime(ctx context.Context, rt egressDialRuntime, network, addr string, o DialOptions) (net.Conn, Bound, error) {
	decision := EffectiveDecision(o)
	purpose := effectivePurpose(o.Purpose)
	if decision.Mode == EgressDirectOS {
		c, err := rt.dial(ctx, network, addr, nil, o.SSHTransport)
		return c, Bound{}, err
	}

	strict := decision.Mode == EgressBypassStrict
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return nil, Bound{}, err
	}
	if strict {
		if lb, ok := strictLoopbackLiteral(ipNetworkForProto(network), host); ok {
			target := net.JoinHostPort(lb.String(), portStr)
			c, err := rt.dial(ctx, concreteDialNetwork(network, lb), target, nil, o.SSHTransport)
			return c, Bound{}, err
		}
	} else if isLoopbackHost(host) {
		c, err := rt.dial(ctx, network, addr, nil, o.SSHTransport)
		return c, Bound{}, err
	}
	if !rt.supportsBind() {
		if strict {
			return nil, Bound{}, RouteUnavailable(purpose, "physical interface binding unavailable", nil)
		}
		c, err := rt.dial(ctx, network, addr, nil, o.SSHTransport)
		return c, Bound{}, err
	}

	addrs, err := resolveHostWithRuntime(ctx, rt, ipNetworkForProto(network), host, purpose, decision)
	if err != nil || len(addrs) == 0 {
		if strict {
			if errors.Is(err, ErrRouteUnavailable) {
				return nil, Bound{}, err
			}
			return nil, Bound{}, RouteUnavailable(purpose, "strict bypass DNS resolution failed", err)
		}
		c, err := rt.dial(ctx, network, addr, nil, o.SSHTransport)
		return c, Bound{}, err
	}

	snap := rt.routingSnapshot()
	ifaces := rt.physicalInterfaces()

	var lastErr error
	var strictErr error
	triedPinned := false
	for _, ip := range addrs {
		if ctx.Err() != nil {
			return nil, Bound{}, ctx.Err()
		}
		if strict && ip.IsLoopback() {
			strictErr = RouteUnavailable(purpose, "DNS-resolved loopback address rejected in strict egress mode", nil)
			continue
		}
		target := net.JoinHostPort(ip.String(), portStr)
		dialNet := concreteDialNetwork(network, ip)
		ifIdx, needBind, routeErr := resolveBindInterfaceForTarget(snap, ifaces, rt.platformBestRoute, ip, strict, purpose)
		if routeErr != nil {
			strictErr = routeErr
			continue
		}
		if !needBind {
			conn, derr := rt.dial(ctx, dialNet, target, nil, o.SSHTransport)
			if derr == nil {
				return conn, Bound{}, nil
			}
			lastErr = derr
			continue
		}

		attempt := 6 * time.Second
		if dl, ok := ctx.Deadline(); ok {
			remaining := time.Until(dl)
			if strict {
				if remaining < attempt {
					attempt = remaining
				}
			} else if half := remaining / 2; half < attempt {
				attempt = half
			}
		}
		triedPinned = true
		actx, cancel := context.WithTimeout(ctx, attempt)
		conn, derr := rt.dial(actx, dialNet, target, rt.bindControl(ifIdx, strict, purpose), o.SSHTransport)
		cancel()
		if derr == nil {
			bound := Bound{}
			if rt.supportsBind() {
				bound = rt.boundForIndex(ifIdx)
			}
			return conn, bound, nil
		}
		lastErr = derr
	}
	if ctx.Err() != nil {
		return nil, Bound{}, ctx.Err()
	}
	if strict {
		if strictErr != nil {
			return nil, Bound{}, strictErr
		}
		if triedPinned {
			if errors.Is(lastErr, ErrRouteUnavailable) {
				return nil, Bound{}, lastErr
			}
			return nil, Bound{}, RouteUnavailable(purpose, "strict physical bypass dial failed without OS/TUN fallback", lastErr)
		}
		return nil, Bound{}, lastErr
	}
	if !triedPinned && lastErr != nil {
		return nil, Bound{}, lastErr
	}
	if conn, derr := rt.dial(ctx, network, addr, nil, o.SSHTransport); derr == nil {
		return conn, Bound{}, nil
	} else if lastErr == nil {
		lastErr = derr
	}
	return nil, Bound{}, lastErr
}
