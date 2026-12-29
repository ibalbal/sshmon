package netd

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

func (m *MagicSock) currentRelayDialer() *websocket.Dialer {
	m.relayMu.Lock()
	d := m.relayDialer
	m.relayMu.Unlock()
	return d
}

func (m *MagicSock) dialRelayWSS(ctx context.Context, network, addr string) (net.Conn, error) {
	decision := m.resolveEgressDecision(bypass.EgressRelayWSS)
	c, _, err := bypass.Dial(ctx, network, addr, bypass.DialOptions{
		Bypass:   decision.Mode != bypass.EgressDirectOS,
		Purpose:  bypass.EgressRelayWSS,
		Decision: decision,
	})
	return c, err
}

func (m *MagicSock) resolveUDPRelayAddr(ctx context.Context, network, hostPort string) (*net.UDPAddr, error) {
	decision := m.resolveEgressDecision(bypass.EgressRelayUDP)
	return m.resolveUDPAddrWithPolicy(ctx, network, hostPort, bypass.EgressRelayUDP, decision)
}

func (m *MagicSock) resolveDualStackUDPRelayAddr(host string, port int) (*net.UDPAddr, error) {
	return m.resolveDualStackUDPRelayAddrCtx(context.Background(), host, port)
}

func (m *MagicSock) resolveDualStackUDPRelayAddrCtx(ctx context.Context, host string, port int) (*net.UDPAddr, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	allowV6 := m.udp6Conn != nil || m.udpConnDualStack
	if allowV6 {
		rCtx, rCancel := context.WithTimeout(ctx, 2*time.Second)
		ua, err := m.resolveUDPRelayAddr(rCtx, "udp", hostPort)
		rCancel()
		if err == nil && ua != nil {
			return canonicalizeUDPAddr(ua), nil
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	rCtx, rCancel := context.WithTimeout(ctx, 2*time.Second)
	ua, err := m.resolveUDPRelayAddr(rCtx, "udp4", hostPort)
	rCancel()
	if err != nil || ua == nil {
		return nil, err
	}
	return canonicalizeUDPAddr(ua), nil
}

// parseLiteralUDPAddr parses IP:port or [IPv6%zone]:port literals without touching OS DNS.
func parseLiteralUDPAddr(raw string) (*net.UDPAddr, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, false
	}
	if ap, err := netip.ParseAddrPort(trimmed); err == nil {
		u := ap.Addr().Unmap()
		return &net.UDPAddr{IP: u.AsSlice(), Port: int(ap.Port()), Zone: u.Zone()}, true
	}
	host, portStr, err := net.SplitHostPort(trimmed)
	if err != nil {
		return nil, false
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return nil, false
	}
	ip, err := netip.ParseAddr(strings.Trim(host, "[]"))
	if err != nil {
		return nil, false
	}
	u := ip.Unmap()
	return &net.UDPAddr{IP: u.AsSlice(), Port: port, Zone: u.Zone()}, true
}

// resolveMeshUDPAddr parses literal IP:port directly and routes any hostname through the
// centralized EgressPolicy UDP resolver (preventing raw net.ResolveUDPAddr DNS leaks).
func (m *MagicSock) resolveMeshUDPAddr(ctx context.Context, raw string) (*net.UDPAddr, error) {
	if ua, ok := parseLiteralUDPAddr(raw); ok {
		return ua, nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	decision := m.resolveEgressDecision(bypass.EgressMeshPeer)
	return bypass.ResolveUDPAddrWithDecision(ctx, "udp", raw, bypass.EgressMeshPeer, decision)
}

func (m *MagicSock) expandPunchTargetsWithPolicy(ctx context.Context, endpoints []proto.CandidateEndpoint, peerNAT proto.NATType) (all []*net.UDPAddr, stunBase []*net.UDPAddr) {
	return expandPunchTargetsWithResolver(endpoints, peerNAT, func(raw string) (*net.UDPAddr, error) {
		return m.resolveMeshUDPAddr(ctx, raw)
	})
}

func expandPunchTargetsWithResolver(endpoints []proto.CandidateEndpoint, peerNAT proto.NATType, resolve func(string) (*net.UDPAddr, error)) (all []*net.UDPAddr, stunBase []*net.UDPAddr) {
	ordered := append([]proto.CandidateEndpoint(nil), endpoints...)
	sort.SliceStable(ordered, func(i, j int) bool {
		return endpointKindPriority(ordered[i].Kind) < endpointKindPriority(ordered[j].Kind)
	})

	seen := make(map[string]bool)
	addAddr := func(ua *net.UDPAddr) {
		if ua == nil || ua.Port <= 0 || ua.Port > 65535 {
			return
		}
		norm := canonicalizeUDPAddr(ua)
		key := norm.String()
		if !seen[key] {
			seen[key] = true
			all = append(all, norm)
		}
	}

	for _, ep := range ordered {
		ua, err := resolve(ep.Addr)
		if err != nil || ua == nil {
			continue
		}
		addAddr(ua)
		if ep.Kind == "upnp" {
			stunBase = append(stunBase, canonicalizeUDPAddr(ua))
		}
		if ep.Kind == "stun4" {
			stunBase = append(stunBase, canonicalizeUDPAddr(ua))
			stride := ep.Stride
			if stride == 0 && peerNAT == proto.NATSequentialSymmetric {
				stride = 1
			}
			if stride != 0 {
				for k := 1; k <= 32; k++ {
					nextPort := ua.Port + k*stride
					if nextPort > 1024 && nextPort <= 65535 {
						addAddr(&net.UDPAddr{IP: ua.IP, Port: nextPort, Zone: ua.Zone})
					}
				}
				for k := 1; k <= 8; k++ {
					prevPort := ua.Port - k*stride
					if prevPort > 1024 && prevPort <= 65535 {
						addAddr(&net.UDPAddr{IP: ua.IP, Port: prevPort, Zone: ua.Zone})
					}
				}
			}
		}
	}
	return all, stunBase
}

// OnEgressPolicyChanged synchronously reconciles UDP primary/aux bindings, evicts stale aux
// sockets, clears stale UDP relay endpoints, and unconditionally resets active/in-flight WSS
// relay sessions so zero post-switch packets cross a prior-policy transport (HARD-P0-5).
func (m *MagicSock) OnEgressPolicyChanged() {
	m.refreshBypassTUNBindingImpl(true)
	m.forceResetRelayForEgressChange()
}

func (m *MagicSock) forceResetRelayForEgressChange() {
	// 1. Clear resolved UDP relay endpoints and schedule re-resolution ATOMICALLY inside
	//    regionCfgMu keyed to this exact regionCfgSeq. Any concurrent DisconnectRelay (logout)
	//    or newer ConfigureRelayRegions advances regionCfgSeq and clears lastRegionCfg +
	//    regionCfgPending, permanently invalidating this re-resolution task with zero
	//    possibility of resurrecting logged-out relay URLs or tokens.
	m.regionCfgMu.Lock()
	m.regionCfgSeq++
	seq := m.regionCfgSeq
	if m.regionCfgCancel != nil {
		m.regionCfgCancel()
	}
	m.udpRelayMu.Lock()
	m.clearUDPRelayLocked()
	m.udpRelayMu.Unlock()
	if m.lastRegionCfg != nil {
		select {
		case <-m.closedCh:
			m.regionCfgPending = nil
		default:
			m.regionCfgPending = &relayRegionConfigReq{
				seq:             seq,
				serverURL:       m.lastRegionCfg.serverURL,
				defaultPort:     m.lastRegionCfg.defaultPort,
				defaultTokenB64: m.lastRegionCfg.defaultTokenB64,
				regions:         append([]proto.RelayRegion(nil), m.lastRegionCfg.regions...),
			}
			if !m.regionCfgRunning {
				m.regionCfgRunning = true
				go m.runRelayRegionConfigWorker()
			}
		}
	} else {
		m.regionCfgPending = nil
	}
	m.regionCfgMu.Unlock()

	// 2. Unconditionally bump relayGen, cancel any in-flight WSS dial, close any active WSS
	//    session (even with recent traffic < 10s), and drain stale queued frames.
	m.relayMu.Lock()
	m.relayGen++
	old := m.relaySession
	m.relaySession = nil
	m.relayConnected.Store(false)
	m.clearRelayEgressErrLocked()
	cancelDial := m.relayDialCancel
	m.relayDialCancel = nil
	m.relayDialCall = nil
	m.relayNextDialAfter = time.Time{}
	m.relayDialBackoff = 0
	m.relayMu.Unlock()

	if cancelDial != nil {
		cancelDial()
	}
	if old != nil {
		old.close()
	}
	m.drainRelayTxQueue()
	m.signalRelayStatus()

	// 3. Wake background WSS relay if configured.
	if m.relayConfigured.Load() && !m.lazyRelayDial.Load() {
		m.wakeRelayLoop()
	}
}

func isStrictRelayURLForbidden(rawURL string) bool {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u == nil {
		return false
	}
	h := strings.Trim(strings.TrimSpace(u.Hostname()), "[]")
	if ip, err := netip.ParseAddr(h); err == nil {
		ip = ip.Unmap()
		return ip.Is4() && fakeIPv4Prefix.Contains(ip)
	}
	return false
}

func (m *MagicSock) selectUDPRelayTargetForEgress(destNodeID string) (*net.UDPAddr, [udpRelayTokenSize]byte, *udpRelayRegionEndpoint, int, uint64, bool, error) {
	nowNs := time.Now().UnixNano()
	cutoff := nowNs - int64(udpRelayFreshWindow)
	curGen := m.currentUDPEgressSnapshot().gen

	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()

	if peerRegion := m.peerRelayHints[destNodeID]; peerRegion != "" {
		for _, r := range m.udpRelayRegions {
			if r.id == peerRegion && r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
				return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), r.egressGen, true, nil
			}
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.id == m.homeRelayID && r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), r.egressGen, true, nil
		}
	}
	for _, r := range m.udpRelayRegions {
		if r.hasToken && r.udpAddr != nil && atomic.LoadInt64(&r.lastPongNs) >= cutoff {
			return r.udpAddr, r.token, r, endpointInnerPayloadCap(r), r.egressGen, true, nil
		}
	}
	last := m.lastUDPRelayPongNs.Load()
	if m.udpRelayAddr != nil && m.udpRelayHasToken && last >= cutoff {
		return m.udpRelayAddr, m.udpRelayToken, nil, udpRelayMaxInnerPayload, m.udpRelayAddrGen, true, nil
	}
	if m.udpRelayStrictErr != nil && m.udpRelayStrictErrGen == curGen {
		return nil, [udpRelayTokenSize]byte{}, nil, udpRelayMaxInnerPayload, 0, false, m.udpRelayStrictErr
	}
	return nil, [udpRelayTokenSize]byte{}, nil, udpRelayMaxInnerPayload, 0, false, nil
}

