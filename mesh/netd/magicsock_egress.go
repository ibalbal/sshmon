package netd

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"time"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

type egressPolicyHolder struct {
	policy bypass.EgressPolicy
}

// udpEgressSnapshot is the single immutable hot-path egress state for MagicSock UDP sockets
// (primary IPv4/IPv6 + Birthday aux sockets). Updated atomically under bypassBindMu so per-packet
// write gates perform a single lock-free atomic pointer load with zero map cloning (HARD-P0-5).
type udpEgressSnapshot struct {
	gen            uint64
	mode           bypass.EgressMode
	allowPublicDNS bool
	qualified4     bool
	qualified6     bool
	boundIf4       int
	boundIf6       int
}

func defaultUDPEgressSnapshot(gen uint64) *udpEgressSnapshot {
	return &udpEgressSnapshot{
		gen:        gen,
		mode:       bypass.EgressDirectOS,
		qualified4: true,
		qualified6: true,
	}
}

func (m *MagicSock) currentUDPEgressSnapshot() *udpEgressSnapshot {
	if s := m.udpEgressState.Load(); s != nil {
		return s
	}
	return defaultUDPEgressSnapshot(0)
}

// SetEgressPolicy binds MagicSock read-only to the single centralized HARD-P0-5
// EgressPolicy (ACC-00-interface.md §4.3) and immediately reconciles socket & relay state.
func (m *MagicSock) SetEgressPolicy(policy bypass.EgressPolicy) {
	if policy == nil {
		m.egressPolicy.Store(nil)
	} else {
		m.egressPolicy.Store(&egressPolicyHolder{policy: policy})
	}
	m.OnEgressPolicyChanged()
}

func (m *MagicSock) hasEgressPolicy() bool {
	h := m.egressPolicy.Load()
	return h != nil && h.policy != nil
}

func (m *MagicSock) resolveEgressDecision(purpose bypass.EgressPurpose) bypass.DialEgressDecision {
	if h := m.egressPolicy.Load(); h != nil && h.policy != nil {
		return h.policy.ResolveDialPolicy(purpose, "")
	}
	// Fail-safe default when constructed standalone without an injected EgressPolicy:
	// DirectOS routing, zero public DNS fallback, zero third-party public STUN.
	return bypass.DialEgressDecision{
		Mode:                   bypass.EgressDirectOS,
		AllowPublicDNSFallback: false,
		AllowPublicSTUN:        false,
		AllowCoordinatorSTUN:   true,
	}
}

func (m *MagicSock) isStrictUDPEgress() bool {
	return m.currentUDPEgressSnapshot().mode == bypass.EgressBypassStrict
}

// BypassTUNEnabled reports whether the active UDP egress policy enables TUN bypass
// (best-effort or strict), read directly from the single immutable udpEgressSnapshot.
func (m *MagicSock) BypassTUNEnabled() bool {
	return m.currentUDPEgressSnapshot().mode != bypass.EgressDirectOS
}

func (m *MagicSock) supportsPhysicalBind() bool {
	if m.egressSupportsBind != nil {
		return m.egressSupportsBind()
	}
	return bypass.SupportsPhysicalInterfaceBind()
}

func (m *MagicSock) routingSnapshotForEgress() bypass.RoutingSnapshot {
	if m.egressRoutingSnapFn != nil {
		return m.egressRoutingSnapFn()
	}
	return bypass.CurrentRoutingSnapshot()
}

func (m *MagicSock) strictUDPCheck(snap bypass.RoutingSnapshot, v6 bool) (int, bool, error) {
	if m.egressStrictCheckFn != nil {
		return m.egressStrictCheckFn(snap, v6)
	}
	return bypass.StrictMeshUDPBindCheckLive(snap, v6)
}

func (m *MagicSock) resolveStrictTargetInterface(targetIP netip.Addr, purpose bypass.EgressPurpose) (int, bool, error) {
	if m.egressStrictTargetFn != nil {
		return m.egressStrictTargetFn(targetIP, purpose)
	}
	return bypass.ResolveStrictPhysicalInterfaceLive(targetIP, purpose)
}

func (m *MagicSock) bindUDPStrict(conn *net.UDPConn, isV6 bool, ifIdx int) error {
	if m.egressBindStrictFn != nil {
		return m.egressBindStrictFn(conn, isV6, ifIdx)
	}
	return bypass.SetUDPConnBoundInterfaceStrict(conn, isV6, ifIdx)
}

func (m *MagicSock) resolveUDPAddrWithPolicy(ctx context.Context, network, hostPort string, purpose bypass.EgressPurpose, decision bypass.DialEgressDecision) (*net.UDPAddr, error) {
	if m.egressResolveUDPFn != nil {
		return m.egressResolveUDPFn(ctx, network, hostPort, purpose, decision)
	}
	return bypass.ResolveUDPAddrWithDecision(ctx, network, hostPort, purpose, decision)
}

