package netd

import (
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
	pong := p.lastPong
	expires := pong.Add(directPathFreshDuration + time.Nanosecond)
	p.statusExpiry = time.AfterFunc(time.Until(expires), func() {
		m.peerMu.Lock()
		expired := p.lastPong == pong && time.Since(pong) > directPathFreshDuration
		m.peerMu.Unlock()
		if expired {
			m.notifyStatusChange()
		}
	})
}

// IsUDPRelayActive reports whether a configured relay acknowledged recently.
func (m *MagicSock) IsUDPRelayActive() bool {
	_, deadline := m.relayStatus()
	return deadline.After(time.Now())
}

func (m *MagicSock) relayStatus() (string, time.Time) {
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
	return m.homeRelayID, time.Unix(0, latest).Add(udpRelayFreshWindow + time.Nanosecond)
}

func (m *MagicSock) signalRelayStatus() {
	select {
	case m.relayStatusWake <- struct{}{}:
	default:
	}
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
		case <-m.relayStatusWake:
		case <-expiry:
		}
		home, deadline := m.relayStatus()
		d := time.Until(deadline)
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
		if previousActive != active || previousHome != home {
			previousActive, previousHome = active, home
			m.notifyStatusChange()
		}
	}
}

// SetHomeRelayCallback registers an async listener notified whenever latency probing selects a new lowest-RTT HomeRelayID.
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