// LastSTUNEgressError returns the most recent strict-egress refusal (ErrRouteUnavailable)
// observed during NAT probing, or nil if the latest probe succeeded or failed non-strictly.
func (m *MagicSock) LastSTUNEgressError() error {
	if p := m.lastSTUNEgressErr.Load(); p != nil {
		return *p
	}
	return nil
}

func (m *MagicSock) setLastSTUNEgressError(err error) {
	if err == nil {
		m.lastSTUNEgressErr.Store(nil)
		return
	}
	e := err
	m.lastSTUNEgressErr.Store(&e)
}

// ProbeNATStrict runs coordinator STUN (IPv4 + IPv6 when AllowCoordinatorSTUN) and optional
// third-party public STUN (IPv4 + IPv6 when AllowPublicSTUN) independently without coupling
// coordinator IPv6 to public STUN, and returns ErrRouteUnavailable when strict egress refused
// all attempted STUN probes.
func (m *MagicSock) ProbeNATStrict(ctx context.Context, stunAddr1, stunAddr2 string, opts NATProbeOptions) (proto.NATType, []proto.CandidateEndpoint, []string, error) {
	candidates, lanSubnets, hasPublicIPv6 := DiscoverLocalInterfacesDualPort(m.UDPPort(), m.UDP6Port())
	if m.egressHasPublicIPv6 != nil {
		hasPublicIPv6 = m.egressHasPublicIPv6()
	}

	var (
		mapped1, mapped2    netip.AddrPort
		pubMapped           []netip.AddrPort
		mapped6Coord        netip.AddrPort
		mapped6Pub          netip.AddrPort
		wg                  sync.WaitGroup
		strictErrMu         sync.Mutex
		firstStrictErr      error
		anyProbeSucceeded   bool
		recordStrictOutcome = func(err error) {
			strictErrMu.Lock()
			if err == nil {
				anyProbeSucceeded = true
			} else if firstStrictErr == nil && errors.Is(err, bypass.ErrRouteUnavailable) {
				firstStrictErr = err
			}
			strictErrMu.Unlock()
		}
	)

	stunDecision := m.resolveEgressDecision(bypass.EgressSTUN)

	// 1. Coordinator built-in dual-port IPv4 + IPv6 STUN (strictly governed by AllowCoordinatorSTUN,
	//    completely decoupled from AllowPublicSTUN).
	if stunDecision.AllowCoordinatorSTUN {
		if stunAddr1 != "" {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ap, err := m.querySTUNOnce(ctx, stunAddr1)
				if err == nil {
					mapped1 = ap
				}
				recordStrictOutcome(err)
			}()
		}
		if stunAddr2 != "" {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ap, err := m.querySTUNOnce(ctx, stunAddr2)
				if err == nil {
					mapped2 = ap
				}
				recordStrictOutcome(err)
			}()
		}
		if m.udp6Conn != nil && hasPublicIPv6 && stunAddr1 != "" {
			wg.Add(1)
			go func() {
				defer wg.Done()
				pctx, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
				defer cancel()
				ap, err := m.querySTUNOnceWithScope(pctx, "udp6", stunAddr1, false, false)
				if err == nil && ap.Addr().Is6() && !ap.Addr().IsPrivate() {
					mapped6Coord = ap
				}
				recordStrictOutcome(err)
			}()
		}
	}

	// 2. Third-party public IPv4 + IPv6 STUN (strictly governed by AllowPublicSTUN; never
	//    falls back to coordinator stunAddr1 when AllowCoordinatorSTUN is false).
	publicAllowed := opts.EnablePublicSTUN
	if m.hasEgressPolicy() {
		publicAllowed = stunDecision.AllowPublicSTUN
	}
	allowPublic := publicAllowed && !isLoopbackSTUNAddr(stunAddr1) && !isLoopbackSTUNAddr(stunAddr2)
	if allowPublic {
		pubServers := opts.PublicSTUNServers
		if len(pubServers) == 0 {
			pubServers = DefaultPublicSTUNServers
		}
		const maxPublicSTUNProbes = 3
		cleanPub := make([]string, 0, maxPublicSTUNProbes)
		for _, raw := range pubServers {
			if s := strings.TrimSpace(raw); s != "" {
				cleanPub = append(cleanPub, s)
				if len(cleanPub) >= maxPublicSTUNProbes {
					break
				}
			}
		}
		pubMapped = make([]netip.AddrPort, len(cleanPub))
		for i, s := range cleanPub {
			wg.Add(1)
			go func(idx int, srv string) {
				defer wg.Done()
				pctx, cancel := context.WithTimeout(ctx, 1400*time.Millisecond)
				defer cancel()
				ap, err := m.querySTUNOnceWithScope(pctx, "udp4", srv, false, true)
				if err == nil {
					pubMapped[idx] = ap
				}
				recordStrictOutcome(err)
			}(i, s)
		}
		if m.udp6Conn != nil && hasPublicIPv6 && len(cleanPub) > 0 {
			s6 := cleanPub[0]
			wg.Add(1)
			go func() {
				defer wg.Done()
				pctx, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
				defer cancel()
				ap, err := m.querySTUNOnceWithScope(pctx, "udp6", s6, false, true)
				if err == nil && ap.Addr().Is6() && !ap.Addr().IsPrivate() {
					mapped6Pub = ap
				}
				recordStrictOutcome(err)
			}()
		}
	}
	wg.Wait()

	mapped6 := mapped6Coord
	if !mapped6.IsValid() {
		mapped6 = mapped6Pub
	}

	var strictErr error
	if !anyProbeSucceeded && firstStrictErr != nil {
		strictErr = firstStrictErr
	}
	m.setLastSTUNEgressError(strictErr)

	sampleA, sampleB, chosenMapped := selectDualSTUNSamples(mapped1, mapped2, pubMapped)
	natType, stride := ClassifyDualSTUN(sampleA, sampleB, hasPublicIPv6)
	if natType == proto.NATHardSymmetric && mapped1.IsValid() && mapped2.IsValid() {
		if nt2, s2 := ClassifyDualSTUN(mapped1, mapped2, hasPublicIPv6); nt2 == proto.NATSequentialSymmetric && s2 != 0 {
			natType, stride = nt2, s2
			chosenMapped = mapped2
		}
	}

	addUniqueCandidate := func(ep proto.CandidateEndpoint) {
		for _, c := range candidates {
			if c.Addr == ep.Addr {
				return
			}
		}
		candidates = append(candidates, ep)
	}

	if opts.MappedEndpoint.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr: opts.MappedEndpoint.String(),
			Kind: "upnp",
		})
		if opts.MappedIsGlobal {
			if natType == proto.NATUnknown || natType == proto.NATHardSymmetric || natType == proto.NATSequentialSymmetric {
				natType = proto.NATEasyCone
				stride = 0
			}
		}
	}
	if mapped6.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr: mapped6.String(),
			Kind: "stun6",
		})
	}
	if chosenMapped.IsValid() {
		addUniqueCandidate(proto.CandidateEndpoint{
			Addr:   chosenMapped.String(),
			Kind:   "stun4",
			Stride: stride,
		})
	}
	return natType, candidates, lanSubnets, strictErr
}
