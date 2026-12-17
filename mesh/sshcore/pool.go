package sshcore

import (
	"context"
	"sync"
	"sync/atomic"
	"time"
	"weak"
)

const (
	defaultPoolIdleTTL               = 60 * time.Second
	defaultPoolKeepaliveInterval     = 15 * time.Second
	defaultKeepaliveTimeout          = 10 * time.Second
	defaultKeepaliveMaxMissed        = 6 // ~90s grace across transient stalls / heavy interactive AI output
	maxConcurrentHandshakesPerServer = 2
)

var closedSignalChan = func() chan struct{} {
	ch := make(chan struct{})
	close(ch)
	return ch
}()

// Pool serializes scope membership, generation changes and both commit boundaries.
type Pool struct {
	poolID             *byte
	scopes             map[ConnKey]*connectionScope
	dormant            map[ConnKey]weak.Pointer[scopeEpoch]
	publications       map[publicationKey]uint64
	generation         uint64
	mu                 sync.Mutex
	byGen              map[TransportGen]*poolEntry // live published transports
	byRecord           map[string]map[*poolEntry]struct{}
	hsSem              map[string]chan struct{}
	idleTTL            time.Duration
	keepaliveInterval  time.Duration
	keepaliveTimeout   time.Duration
	keepaliveMaxMissed int
	keepalivePaused    atomic.Bool
	probeWakeCh        chan struct{}
	probeSeq           uint64
	closed             bool
}

// NewPool creates a new multiplexed SSH client pool.
func NewPool() *Pool {
	return &Pool{
		poolID:             new(byte),
		scopes:             make(map[ConnKey]*connectionScope),
		dormant:            make(map[ConnKey]weak.Pointer[scopeEpoch]),
		byGen:              make(map[TransportGen]*poolEntry),
		byRecord:           make(map[string]map[*poolEntry]struct{}),
		hsSem:              make(map[string]chan struct{}),
		idleTTL:            defaultPoolIdleTTL,
		keepaliveInterval:  defaultPoolKeepaliveInterval,
		keepaliveTimeout:   defaultKeepaliveTimeout,
		keepaliveMaxMissed: defaultKeepaliveMaxMissed,
		probeWakeCh:        make(chan struct{}),
	}
}

// SetIdleTTL configures how long an unreferenced pooled client stays warm before closing.
func (p *Pool) SetIdleTTL(d time.Duration) {
	p.mu.Lock()
	if d >= 0 {
		p.idleTTL = d
	}
	p.mu.Unlock()
}

// SetKeepaliveInterval configures the background keepalive@openssh.com probe interval.
func (p *Pool) SetKeepaliveInterval(d time.Duration) {
	p.mu.Lock()
	if d > 0 {
		p.keepaliveInterval = d
	}
	p.mu.Unlock()
}

// SetKeepalivePolicy configures the background keepalive interval, per-probe timeout,
// and consecutive missed-probe threshold before evicting a stalled pooled connection.
func (p *Pool) SetKeepalivePolicy(interval, timeout time.Duration, maxMissed int) {
	p.mu.Lock()
	if interval > 0 {
		p.keepaliveInterval = interval
	}
	if timeout > 0 {
		p.keepaliveTimeout = timeout
	}
	if maxMissed > 0 {
		p.keepaliveMaxMissed = maxMissed
	}
	p.mu.Unlock()
}

// SetKeepalivePaused pauses or resumes background keepalive probing for all pooled entries.
func (p *Pool) SetKeepalivePaused(paused bool) {
	p.mu.Lock()
	prev := p.keepalivePaused.Swap(paused)
	if prev && !paused {
		p.broadcastProbeWakeLocked()
	}
	p.mu.Unlock()
}

// TriggerProbeNow wakes active keepalive loops to execute an immediate liveness probe
// unless keepalive probing is currently paused.
func (p *Pool) TriggerProbeNow() {
	p.mu.Lock()
	if !p.keepalivePaused.Load() {
		p.probeSeq++
		p.broadcastProbeWakeLocked()
	}
	p.mu.Unlock()
}

