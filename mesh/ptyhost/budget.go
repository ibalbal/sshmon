package ptyhost

import (
	"fmt"
	"strings"
	"time"
)

const (
	defaultPTYRingCapacity      = 1024 * 1024       // 1 MiB plain shell default
	defaultAgentPTYRingCapacity = 2 * 1024 * 1024   // 2 MiB agent session default
	minPTYRingCapacity          = 256 * 1024        // 256 KiB floor when client requests explicit size
	maxPTYRingCapacity          = 4 * 1024 * 1024   // 4 MiB ceiling per session
	maxTotalPTYRingBytes        = 128 * 1024 * 1024 // 128 MiB global ring memory budget
	maxGrantPTYRingBytes        = 32 * 1024 * 1024  // 32 MiB per-grant ring budget cap (prevents cross-account DoS)
	maxSharePTYSessions         = 8
	defaultPTYExitedTTL         = 5 * time.Minute
	maxManagedPTYSessions       = 64
	maxPTYOutboundChunk         = 32 * 1024
	maxPTYPendingControlFrames  = 32
	maxPTYEnvOverrides          = 128
	maxPTYEnvKeyBytes           = 128
	maxPTYEnvValueBytes         = 32 * 1024
	maxPTYCommandArgs           = 256
	maxPTYLabels                = 32
	maxPTYLabelKeyBytes         = 64
	maxPTYLabelValueBytes       = 256

	// OverflowRecoverySequence cancels any partial VT escape/UTF-8 sequence (CAN 0x18),
	// disables DEC 2026 synchronized output, restores cursor visibility (DECTCEM), and resets
	// SGR attributes after a genuine detached or lagging-observer ring-buffer overflow.
	OverflowRecoverySequence = "\x18\x1b[?2026l\x1b[?25h\x1b[0m"
)

func resolvePTYRingCapacity(requested int, labels map[string]string, managerDefault int) int {
	if requested > 0 {
		if requested < minPTYRingCapacity {
			return minPTYRingCapacity
		}
		if requested > maxPTYRingCapacity {
			return maxPTYRingCapacity
		}
		return requested
	}
	if agentKind := strings.TrimSpace(labels["agentKind"]); agentKind != "" && !strings.EqualFold(agentKind, "none") {
		return defaultAgentPTYRingCapacity
	}
	if managerDefault > 0 {
		return managerDefault
	}
	return defaultPTYRingCapacity
}

func (m *Host) usedRingBytesLocked() int64 {
	total := m.pendingRingBytes
	for _, sess := range m.sessions {
		if sess.ringCap > 0 {
			total += int64(sess.ringCap)
			continue
		}
		sess.mu.Lock()
		total += int64(len(sess.ring))
		sess.mu.Unlock()
	}
	return total
}

func (m *Host) TotalRingBytes() int64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.usedRingBytesLocked()
}

func (m *Host) grantUsageLocked(grantID string) (count int, ringBytes int64) {
	if grantID == "" {
		return 0, 0
	}
	count = m.pendingByGrant[grantID]
	ringBytes = m.pendingRingGrant[grantID]
	for _, sess := range m.sessions {
		if sess.grantID != grantID {
			continue
		}
		sess.mu.Lock()
		closed := sess.closed
		rc := sess.ringCap
		if rc <= 0 {
			rc = len(sess.ring)
		}
		sess.mu.Unlock()
		if !closed {
			count++
			ringBytes += int64(rc)
		}
	}
	return count, ringBytes
}

// Track in-flight launches separately so multiple grants on one share
// cannot race the quota or outlive a concurrent revocation.
type shareLaunch struct {
	grantID, shareID string
	revoked          bool
}

func (m *Host) shareCountLocked(id string) int {
	count := 0
	for pending := range m.pendingShares {
		if pending.shareID == id {
			count++
		}
	}
	for _, s := range m.sessions {
		if s.shareID == id {
			count++
		}
	}
	return count
}

// reservation is a session slot plus ring bytes held while a new session's process starts.
type reservation struct {
	share   *shareLaunch
	grantID string
	ringCap int
	starter StartFunc
}

// SessionLimitError reports an exhausted session or replay-memory budget.
type SessionLimitError string

func (e SessionLimitError) Error() string { return string(e) }

// checkBudgetLocked enforces the session cap, the grant's session and ring budgets, and the
// global ring budget for a new session of ringCap bytes.
func (m *Host) checkBudgetLocked(caller Caller, ringCap int) error {
	if len(m.sessions)+m.pendingSessions >= maxManagedPTYSessions {
		return SessionLimitError(fmt.Sprintf("max concurrent persistent PTY sessions (%d) reached", maxManagedPTYSessions))
	}
	if caller.GrantID != "" {
		grantCount, grantRing := m.grantUsageLocked(caller.GrantID)
		if m.shareCountLocked(caller.ShareID) >= maxSharePTYSessions {
			return SessionLimitError("share maxSessions (8) reached for persistent PTY sessions")
		}
		if caller.MaxSessions > 0 && grantCount >= caller.MaxSessions {
			return SessionLimitError(fmt.Sprintf("grant maxSessions (%d) reached for persistent PTY sessions", caller.MaxSessions))
		}
		grantBudget := m.maxGrantRingBytes
		if grantBudget <= 0 {
			grantBudget = maxGrantPTYRingBytes
		}
		if grantRing+int64(ringCap) > grantBudget {
			return SessionLimitError(fmt.Sprintf("grant PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", grantRing, ringCap, grantBudget))
		}
	}
	budget := m.maxTotalRingBytes
	if budget <= 0 {
		budget = maxTotalPTYRingBytes
	}
	used := m.usedRingBytesLocked()
	if used+int64(ringCap) > budget {
		return SessionLimitError(fmt.Sprintf("PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", used, ringCap, budget))
	}
	return nil
}

func (m *Host) addPendingLocked(r reservation) {
	m.pendingSessions++
	m.pendingRingBytes += int64(r.ringCap)
	if r.grantID == "" {
		return
	}
	m.pendingShares[r.share] = struct{}{}
	if m.pendingByGrant == nil {
		m.pendingByGrant = make(map[string]int)
	}
	if m.pendingRingGrant == nil {
		m.pendingRingGrant = make(map[string]int64)
	}
	m.pendingByGrant[r.grantID]++
	m.pendingRingGrant[r.grantID] += int64(r.ringCap)
}

func (m *Host) releasePendingLocked(r reservation) {
	m.pendingSessions--
	m.pendingRingBytes -= int64(r.ringCap)
	if r.grantID == "" {
		return
	}
	delete(m.pendingShares, r.share)
	if n := m.pendingByGrant[r.grantID] - 1; n <= 0 {
		delete(m.pendingByGrant, r.grantID)
	} else {
		m.pendingByGrant[r.grantID] = n
	}
	if rb := m.pendingRingGrant[r.grantID] - int64(r.ringCap); rb <= 0 {
		delete(m.pendingRingGrant, r.grantID)
	} else {
		m.pendingRingGrant[r.grantID] = rb
	}
}