func (m *MagicSock) clearRelayEgressErrLocked() {
	m.lastRelayEgressErr = nil
	m.lastRelayEgressErrGen = 0
}

// ProbeNATWithOptions runs concurrent server STUN + optional secondary-IP public STUN + IPv6 STUN + router UPnP/NAT-PMP endpoint injection.
func (m *MagicSock) ProbeNATWithOptions(ctx context.Context, stunAddr1, stunAddr2 string, opts NATProbeOptions) (proto.NATType, []proto.CandidateEndpoint, []string) {
	natType, candidates, lanSubnets, _ := m.ProbeNATStrict(ctx, stunAddr1, stunAddr2, opts)
	return natType, candidates, lanSubnets
}

var fakeIPv4Prefix = netip.MustParsePrefix("198.18.0.0/15")

func isFakeUDPTarget(dst *net.UDPAddr) bool {
	if dst == nil || len(dst.IP) == 0 {
		return false
	}
	ip, ok := netip.AddrFromSlice(dst.IP)
	if !ok {
		return false
	}
	u := ip.Unmap()
	return u.Is4() && fakeIPv4Prefix.Contains(u)
}

// checkPrimaryUDPWrite enforces fail-closed EgressBypassStrict and unbind-failure barriers
// immediately before any primary UDP send (peer direct, UDP relay, or STUN).
// Runs in O(1) via a single atomic pointer load with zero locks and zero map cloning.
func (m *MagicSock) checkPrimaryUDPWrite(dst *net.UDPAddr, isV6 bool, purpose bypass.EgressPurpose) error {
	return m.checkPrimaryUDPWriteForGen(dst, isV6, purpose, 0)
}

func (m *MagicSock) checkPrimaryUDPWriteForGen(dst *net.UDPAddr, isV6 bool, purpose bypass.EgressPurpose, wantGen uint64) error {
	if dst == nil || len(dst.IP) == 0 {
		return nil
	}
	snap := m.currentUDPEgressSnapshot()
	if wantGen != 0 && snap.gen != wantGen {
		return bypass.RouteUnavailable(purpose, "UDP destination belongs to superseded egress policy generation", nil)
	}
	// Never allow loopback traffic to bypass an unbind-failure dirty socket.
	if isV6 && !snap.qualified6 && snap.boundIf6 > 0 {
		return bypass.RouteUnavailable(purpose, "IPv6 UDP socket unbind failed; refusing stale physical bind", nil)
	}
	if !isV6 && !snap.qualified4 && snap.boundIf4 > 0 {
		return bypass.RouteUnavailable(purpose, "IPv4 UDP socket unbind failed; refusing stale physical bind", nil)
	}
	if dst.IP.IsLoopback() {
		return nil
	}
	if snap.mode == bypass.EgressBypassStrict && isFakeUDPTarget(dst) {
		return bypass.RouteUnavailable(purpose, "fake-IP UDP target rejected in strict egress mode", nil)
	}
	if isV6 && !snap.qualified6 {
		if snap.mode == bypass.EgressBypassStrict {
			return bypass.RouteUnavailable(purpose, "strict IPv6 UDP physical bypass unavailable", nil)
		}
		return bypass.RouteUnavailable(purpose, "IPv6 UDP socket unbind failed; refusing stale physical bind", nil)
	}
	if !isV6 && !snap.qualified4 {
		if snap.mode == bypass.EgressBypassStrict {
			return bypass.RouteUnavailable(purpose, "strict IPv4 UDP physical bypass unavailable", nil)
		}
		return bypass.RouteUnavailable(purpose, "IPv4 UDP socket unbind failed; refusing stale physical bind", nil)
	}
	return nil
}

// checkAuxUDPWrite enforces unified egress generation and strict physical-bind qualification
// for Birthday auxiliary sockets so stale DirectOS/prior-generation aux sockets can never
// send after a policy transition.
func (m *MagicSock) checkAuxUDPWrite(aux *auxSocket, dst *net.UDPAddr, purpose bypass.EgressPurpose) error {
	if aux == nil {
		return bypass.RouteUnavailable(purpose, "invalid aux udp socket", nil)
	}
	if dst == nil || len(dst.IP) == 0 || dst.IP.IsLoopback() {
		return nil
	}
	snap := m.currentUDPEgressSnapshot()
	if aux.egressGen != snap.gen {
		return bypass.RouteUnavailable(purpose, "aux socket belongs to superseded egress policy generation", nil)
	}
	if snap.mode == bypass.EgressBypassStrict {
		if isFakeUDPTarget(dst) {
			return bypass.RouteUnavailable(purpose, "fake-IP UDP target rejected in strict egress mode", nil)
		}
		if !aux.strictBound {
			return bypass.RouteUnavailable(purpose, "aux socket not strictly bound to physical interface", nil)
		}
	}
	return nil
}

