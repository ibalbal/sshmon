package sshcore

import (
	"strings"
)

func (p *Pool) recordEntriesLocked(serverID string) []*poolEntry {
	set := p.byRecord[strings.TrimSpace(serverID)]
	out := make([]*poolEntry, 0, len(set))
	for e := range set {
		out = append(out, e)
	}
	return out
}

// EvictIdle closes and removes only unreferenced (refCount == 0) pooled SSH connections
// associated with serverID, leaving active sessions untouched.
func (p *Pool) EvictIdle(serverID string) int {
	if strings.TrimSpace(serverID) == "" {
		return 0
	}
	p.mu.Lock()
	var toClose []*poolEntry
	for _, entry := range p.recordEntriesLocked(serverID) {
		entry.mu.Lock()
		idle := entry.refCount == 0 && !entry.closed
		if idle {
			p.removeEntryLocked(entry)
			toClose = append(toClose, entry)
		}
		entry.mu.Unlock()
	}
	p.mu.Unlock()

	for _, entry := range toClose {
		entry.closeUnderlying()
	}
	return len(toClose)
}

// Disconnect also seals every descendant of an invalidated jump record.
func (p *Pool) Disconnect(serverID string) int {
	id := strings.TrimSpace(serverID)
	if id == "" {
		return 0
	}
	return p.invalidate(func(s *scopeEpoch) bool {
		for _, e := range s.decl.endpoints {
			if e.recordID == id {
				return true
			}
		}
		return false
	}, false)
}

// ActiveCount returns the total number of live pooled connections (useful for diagnostics and tests).
func (p *Pool) ActiveCount() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.byGen)
}

// Close terminates all pooled connections and prevents further acquisitions.
func (p *Pool) Close() {
	p.invalidate(func(*scopeEpoch) bool { return true }, true)
}
