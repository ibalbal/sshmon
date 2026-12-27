package netd

import (
	"log"
	"net"
	"sync/atomic"

	"sshmon/mesh/conn/bypass"
)

// unbindUDPSocketLocked clears any existing physical interface bind (boundAtom > 0)
// regardless of current supportsBind/darwinBindRejected status. Before calling
// setsockopt(..., 0), it publishes a fenced udpEgressSnapshot with qualified4/6=false
// so concurrent writers cannot transmit on the unbound socket before reconciliation finishes.
// If unbinding fails, it retains the actual bound interface index and returns qualified=false.
func (m *MagicSock) unbindUDPSocketLocked(conn *net.UDPConn, isV6 bool, boundAtom *atomic.Int64) (boundIf int, qualified bool, changed bool) {
	if conn == nil {
		return 0, true, false
	}
	cur := boundAtom.Load()
	if cur <= 0 {
		if cur < 0 {
			boundAtom.Store(0)
		}
		return 0, true, false
	}
	fenced := *m.currentUDPEgressSnapshot()
	if isV6 {
		fenced.qualified6 = false
		fenced.boundIf6 = int(cur)
	} else {
		fenced.qualified4 = false
		fenced.boundIf4 = int(cur)
	}
	m.udpEgressState.Store(&fenced)
	if err := m.bindUDPStrict(conn, isV6, 0); err != nil {
		log.Printf("netd: magicsock UDP unbind(v6=%t, prevIf=%d) failed; fencing socket: %v", isV6, cur, err)
		return int(cur), false, false
	}
	boundAtom.Store(0)
	return 0, true, true
}

func (m *MagicSock) refreshBypassTUNBindingImpl(policyChanged bool) (genChanged bool, activeGen uint64) {
	decision := m.resolveEgressDecision(bypass.EgressMeshPeer)
	mode := decision.Mode
	if !mode.Valid() {
		mode = bypass.EgressDirectOS
	}
	enabled := mode != bypass.EgressDirectOS
	if !enabled {
		m.bypassGuard4.Reset()
		m.bypassGuard6.Reset()
	}

	var routeSnap bypass.RoutingSnapshot
	var sig4, sig6 string
	supportsBind := m.supportsPhysicalBind()
	if enabled && supportsBind {
		routeSnap = m.routingSnapshotForEgress()
		sig4 = bypass.RoutingFamilySignature(routeSnap, false)
		sig6 = bypass.RoutingFamilySignature(routeSnap, true)
	}

	changed := false
	m.bypassBindMu.Lock()
	// Re-read decision under bypassBindMu so concurrent policy updates serialize cleanly.
	decision = m.resolveEgressDecision(bypass.EgressMeshPeer)
	mode = decision.Mode
	if !mode.Valid() {
		mode = bypass.EgressDirectOS
	}
	prevSnap := m.currentUDPEgressSnapshot()
	nextGen := prevSnap.gen
	if nextGen == 0 || policyChanged || prevSnap.mode != mode || prevSnap.allowPublicDNS != decision.AllowPublicDNSFallback {
		nextGen = m.udpEgressGenSeq.Add(1)
		genChanged = true
	}

	// Barrier before mutating sockets when entering Strict: immediately fence concurrent writes
	// as unqualified so zero packets escape unbound during setsockopt transitions.
	if mode == bypass.EgressBypassStrict && (prevSnap.mode != bypass.EgressBypassStrict || genChanged) {
		m.udpEgressState.Store(&udpEgressSnapshot{
			gen:            nextGen,
			mode:           bypass.EgressBypassStrict,
			allowPublicDNS: decision.AllowPublicDNSFallback,
			qualified4:     false,
			qualified6:     false,
			boundIf4:       prevSnap.boundIf4,
			boundIf6:       prevSnap.boundIf6,
		})
	}

	var nextSnap *udpEgressSnapshot
	switch mode {
	case bypass.EgressDirectOS:
		nextSnap, changed = m.reconcileDirectOSLocked(nextGen, decision.AllowPublicDNSFallback, supportsBind)
	case bypass.EgressBypassStrict:
		nextSnap, changed = m.reconcileStrictLocked(nextGen, decision.AllowPublicDNSFallback, supportsBind, routeSnap, sig4, sig6)
	default:
		nextSnap, changed = m.reconcileBestEffortLocked(nextGen, prevSnap, decision.AllowPublicDNSFallback, supportsBind, routeSnap, sig4, sig6)
	}
	m.udpEgressState.Store(nextSnap)
	activeGen = nextSnap.gen
	m.bypassBindMu.Unlock()

	if genChanged {
		m.evictStaleAuxSockets(activeGen)
	}
	if changed {
		m.notifyStatusChange()
	}
	return genChanged, activeGen
}