// bindAuxSocketForEgress binds a freshly opened Birthday aux socket under bypassBindMu and
// returns its policy generation and strict qualification status. Under EgressBypassStrict,
// targetIP is resolved via the strict physical-interface resolver (never best-effort bypass.InterfaceFor).
func (m *MagicSock) bindAuxSocketForEgress(c *net.UDPConn, target *net.UDPAddr) (egressGen uint64, strictBound bool, err error) {
	m.bypassBindMu.Lock()
	defer m.bypassBindMu.Unlock()

	snap := m.currentUDPEgressSnapshot()
	if target == nil {
		return snap.gen, false, nil
	}
	tip, ok := netip.AddrFromSlice(target.IP)
	if !ok || tip.Unmap().IsLoopback() {
		return snap.gen, false, nil
	}
	u := tip.Unmap()

	switch snap.mode {
	case bypass.EgressBypassStrict:
		if !m.supportsPhysicalBind() {
			return 0, false, bypass.RouteUnavailable(bypass.EgressMeshPeer, "strict aux UDP physical bypass unavailable on this platform", nil)
		}
		if isFakeUDPTarget(target) {
			return 0, false, bypass.RouteUnavailable(bypass.EgressMeshPeer, "fake-IP UDP target rejected in strict egress mode", nil)
		}
		ifIdx, needBind, rerr := m.resolveStrictTargetInterface(u, bypass.EgressMeshPeer)
		if rerr != nil {
			return 0, false, rerr
		}
		if needBind {
			if berr := m.bindUDPStrict(c, false, ifIdx); berr != nil {
				return 0, false, berr
			}
		}
		return snap.gen, true, nil
	case bypass.EgressBypassBestEffort:
		if ifIdx := bypass.InterfaceFor(u); ifIdx > 0 {
			bypass.SetUDPConnBoundInterface(c, false, ifIdx)
		}
		return snap.gen, false, nil
	default:
		return snap.gen, false, nil
	}
}

// evictStaleAuxSockets closes and detaches every Birthday aux socket whose egressGen does
// not match activeGen. Called outside bypassBindMu so lock order stays flat and deadlock-free.
func (m *MagicSock) evictStaleAuxSockets(activeGen uint64) {
	seen := make(map[*auxSocket]struct{})
	var stale []*auxSocket
	addStale := func(a *auxSocket) {
		if a == nil || a.egressGen == activeGen {
			return
		}
		if _, exists := seen[a]; exists {
			return
		}
		seen[a] = struct{}{}
		stale = append(stale, a)
	}

	m.peerMu.Lock()
	for _, ps := range m.peers {
		if ps.pinnedAux != nil && ps.pinnedAux.egressGen != activeGen {
			addStale(ps.pinnedAux)
			ps.pinnedAux = nil
		}
	}
	for aux := range m.liveAuxConns {
		if aux != nil && aux.egressGen != activeGen {
			addStale(aux)
			delete(m.liveAuxConns, aux)
		}
	}
	m.peerMu.Unlock()

	m.auxByIDMu.RLock()
	for _, aux := range m.auxByID {
		addStale(aux)
	}
	m.auxByIDMu.RUnlock()

	for _, aux := range stale {
		aux.forceClose()
	}
}

func (m *MagicSock) checkSTUNAuthorization(isPublic bool, initDecision bypass.DialEgressDecision) error {
	cur := m.resolveEgressDecision(bypass.EgressSTUN)
	if isPublic {
		if m.hasEgressPolicy() && !cur.AllowPublicSTUN {
			return bypass.RouteUnavailable(bypass.EgressSTUN, "public STUN disabled by egress policy", nil)
		}
	} else if !cur.AllowCoordinatorSTUN {
		return bypass.RouteUnavailable(bypass.EgressSTUN, "coordinator STUN disabled by egress policy", nil)
	}
	if cur.Mode != initDecision.Mode || cur.AllowPublicDNSFallback != initDecision.AllowPublicDNSFallback {
		return bypass.RouteUnavailable(bypass.EgressSTUN, "STUN egress policy changed during probe", nil)
	}
	return nil
}

