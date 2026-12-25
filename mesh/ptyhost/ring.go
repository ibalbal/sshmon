package ptyhost

import (
	"errors"
	"fmt"
	"sshmon/mesh/frame"
	"time"
)

func (s *Session) expandRing(requestedCap int) error {
	if s.manager == nil {
		return errors.New("session has no manager")
	}
	target := requestedCap
	if target > maxPTYRingCapacity {
		target = maxPTYRingCapacity
	}
	s.manager.mu.Lock()
	defer s.manager.mu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.manager.sessions[s.id] != s {
		return errors.New("pty session closed")
	}
	curCap := len(s.ring)
	if target <= curCap {
		return nil
	}
	delta := int64(target - curCap)
	if s.grantID != "" {
		grantBudget := s.manager.maxGrantRingBytes
		if grantBudget <= 0 {
			grantBudget = maxGrantPTYRingBytes
		}
		grantUsed := s.manager.pendingRingGrant[s.grantID] + int64(curCap)
		for _, other := range s.manager.sessions {
			if other == s || other.grantID != s.grantID {
				continue
			}
			if other.ringCap > 0 {
				grantUsed += int64(other.ringCap)
			} else {
				other.mu.Lock()
				grantUsed += int64(len(other.ring))
				other.mu.Unlock()
			}
		}
		if grantUsed+delta > grantBudget {
			return fmt.Errorf("grant PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", grantUsed, delta, grantBudget)
		}
	}
	budget := s.manager.maxTotalRingBytes
	if budget <= 0 {
		budget = maxTotalPTYRingBytes
	}
	used := s.manager.pendingRingBytes
	for _, other := range s.manager.sessions {
		if other == s {
			used += int64(curCap)
		} else if other.ringCap > 0 {
			used += int64(other.ringCap)
		} else {
			other.mu.Lock()
			used += int64(len(other.ring))
			other.mu.Unlock()
		}
	}
	if used+delta > budget {
		return fmt.Errorf("PTY ring buffer memory budget exceeded (%d + %d > %d bytes)", used, delta, budget)
	}
	next := make([]byte, target)
	if s.ringLen > 0 && curCap > 0 {
		first := min(s.ringLen, curCap-s.ringStart)
		copy(next[:first], s.ring[s.ringStart:s.ringStart+first])
		if first < s.ringLen {
			copy(next[first:s.ringLen], s.ring[0:s.ringLen-first])
		}
	}
	s.ring = next
	s.ringStart = 0
	s.ringCap = target
	s.notifyReaderSpaceLocked()
	return nil
}

func (s *Session) appendRingLockedGen(data []byte, gen uint64) {
	capLen := len(s.ring)
	if capLen == 0 || len(data) == 0 {
		return
	}
	s.lastActivityAt = time.Now()
	s.recordGenerationLocked(s.totalBytes, gen)
	s.totalBytes += uint64(len(data))
	if len(data) >= capLen {
		copy(s.ring, data[len(data)-capLen:])
		s.ringStart = 0
		s.ringLen = capLen
		base := s.baseOffsetLocked()
		s.trimGenerationBoundsLocked(base)
		s.trimSizeBoundsLocked(base)
		return
	}
	if s.ringLen+len(data) > capLen {
		drop := s.ringLen + len(data) - capLen
		s.ringStart = (s.ringStart + drop) % capLen
		s.ringLen -= drop
	}
	writePos := (s.ringStart + s.ringLen) % capLen
	first := min(len(data), capLen-writePos)
	copy(s.ring[writePos:], data[:first])
	if first < len(data) {
		copy(s.ring[0:], data[first:])
	}
	s.ringLen += len(data)
	base := s.baseOffsetLocked()
	s.trimGenerationBoundsLocked(base)
	s.trimSizeBoundsLocked(base)
}

func (s *Session) baseOffsetLocked() uint64 {
	return s.totalBytes - uint64(s.ringLen)
}