func (m *MagicSock) reconcileDirectOSLocked(gen uint64, allowPublicDNS, _ bool) (*udpEgressSnapshot, bool) {
	changed := false
	bound4, qual4 := 0, true
	if !m.udpConnDualStack {
		var c4 bool
		bound4, qual4, c4 = m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
		changed = c4
	}
	bound6, qual6 := 0, true
	if m.udp6Conn != nil {
		var c6 bool
		bound6, qual6, c6 = m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
		changed = changed || c6
	}
	m.bypassGuard4.OnBindStateChanged(bound4 > 0)
	m.bypassGuard6.OnBindStateChanged(bound6 > 0)
	return &udpEgressSnapshot{
		gen:            gen,
		mode:           bypass.EgressDirectOS,
		allowPublicDNS: allowPublicDNS,
		qualified4:     qual4,
		qualified6:     qual6,
		boundIf4:       bound4,
		boundIf6:       bound6,
	}, changed
}

func (m *MagicSock) reconcileStrictLocked(gen uint64, allowPublicDNS, supportsBind bool, snap bypass.RoutingSnapshot, sig4, sig6 string) (*udpEgressSnapshot, bool) {
	if !supportsBind {
		changed := false
		bound4 := 0
		if !m.udpConnDualStack {
			var c4 bool
			bound4, _, c4 = m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
			changed = c4
		}
		bound6 := 0
		if m.udp6Conn != nil {
			var c6 bool
			bound6, _, c6 = m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
			changed = changed || c6
		}
		m.bypassGuard4.OnBindStateChanged(bound4 > 0)
		m.bypassGuard6.OnBindStateChanged(bound6 > 0)
		return &udpEgressSnapshot{
			gen:            gen,
			mode:           bypass.EgressBypassStrict,
			allowPublicDNS: allowPublicDNS,
			qualified4:     false,
			qualified6:     false,
			boundIf4:       bound4,
			boundIf6:       bound6,
		}, changed
	}

	changed := false
	qual4, bound4 := false, max(0, int(m.boundIfIdx4.Load()))
	if !m.udpConnDualStack {
		if !m.bypassGuard4.IsSuppressed() {
			m.bypassGuard4.SetActiveRouteSignature(sig4)
			if ifIdx4, needBind4, err4 := m.strictUDPCheck(snap, false); err4 == nil {
				if needBind4 {
					if err := m.bindUDPStrict(m.udpConn, false, ifIdx4); err == nil {
						prev := m.boundIfIdx4.Swap(int64(ifIdx4))
						changed = max(prev, 0) != int64(ifIdx4)
						bound4, qual4 = ifIdx4, true
					}
				} else {
					var c4 bool
					bound4, qual4, c4 = m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
					changed = c4
				}
			}
		}
		if !qual4 && m.boundIfIdx4.Load() > 0 {
			var c4 bool
			bound4, _, c4 = m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
			changed = changed || c4
		}
	}
	m.bypassGuard4.OnBindStateChanged(qual4 && bound4 > 0)

	qual6, bound6 := false, max(0, int(m.boundIfIdx6.Load()))
	if m.udp6Conn != nil {
		if !m.bypassGuard6.IsSuppressed() {
			m.bypassGuard6.SetActiveRouteSignature(sig6)
			if ifIdx6, needBind6, err6 := m.strictUDPCheck(snap, true); err6 == nil {
				if needBind6 {
					if err := m.bindUDPStrict(m.udp6Conn, true, ifIdx6); err == nil {
						prev := m.boundIfIdx6.Swap(int64(ifIdx6))
						changed = changed || max(prev, 0) != int64(ifIdx6)
						bound6, qual6 = ifIdx6, true
					}
				} else {
					var c6 bool
					bound6, qual6, c6 = m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
					changed = changed || c6
				}
			}
		}
		if !qual6 && m.boundIfIdx6.Load() > 0 {
			var c6 bool
			bound6, _, c6 = m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
			changed = changed || c6
		}
	}
	m.bypassGuard6.OnBindStateChanged(qual6 && bound6 > 0)

	return &udpEgressSnapshot{
		gen:            gen,
		mode:           bypass.EgressBypassStrict,
		allowPublicDNS: allowPublicDNS,
		qualified4:     qual4,
		qualified6:     qual6,
		boundIf4:       bound4,
		boundIf6:       bound6,
	}, changed
}