func (p *Pool) probeWakeState() (<-chan struct{}, uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.probeWakeCh == nil {
		p.probeWakeCh = make(chan struct{})
	}
	return p.probeWakeCh, p.probeSeq
}

func (p *Pool) broadcastProbeWakeLocked() {
	if p.probeWakeCh != nil {
		close(p.probeWakeCh)
	}
	p.probeWakeCh = make(chan struct{})
}

func (p *Pool) handshakeSemFor(srvKey string) chan struct{} {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.hsSem == nil {
		p.hsSem = make(map[string]chan struct{})
	}
	sem := p.hsSem[srvKey]
	if sem == nil {
		sem = make(chan struct{}, maxConcurrentHandshakesPerServer)
		p.hsSem[srvKey] = sem
	}
	return sem
}

func (p *Pool) acquireHandshakeSlot(ctx context.Context, srvKey string) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	sem := p.handshakeSemFor(srvKey)
	select {
	case sem <- struct{}{}:
		return func() { <-sem }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (p *Pool) releaseEntry(entry *poolEntry) {
	p.mu.Lock()
	entry.mu.Lock()
	if entry.refCount > 0 {
		entry.refCount--
	}
	idle := entry.refCount == 0 && !entry.closed && p.isPublishedLocked(entry)
	closeNow := idle && (p.idleTTL == 0 || entry.scope != nil && entry.scope.retired)
	if closeNow {
		p.removeEntryLocked(entry)
	} else if idle {
		if entry.idleTimer != nil {
			entry.idleTimer.Stop()
		}
		entry.idleGeneration++
		generation := entry.idleGeneration
		entry.idleTimer = time.AfterFunc(p.idleTTL, func() {
			p.expireIdleEntry(entry, generation)
		})
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if closeNow {
		entry.closeUnderlying()
	}
}

func (p *Pool) expireIdleEntry(entry *poolEntry, generation uint64) {
	p.mu.Lock()
	entry.mu.Lock()
	// A stopped timer may already be running. Only the current idle period can expire the entry.
	expired := entry.refCount == 0 && entry.idleGeneration == generation && p.isPublishedLocked(entry)
	if expired {
		p.removeEntryLocked(entry)
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if expired {
		entry.closeUnderlying()
	}
}

func (p *Pool) evictAfterProbeTimeout(entry *poolEntry) bool {
	p.mu.Lock()
	entry.mu.Lock()
	// A timeout alone only warrants eviction while the probing caller is the sole borrower.
	unshared := entry.refCount == 1 && p.isPublishedLocked(entry)
	if unshared {
		p.removeEntryLocked(entry)
	}
	entry.mu.Unlock()
	p.mu.Unlock()

	if unshared {
		entry.closeUnderlying()
	}
	return unshared
}

func (p *Pool) evictEntry(entry *poolEntry) {
	p.mu.Lock()
	p.removeEntryLocked(entry)
	p.mu.Unlock()

	entry.closeUnderlying()
}

func (p *Pool) isPublishedLocked(entry *poolEntry) bool {
	return p.byGen[entry.gen] == entry
}

// removeEntryLocked retires the transport's generation for good while p.mu
// is held. Close the transport after unlocking because it may release an
// upstream jump lease.
func (p *Pool) removeEntryLocked(entry *poolEntry) {
	if p.byGen[entry.gen] == entry {
		delete(p.byGen, entry.gen)
		if entry.scope != nil {
			delete(entry.scope.entries, entry.gen)
			p.pruneLocked(entry.scope)
		}
	}
	if set := p.byRecord[entry.recordID]; set != nil {
		delete(set, entry)
		if len(set) == 0 {
			delete(p.byRecord, entry.recordID)
		}
	}
}

func (p *Pool) publishEntryLocked(entry *poolEntry) {
	p.byGen[entry.gen] = entry
	if p.byRecord[entry.recordID] == nil {
		p.byRecord[entry.recordID] = make(map[*poolEntry]struct{})
	}
	p.byRecord[entry.recordID][entry] = struct{}{}
}
