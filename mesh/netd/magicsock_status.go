package netd

import (
	"net"
	"sync/atomic"
	"time"
)

func (m *MagicSock) notifyStatusChange() {
	if m.statusChanged == nil {
		return
	}
	select {
	case <-m.closedCh:
	default:
		m.statusChanged()
	}
}

// armDirectStatusExpiry is called under peerMu. Route observations can change
// when a verified path expires even if no packet arrives to update it.
func (m *MagicSock) armDirectStatusExpiry(p *peerDirectState) {
	if m.statusChanged == nil {
		return
	}
	if p.statusExpiry != nil {
		p.statusExpiry.Stop()
	}
	select {
	case <-m.closedCh:
		return
	default:
	}
	expires := p.lastPong.Add(directPathFreshDuration + time.Nanosecond)
	var timer *time.Timer
	timer = time.AfterFunc(time.Until(expires), func() {
		m.peerMu.Lock()
		expired := p.statusExpiry == timer
		if expired {
			p.statusExpiry = nil
		}
		m.peerMu.Unlock()
		if expired {
			m.notifyStatusChange()
		}
	})
	p.statusExpiry = timer
}

func directRTTMillis(rttNano int64) int64 {
	if rttNano <= 0 {
		return 0
	}
	return max(1, time.Duration(rttNano).Milliseconds())
}

// VerifiedUDPPath returns a peer's best verified direct UDP path along with RTT, freshness timestamp, and aux usage.
func (m *MagicSock) VerifiedUDPPath(peerID string, maxAge time.Duration) (addr *net.UDPAddr, rtt time.Duration, lastPong time.Time, usesAux bool, ok bool) {
	if m.relayOnly {
		return nil, 0, time.Time{}, false, false
	}
	if maxAge <= 0 {
		maxAge = directPathFreshDuration
	}
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	ps, exists := m.peers[peerID]
	if !exists || ps.bestAddr == nil || ps.lastPong.IsZero() {
		return nil, 0, time.Time{}, false, false
	}
	if time.Since(ps.lastPong) > maxAge {
		return nil, 0, time.Time{}, false, false
	}
	return ps.bestAddr, time.Duration(ps.rttNano), ps.lastPong, ps.pinnedAux != nil, true
}

// LastDirectRTT preserves the most recent measured RTT after a path expires or is invalidated.
func (m *MagicSock) LastDirectRTT(peerID string) (addr *net.UDPAddr, rtt time.Duration, at time.Time) {
	m.peerMu.Lock()
	defer m.peerMu.Unlock()
	if ps := m.peers[peerID]; ps != nil && !ps.lastRTTAt.IsZero() {
		return ps.lastRTTAddr, time.Duration(ps.rttNano), ps.lastRTTAt
	}
	return nil, 0, time.Time{}
}

// InvalidatePeerDirect clears a peer's cached direct UDP address when a direct QUIC dial fails.
func (m *MagicSock) InvalidatePeerDirect(peerID string) {
	m.invalidatePeerDirect(peerID, false)
}

// ForgetPeerDirect also discards the measured RTT when a peer leaves the directory.
func (m *MagicSock) ForgetPeerDirect(peerID string) {
	m.invalidatePeerDirect(peerID, true)
}

func (m *MagicSock) invalidatePeerDirect(peerID string, forgetSample bool) {
	var releasedAux *auxSocket
	var statusChanged bool
	m.peerMu.Lock()
	if ps, ok := m.peers[peerID]; ok {
		statusChanged = ps.bestAddr != nil && !ps.lastPong.IsZero() && time.Since(ps.lastPong) <= directPathFreshDuration
		if ps.statusExpiry != nil {
			// A pending timer owns the expiry notification until we cancel it.
			statusChanged = true
			ps.statusExpiry.Stop()
			ps.statusExpiry = nil
		}
		if ps.pinnedAux != nil {
			releasedAux = ps.pinnedAux
			ps.pinnedAux = nil
		}
		ps.bestAddr = nil
		ps.lastPong = time.Time{}
		if forgetSample {
			ps.rttNano = 0
			ps.lastRTTAddr = nil
			ps.lastRTTAt = time.Time{}
		}
	}
	m.peerMu.Unlock()
	if releasedAux != nil {
		releasedAux.release()
	}
	if statusChanged {
		m.notifyStatusChange()
	}
}

// IsUDPRelayActive reports whether a configured relay acknowledged recently.
func (m *MagicSock) IsUDPRelayActive() bool {
	return m.relayStatusDeadline().After(time.Now())
}

func (m *MagicSock) relayStatusDeadline() time.Time {
	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()
	var latest int64
	for _, relay := range m.udpRelayRegions {
		if relay.hasToken && relay.udpAddr != nil {
			latest = max(latest, atomic.LoadInt64(&relay.lastPongNs))
		}
	}
	if m.udpRelayAddr != nil && m.udpRelayHasToken {
		latest = max(latest, m.lastUDPRelayPongNs.Load())
	}
	return time.Unix(0, latest).Add(udpRelayFreshWindow + time.Nanosecond)
}

func (m *MagicSock) signalRelayStatus() {
	select {
	case m.relayStatusWake <- struct{}{}:
	default:
	}
}

// setHomeRelayLocked records relay selection changes under udpRelayMu.
func (m *MagicSock) setHomeRelayLocked(regionID string) {
	if m.homeRelayID == regionID {
		return
	}
	m.homeRelayID = regionID
	if m.onHomeRelayChanged != nil || m.statusChanged != nil {
		select {
		case m.homeRelayWake <- struct{}{}:
		default:
		}
	}
}

func (m *MagicSock) homeRelaySelection() (string, time.Duration, func(string, time.Duration)) {
	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()
	var rtt time.Duration
	for _, relay := range m.udpRelayRegions {
		if relay.id == m.homeRelayID && udpAddrEqual(relay.udpAddr, m.udpRelayAddr) {
			rtt = time.Duration(relay.rttNs)
			break
		}
	}
	return m.homeRelayID, rtt, m.onHomeRelayChanged
}

// watchRelayStatus observes both actual relay traffic/configuration and its
// existing freshness deadline. There is no timer while the relay is inactive.
func (m *MagicSock) watchRelayStatus() {
	var previousHome string
	var previousActive bool
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	var expiry <-chan time.Time
	for {
		select {
		case <-m.closedCh:
			return
		case <-m.homeRelayWake:
			home, rtt, homeChanged := m.homeRelaySelection()
			if home != previousHome {
				previousHome = home
				if homeChanged != nil {
					homeChanged(home, rtt)
				} else {
					m.notifyStatusChange()
				}
			}
			continue
		case <-m.relayStatusWake:
		case <-expiry:
		}
		d := time.Until(m.relayStatusDeadline())
		active := d > 0
		if timer != nil {
			timer.Stop()
			expiry = nil
		}
		if active {
			if timer == nil {
				timer = time.NewTimer(d)
			} else {
				timer.Reset(d)
			}
			expiry = timer.C
		}
		if previousActive != active {
			previousActive = active
			m.notifyStatusChange()
		}
	}
}

// SetHomeRelayCallback registers an async listener for relay selection and removal.
func (m *MagicSock) SetHomeRelayCallback(fn func(regionID string, rtt time.Duration)) {
	m.udpRelayMu.Lock()
	m.onHomeRelayChanged = fn
	m.udpRelayMu.Unlock()
}

// HomeRelayID returns the node's currently selected lowest-RTT relay region identifier.
func (m *MagicSock) HomeRelayID() string {
	m.udpRelayMu.RLock()
	defer m.udpRelayMu.RUnlock()
	return m.homeRelayID
}
