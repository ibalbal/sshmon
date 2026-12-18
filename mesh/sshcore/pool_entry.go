package sshcore

import (
	"context"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

type keepaliveProbe struct {
	start time.Time
	done  chan struct{}
	rttMs int64
	err   error
}

// transportGenSeq issues transport generations; a generation is never reused
// within the process (the netd epoch).
var transportGenSeq atomic.Uint64

type poolEntry struct {
	scope           *connectionScope
	gen             TransportGen // this physical transport's generation (K8-1)
	identity        AuthIdentity // immutable once created
	recordID        string
	dialed          *dialedSSH
	handshakeRTTMs  int
	hasHandshakeRTT bool

	mu             sync.Mutex
	refCount       int
	idleTimer      *time.Timer
	idleGeneration uint64
	activeProbe    *keepaliveProbe
	closed         bool
	lastAliveNs    atomic.Int64
	stopKeep       chan struct{}
	closedCh       chan struct{}
	closeOnce      sync.Once

	localeMu  sync.Mutex
	localeMap map[string]RemoteLocalePlan
}

// newPoolEntry wraps an authenticated, not yet published transport under a
// fresh generation. The creator holds the first reference. The entry keeps
// only authentication and connection attributes; session parameters belong
// to each lease (K8-4).
func newPoolEntry(dialed *dialedSSH, identity AuthIdentity) *poolEntry {
	e := &poolEntry{
		gen:      TransportGen(transportGenSeq.Add(1)),
		identity: identity,
		recordID: identity.RecordID(),
		dialed:   dialed,
		refCount: 1,
		stopKeep: make(chan struct{}),
		closedCh: make(chan struct{}),
	}
	e.handshakeRTTMs = -1
	if dialed != nil && dialed.hasHandshakeRTT && dialed.handshakeRTTMs >= 0 {
		e.handshakeRTTMs, e.hasHandshakeRTT = dialed.handshakeRTTMs, true
	}
	e.markAlive()
	return e
}

func (e *poolEntry) isClosed() bool {
	if e == nil {
		return true
	}
	e.mu.Lock()
	closed := e.closed
	e.mu.Unlock()
	return closed
}

func (e *poolEntry) markAlive() {
	e.lastAliveNs.Store(time.Now().UnixNano())
}

func (e *poolEntry) lastAlive() time.Time {
	ns := e.lastAliveNs.Load()
	if ns == 0 {
		return time.Time{}
	}
	return time.Unix(0, ns)
}

func (e *poolEntry) closeUnderlying() {
	e.closeOnce.Do(func() {
		e.mu.Lock()
		e.closed = true
		if e.idleTimer != nil {
			e.idleTimer.Stop()
			e.idleTimer = nil
		}
		e.mu.Unlock()
		close(e.stopKeep)
		close(e.closedCh)
		e.dialed.closeAll()
	})
}

// probeAlive runs or coalesces onto a single-flight keepalive@openssh.com probe for this entry.
func (e *poolEntry) probeAlive(ctx context.Context, timeout time.Duration) (rttMs int64, transportDead bool, err error) {
	if ctxErr := ctx.Err(); ctxErr != nil {
		return 0, false, ctxErr
	}
	if timeout <= 0 {
		timeout = defaultKeepaliveTimeout
	}
	checkCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	e.mu.Lock()
	if e.closed || e.dialed == nil || e.dialed.client == nil {
		e.mu.Unlock()
		return 0, true, net.ErrClosed
	}
	probe := e.activeProbe
	if probe == nil {
		probe = &keepaliveProbe{
			start: time.Now(),
			done:  make(chan struct{}),
		}
		e.activeProbe = probe
		client := e.dialed.client
		go func(p *keepaliveProbe) {
			_, _, sendErr := client.SendRequest("keepalive@openssh.com", true, nil)
			if sendErr == nil {
				p.rttMs = time.Since(p.start).Milliseconds()
				e.markAlive()
			} else {
				p.err = sendErr
			}
			e.mu.Lock()
			if e.activeProbe == p {
				e.activeProbe = nil
			}
			e.mu.Unlock()
			close(p.done)
		}(probe)
	}
	e.mu.Unlock()

	select {
	case <-probe.done:
		if probe.err != nil {
			return 0, true, probe.err
		}
		return probe.rttMs, false, nil
	case <-e.stopKeep:
		return 0, true, net.ErrClosed
	case <-checkCtx.Done():
		return 0, false, checkCtx.Err()
	}
}

func (e *poolEntry) checkAlive(ctx context.Context, timeout time.Duration) (int64, error) {
	rttMs, _, err := e.probeAlive(ctx, timeout)
	return rttMs, err
}

func (p *Pool) keepaliveLoop(entry *poolEntry, interval, timeout time.Duration, maxMissed int, lastProbeSeq uint64) {
	if interval <= 0 {
		interval = defaultPoolKeepaliveInterval
	}
	if timeout <= 0 {
		timeout = defaultKeepaliveTimeout
	}
	if maxMissed <= 0 {
		maxMissed = defaultKeepaliveMaxMissed
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	missed := 0
	wasPaused := false
	for {
		if p.keepalivePaused.Load() {
			wake, seq := p.probeWakeState()
			lastProbeSeq = seq
			if p.keepalivePaused.Load() {
				wasPaused = true
				select {
				case <-entry.stopKeep:
					return
				case <-wake:
				}
				continue
			}
		}
		if wasPaused {
			ticker.Reset(interval)
			wasPaused = false
		}

		wake, seq := p.probeWakeState()
		if p.keepalivePaused.Load() {
			continue
		}
		forced := false
		if seq != lastProbeSeq {
			lastProbeSeq = seq
			forced = true
		} else {
			select {
			case <-entry.stopKeep:
				return
			case <-wake:
				if p.keepalivePaused.Load() {
					continue
				}
				_, curSeq := p.probeWakeState()
				if curSeq == lastProbeSeq {
					continue
				}
				lastProbeSeq = curSeq
				forced = true
			case <-ticker.C:
				if p.keepalivePaused.Load() {
					continue
				}
			}
		}

		if !forced {
			if last := entry.lastAlive(); !last.IsZero() && time.Since(last) < interval/2 {
				missed = 0
				continue
			}
		}
		probeStart := time.Now()
		_, transportDead, err := entry.probeAlive(context.Background(), timeout)
		if err != nil {
			if transportDead {
				p.evictEntry(entry)
				return
			}
			if entry.lastAlive().After(probeStart) {
				missed = 0
				continue
			}
			missed++
			if missed < maxMissed {
				continue
			}
			p.evictEntry(entry)
			return
		}
		missed = 0
	}
}