func (m *MagicSock) querySTUNOnceWithScope(ctx context.Context, network, serverAddr string, trackBypassProbe, isPublic bool) (netip.AddrPort, error) {
	wantGen := m.currentUDPEgressSnapshot().gen
	initDecision := m.resolveEgressDecision(bypass.EgressSTUN)
	if err := m.checkSTUNAuthorization(isPublic, initDecision); err != nil {
		return netip.AddrPort{}, err
	}
	ua, err := m.resolveUDPAddrWithPolicy(ctx, network, serverAddr, bypass.EgressSTUN, initDecision)
	if err != nil {
		return netip.AddrPort{}, err
	}
	if err := m.checkPrimaryUDPWriteForGen(ua, network == "udp6", bypass.EgressSTUN, wantGen); err != nil {
		return netip.AddrPort{}, err
	}
	var txID [12]byte
	if _, err := rand.Read(txID[:]); err != nil {
		return netip.AddrPort{}, err
	}
	ch := make(chan netip.AddrPort, 1)
	m.stunMu.Lock()
	m.pendingSTUN[txID] = ch
	m.stunMu.Unlock()
	defer func() {
		m.stunMu.Lock()
		delete(m.pendingSTUN, txID)
		m.stunMu.Unlock()
	}()

	req := BuildSTUNBindingRequest(txID)
	for attempt := 0; attempt < 2; attempt++ {
		if network == "udp6" && m.udp6Conn == nil {
			return netip.AddrPort{}, errors.New("ipv6 udp socket unavailable")
		}
		if err := m.checkSTUNAuthorization(isPublic, initDecision); err != nil {
			return netip.AddrPort{}, err
		}
		if _, err := m.writePrimaryUDPTrackedForGen(req, ua, trackBypassProbe, bypass.EgressSTUN, wantGen); err != nil {
			return netip.AddrPort{}, err
		}
		timer := time.NewTimer(450 * time.Millisecond)
		select {
		case mapped := <-ch:
			timer.Stop()
			return mapped, nil
		case <-ctx.Done():
			timer.Stop()
			return netip.AddrPort{}, ctx.Err()
		case <-timer.C:
		}
	}
	return netip.AddrPort{}, errors.New("stun query timed out")
}

func (m *MagicSock) querySTUNOnceNetwork(ctx context.Context, network, serverAddr string, trackBypassProbe bool) (netip.AddrPort, error) {
	return m.querySTUNOnceWithScope(ctx, network, serverAddr, trackBypassProbe, false)
}

func (m *MagicSock) querySTUNOnce(ctx context.Context, serverAddr string) (netip.AddrPort, error) {
	return m.querySTUNOnceWithScope(ctx, "udp4", serverAddr, true, false)
}

func (m *MagicSock) writeRelayPacketEgress(destNodeID string, payload []byte) error {
	if len(destNodeID) == 0 || len(destNodeID) > relayHeaderSize {
		return fmt.Errorf("invalid relay destination nodeId length %d", len(destNodeID))
	}
	select {
	case <-m.closedCh:
		return net.ErrClosed
	default:
	}
	sent, udpErr := m.writeUDPRelayPacket(destNodeID, payload)
	if sent {
		return nil
	}
	if !m.relayConfigured.Load() {
		if errors.Is(udpErr, bypass.ErrRouteUnavailable) {
			return udpErr
		}
		return errors.New("relay is not configured")
	}

	// Under EgressBypassStrict, immediately reject unsupported physical bind, forbidden
	// Fake-IP relay URLs, or a strict refusal recorded for this generation, while allowing
	// a valid cold-start WSS dial to proceed (writeRelayLoop enforces sess.egressGen == curGen
	// before sending and finishRelayDialError drains relayTxCh on any strict dial refusal).
	if m.resolveEgressDecision(bypass.EgressRelayWSS).Mode == bypass.EgressBypassStrict {
		curGen := m.currentUDPEgressSnapshot().gen
		m.relayMu.Lock()
		verifiedWSS := m.relaySession != nil && m.relaySession.egressGen == curGen
		lastErr, lastErrGen := m.lastRelayEgressErr, m.lastRelayEgressErrGen
		relayURL := m.relayURL
		m.relayMu.Unlock()
		if !verifiedWSS {
			if !m.supportsPhysicalBind() {
				return bypass.RouteUnavailable(bypass.EgressRelayWSS, "strict WSS relay physical bypass unavailable on this platform", nil)
			}
			if isStrictRelayURLForbidden(relayURL) {
				return bypass.RouteUnavailable(bypass.EgressRelayWSS, "fake-IP WSS relay target rejected in strict egress mode", nil)
			}
			if lastErrGen == curGen && errors.Is(lastErr, bypass.ErrRouteUnavailable) {
				// Backoff-gated re-dial allows lazy WSS to self-heal once physical
				// routing recovers or dial cooldown expires, while staying fail-closed
				// until a verified current-generation WSS session connects.
				m.triggerAsyncRelayDial(false)
				return lastErr
			}
		}
	}

	frame := make([]byte, relayHeaderSize+len(payload))
	copy(frame[:relayHeaderSize], destNodeID)
	copy(frame[relayHeaderSize:], payload)
	m.enqueueRelayFrame(frame)
	if !m.relayConnected.Load() {
		m.triggerAsyncRelayDial(false)
	}
	return nil
}