// reconcileBestEffortFamilyLocked updates one UDP family under BestEffort bypass.
// If prevQualified was false while boundAtom > 0 (e.g. a prior unbind failed), a failed
// rebind to targetIfIdx MUST keep qualified=false rather than re-opening the dirty bind.
func (m *MagicSock) reconcileBestEffortFamilyLocked(conn *net.UDPConn, isV6 bool, boundAtom *atomic.Int64, prevQualified bool, targetIfIdx int) (bound int, qualified bool, changed bool) {
	bound = max(0, int(boundAtom.Load()))
	prevStale := bound > 0 && !prevQualified
	qualified = !prevStale
	if conn == nil {
		return bound, qualified, false
	}
	if targetIfIdx == 0 {
		return m.unbindUDPSocketLocked(conn, isV6, boundAtom)
	}
	if boundAtom.Load() != int64(targetIfIdx) || prevStale {
		if err := m.bindUDPStrict(conn, isV6, targetIfIdx); err == nil {
			prev := boundAtom.Swap(int64(targetIfIdx))
			return targetIfIdx, true, max(prev, 0) != int64(targetIfIdx)
		} else {
			log.Printf("netd: magicsock best-effort UDP(v6=%t) bind(if=%d) failed: %v", isV6, targetIfIdx, err)
		}
	}
	return bound, qualified, false
}

