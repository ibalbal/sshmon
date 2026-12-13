package ptyhost

import "sort"

// GenerationReader may be implemented by a Handle whose shell can be replaced
// across legs. Each ReadGeneration call returns bytes produced by a single
// shell generation, and all bytes from an older generation are returned before
// any bytes from a newer generation.
type GenerationReader interface {
	ReadGeneration(p []byte) (n int, gen uint64, err error)
}

// GenerationWriter may be implemented by a Handle whose writable shell can be
// replaced across legs so writes targeting a stale generation are rejected
// even if shell replacement raced after the session released its lock.
type GenerationWriter interface {
	WriteGeneration(p []byte, gen uint64) (int, error)
}

// outputGenBound records the first stream offset produced by shell generation gen.
type outputGenBound struct {
	offset uint64
	gen    uint64
}

const minGenBoundCompactHead = 32

func (s *Session) activeGenBoundsLocked() []outputGenBound {
	if s.genBoundHead >= len(s.genBounds) {
		return nil
	}
	return s.genBounds[s.genBoundHead:]
}

// recordGenerationLocked records a generation boundary when the first byte of a
// new producing generation enters the ring. Caller must hold s.mu.
func (s *Session) recordGenerationLocked(startOffset uint64, gen uint64) {
	if gen == 0 {
		gen = s.shellGeneration
	}
	if gen == 0 {
		gen = 1
	}
	active := s.activeGenBoundsLocked()
	if len(active) == 0 {
		s.genBounds = s.genBounds[:0]
		s.genBoundHead = 0
		s.genBounds = append(s.genBounds, outputGenBound{offset: startOffset, gen: gen})
		return
	}
	last := &active[len(active)-1]
	if last.gen == gen {
		return
	}
	if last.offset == startOffset {
		last.gen = gen
		return
	}
	s.genBounds = append(s.genBounds, outputGenBound{offset: startOffset, gen: gen})
}

// trimGenerationBoundsLocked keeps the boundary covering base and all newer
// boundaries inside the live ring, advancing genBoundHead in O(1) and compacting
// periodically once the discarded prefix becomes significant.
func (s *Session) trimGenerationBoundsLocked(base uint64) {
	active := s.activeGenBoundsLocked()
	if len(active) <= 1 {
		return
	}
	keep := 0
	for keep+1 < len(active) && active[keep+1].offset <= base {
		keep++
	}
	if keep == 0 {
		return
	}
	s.genBoundHead += keep
	live := len(s.genBounds) - s.genBoundHead
	if s.genBoundHead >= minGenBoundCompactHead && s.genBoundHead*2 >= len(s.genBounds) {
		copy(s.genBounds, s.genBounds[s.genBoundHead:])
		clear(s.genBounds[live:])
		s.genBounds = s.genBounds[:live]
		s.genBoundHead = 0
		if cap(s.genBounds) > 64 && live*4 < cap(s.genBounds) {
			shrunk := make([]outputGenBound, live)
			copy(shrunk, s.genBounds)
			s.genBounds = shrunk
		}
	}
}

// generationRangeAtLocked returns the producing generation covering offset and
// the exclusive upper offset where that generation ends (either the next
// generation boundary or s.totalBytes). Caller must hold s.mu and offset must
// be in [s.baseOffsetLocked(), s.totalBytes).
func (s *Session) generationRangeAtLocked(offset uint64) (gen uint64, limit uint64) {
	active := s.activeGenBoundsLocked()
	if len(active) == 0 {
		gen = s.shellGeneration
		if gen == 0 {
			gen = 1
		}
		return gen, s.totalBytes
	}
	idx := sort.Search(len(active), func(i int) bool {
		return active[i].offset > offset
	}) - 1
	if idx < 0 {
		idx = 0
	}
	gen = active[idx].gen
	if idx+1 < len(active) {
		return gen, active[idx+1].offset
	}
	return gen, s.totalBytes
}