// alignPTYReplayPrefix advances past a truncated leading UTF-8 rune or split
// CSI/OSC/DCS/line fragment after a genuine detached or lagging-observer ring-buffer
// overflow so replay begins on a clean character/escape boundary.
func alignPTYReplayPrefix(prefix []byte, totalAvail int) int {
	if len(prefix) == 0 || totalAvail <= 0 {
		return 0
	}
	// Already starts on a fresh ESC introducer (except ST `ESC \`, which ends a prior string).
	if prefix[0] == 0x1b {
		if len(prefix) >= 2 && prefix[1] == '\\' {
			if 2 <= totalAvail {
				return 2
			}
			return totalAvail
		}
		return 0
	}
	for i := 0; i < len(prefix); i++ {
		switch prefix[i] {
		case 0x07:
			// BEL terminates a truncated OSC sequence.
			if i+1 <= totalAvail {
				return i + 1
			}
		case 0x1b:
			if i+1 < len(prefix) && prefix[i+1] == '\\' {
				// ST (`ESC \`) terminates a truncated OSC/DCS/APC string.
				if i+2 <= totalAvail {
					return i + 2
				}
				return totalAvail
			}
			return i
		case '\n':
			if i+1 < totalAvail {
				return i + 1
			}
		}
	}
	// No escape or line boundary in the prefix window: advance past leading UTF-8 continuation bytes.
	skip := 0
	for skip < len(prefix) && skip < 4 && (prefix[skip]&0xC0) == 0x80 {
		skip++
	}
	return skip
}

func (s *Session) alignReplayOffsetLocked(rawBase uint64) uint64 {
	if s.ringLen <= 0 || len(s.ring) == 0 {
		return s.totalBytes
	}
	var prefixBuf [512]byte
	winLen := min(s.ringLen, len(prefixBuf))
	capLen := len(s.ring)
	first := min(winLen, capLen-s.ringStart)
	copy(prefixBuf[:first], s.ring[s.ringStart:s.ringStart+first])
	if first < winLen {
		copy(prefixBuf[first:winLen], s.ring[0:winLen-first])
	}
	skip := alignPTYReplayPrefix(prefixBuf[:winLen], s.ringLen)
	if skip <= 0 {
		return rawBase
	}
	aligned := rawBase + uint64(skip)
	if aligned > s.totalBytes {
		return s.totalBytes
	}
	return aligned
}

// copyFromOffsetIntoLocked copies up to maxLen buffered bytes (or all available when maxLen <= 0)
// from max(offset, baseOffset) through totalBytes into dst (reusing dst's backing capacity up to
// 64KB to avoid per-keystroke echo heap allocs).
func (s *Session) copyFromOffsetIntoLocked(offset uint64, maxLen int, dst []byte) ([]byte, []byte, uint64) {
	base := s.baseOffsetLocked()
	if offset < base {
		offset = base
	}
	if offset >= s.totalBytes {
		return nil, dst, s.totalBytes
	}
	avail := int(s.totalBytes - offset)
	if avail <= 0 {
		return nil, dst, s.totalBytes
	}
	if maxLen > 0 && avail > maxLen {
		avail = maxLen
	}
	var out []byte
	if avail <= cap(dst) {
		out = dst[:avail]
	} else if avail <= frame.MaxScratch {
		dst = make([]byte, avail)
		out = dst
	} else {
		out = make([]byte, avail)
	}
	capLen := len(s.ring)
	rel := int(offset - base)
	readPos := (s.ringStart + rel) % capLen
	first := min(avail, capLen-readPos)
	copy(out[:first], s.ring[readPos:readPos+first])
	if first < avail {
		copy(out[first:], s.ring[0:avail-first])
	}
	return out, dst, offset + uint64(avail)
}

// copyFromOffsetLocked copies all buffered bytes from max(offset, baseOffset) through totalBytes.
func (s *Session) copyFromOffsetLocked(offset uint64) ([]byte, uint64) {
	out, _, next := s.copyFromOffsetIntoLocked(offset, 0, nil)
	return out, next
}