func (m *MagicSock) reconcileBestEffortLocked(gen uint64, prevSnap *udpEgressSnapshot, allowPublicDNS, supportsBind bool, snap bypass.RoutingSnapshot, sig4, sig6 string) (*udpEgressSnapshot, bool) {
	if !supportsBind {
		// Even when new binds are unsupported, any previously bound socket MUST still be
		// unbound (and fenced on failure) rather than silently remaining bound.
		changed := false
		bound4, qual4 := 0, true
		if !m.udpConnDualStack {
			var c4 bool
			bound4, qual4, c4 = m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
			changed = c4
		}
		bound6, qual6 := 0, true
		if m.udp6Conn != nil {
			var c6 bool
			bound6, qual6, c6 = m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
			changed = changed || c6
		}
		m.bypassGuard4.OnBindStateChanged(bound4 > 0)
		m.bypassGuard6.OnBindStateChanged(bound6 > 0)
		return &udpEgressSnapshot{
			gen:            gen,
			mode:           bypass.EgressBypassBestEffort,
			allowPublicDNS: allowPublicDNS,
			qualified4:     qual4,
			qualified6:     qual6,
			boundIf4:       bound4,
			boundIf6:       bound6,
		}, changed
	}

	ifIdx4, ifIdx6 := 0, 0
	if !m.bypassGuard4.IsSuppressed() {
		if sig4 != "" {
			m.bypassGuard4.SetActiveRouteSignature(sig4)
		}
		if m.udpConnDualStack {
			m.dualStackSkipLog.Do(func() {
				log.Printf("netd: magicsock using dual-stack fallback UDP socket; skipping IPv4 interface bind")
			})
		} else {
			ifIdx4 = bypass.MeshUDPBindInterfaceWithSnapshot(snap, false)
		}
	}
	if m.udp6Conn != nil && !m.bypassGuard6.IsSuppressed() {
		if sig6 != "" {
			m.bypassGuard6.SetActiveRouteSignature(sig6)
		}
		ifIdx6 = bypass.MeshUDPBindInterfaceWithSnapshot(snap, true)
	}

	prevQual4 := prevSnap == nil || prevSnap.qualified4
	prevQual6 := prevSnap == nil || prevSnap.qualified6
	changed := false
	bound4, qual4 := 0, true
	if !m.udpConnDualStack {
		var c4 bool
		bound4, qual4, c4 = m.reconcileBestEffortFamilyLocked(m.udpConn, false, &m.boundIfIdx4, prevQual4, ifIdx4)
		changed = c4
	}
	bound6, qual6 := 0, true
	if m.udp6Conn != nil {
		var c6 bool
		bound6, qual6, c6 = m.reconcileBestEffortFamilyLocked(m.udp6Conn, true, &m.boundIfIdx6, prevQual6, ifIdx6)
		changed = changed || c6
	}
	m.bypassGuard4.OnBindStateChanged(bound4 > 0)
	m.bypassGuard6.OnBindStateChanged(bound6 > 0)
	return &udpEgressSnapshot{
		gen:            gen,
		mode:           bypass.EgressBypassBestEffort,
		allowPublicDNS: allowPublicDNS,
		qualified4:     qual4,
		qualified6:     qual6,
		boundIf4:       bound4,
		boundIf6:       bound6,
	}, changed
}

func (m *MagicSock) tripBypassGuardImpl(isV6 bool, reason string) {
	m.bypassBindMu.Lock()
	cur := m.currentUDPEgressSnapshot()
	if cur.mode == bypass.EgressBypassStrict {
		// Fail closed AND unbind the dead physical interface so the socket is never left
		// pinned to a broken NIC while keeping qualified=false so all non-loopback writes
		// (and loopback writes if unbind failed) return ErrRouteUnavailable.
		next := *cur
		if isV6 {
			log.Printf("netd: magicsock IPv6 strict TUN bypass tripped (%s); unbinding and failing closed", reason)
			bound6, _, _ := m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
			next.boundIf6 = bound6
			next.qualified6 = false
		} else {
			log.Printf("netd: magicsock IPv4 strict TUN bypass tripped (%s); unbinding and failing closed", reason)
			if !m.udpConnDualStack {
				bound4, _, _ := m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
				next.boundIf4 = bound4
			}
			next.qualified4 = false
		}
		m.udpEgressState.Store(&next)
		m.bypassBindMu.Unlock()
		m.notifyStatusChange()
		return
	}

	changed := false
	next := *cur
	if isV6 {
		log.Printf("netd: magicsock IPv6 TUN bypass auto-disabled for %v (%s); falling back to normal OS routing", bypass.SuppressDuration, reason)
		bound6, qual6, c6 := m.unbindUDPSocketLocked(m.udp6Conn, true, &m.boundIfIdx6)
		next.boundIf6, next.qualified6, changed = bound6, qual6, c6
	} else {
		log.Printf("netd: magicsock IPv4 TUN bypass auto-disabled for %v (%s); falling back to normal OS routing", bypass.SuppressDuration, reason)
		if !m.udpConnDualStack {
			bound4, qual4, c4 := m.unbindUDPSocketLocked(m.udpConn, false, &m.boundIfIdx4)
			next.boundIf4, next.qualified4, changed = bound4, qual4, c4
		}
	}
	m.udpEgressState.Store(&next)
	m.bypassBindMu.Unlock()
	if changed {
		m.notifyStatusChange()
	}
	go m.sendUDPRelayRegister()
}
