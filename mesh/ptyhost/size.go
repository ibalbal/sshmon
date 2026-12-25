package ptyhost

import (
	"errors"
	"fmt"
	"log/slog"
	"sort"

	"sshmon/mesh/proto"
)

// outputSizeBound is the terminal size in effect from offset onward, until the
// next bound. The ring's base is the only bound that may sit before the live
// window; older bounds are discarded with the bytes they covered.
type outputSizeBound struct {
	offset uint64
	cols   uint16
	rows   uint16
}

const (
	minSizeBoundCompactHead = 32
	conPTYSizeLimit         = 32767
)

// ErrPTYSizeDeferred means the handle stored the requested size but has no
// live PTY to apply it to. The session's authoritative size is unchanged.
// A later successful apply publishes it.
var ErrPTYSizeDeferred = errors.New("pty size is deferred until the session is connected")

// clampConPTYSize truncates each axis to the ConPTY maximum. Windows applies
// this before CreatePseudoConsole and ResizePseudoConsole; the value that is
// published is this result, not the original request.
func clampConPTYSize(cols, rows uint16) (uint16, uint16) {
	if cols > conPTYSizeLimit {
		cols = conPTYSizeLimit
	}
	if rows > conPTYSizeLimit {
		rows = conPTYSizeLimit
	}
	return cols, rows
}

func appliedHandleSize(h Handle, fallbackCols, fallbackRows uint16) (uint16, uint16) {
	if reporter, ok := h.(AppliedSizeReporter); ok {
		if appliedCols, appliedRows := reporter.AppliedPTYSize(); appliedCols >= 2 && appliedRows >= 1 {
			return appliedCols, appliedRows
		}
	}
	return fallbackCols, fallbackRows
}

func (s *Session) activeSizeBoundsLocked() []outputSizeBound {
	if s.sizeBoundHead >= len(s.sizeBounds) {
		return nil
	}
	return s.sizeBounds[s.sizeBoundHead:]
}

// recordSizeLocked stores the size applied at offset. The same size as the
// latest bound changes nothing. A different size at the same offset replaces
// that bound (or drops it when returning to the previous bound's size), so
// only the last size at an offset is kept. Caller must hold s.mu.
// It reports whether attachments must be woken.
func (s *Session) recordSizeLocked(offset uint64, cols, rows uint16) bool {
	s.cols, s.rows = cols, rows
	active := s.activeSizeBoundsLocked()
	if len(active) == 0 {
		s.sizeBounds = s.sizeBounds[:0]
		s.sizeBoundHead = 0
		s.sizeBounds = append(s.sizeBounds, outputSizeBound{offset: offset, cols: cols, rows: rows})
		return true
	}
	last := &active[len(active)-1]
	if last.cols == cols && last.rows == rows {
		return false
	}
	if last.offset == offset {
		if len(active) >= 2 {
			prev := active[len(active)-2]
			if prev.cols == cols && prev.rows == rows {
				s.sizeBounds = s.sizeBounds[:len(s.sizeBounds)-1]
				return true
			}
		}
		last.cols, last.rows = cols, rows
		return true
	}
	s.sizeBounds = append(s.sizeBounds, outputSizeBound{offset: offset, cols: cols, rows: rows})
	return true
}

// trimSizeBoundsLocked drops bounds the ring no longer needs. The bound that
// covers base is kept. Caller must hold s.mu.
func (s *Session) trimSizeBoundsLocked(base uint64) {
	active := s.activeSizeBoundsLocked()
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
	s.sizeBoundHead += keep
	live := len(s.sizeBounds) - s.sizeBoundHead
	if s.sizeBoundHead >= minSizeBoundCompactHead && s.sizeBoundHead*2 >= len(s.sizeBounds) {
		copy(s.sizeBounds, s.sizeBounds[s.sizeBoundHead:])
		clear(s.sizeBounds[live:])
		s.sizeBounds = s.sizeBounds[:live]
		s.sizeBoundHead = 0
		if cap(s.sizeBounds) > 64 && live*4 < cap(s.sizeBounds) {
			shrunk := make([]outputSizeBound, live)
			copy(shrunk, s.sizeBounds)
			s.sizeBounds = shrunk
		}
	}
}

// sizeAtLocked returns the size covering offset and the exclusive offset where
// that size ends. limit is s.totalBytes when the size runs to the stream head.
// Caller must hold s.mu.
func (s *Session) sizeAtLocked(offset uint64) (cols, rows uint16, limit uint64) {
	active := s.activeSizeBoundsLocked()
	if len(active) == 0 {
		return s.cols, s.rows, s.totalBytes
	}
	idx := sort.Search(len(active), func(i int) bool {
		return active[i].offset > offset
	}) - 1
	if idx < 0 {
		idx = 0
	}
	cols, rows = active[idx].cols, active[idx].rows
	if idx+1 < len(active) {
		return cols, rows, active[idx+1].offset
	}
	return cols, rows, s.totalBytes
}

// needsSizeLocked reports whether this attachment must be told the size at its
// cursor. Every attachment receives the size in effect at its starting cursor
// immediately (including silent cold resumes and observers), and receives any
// subsequent change as soon as its cursor reaches that boundary.
func (a *ptyAttachment) needsSizeLocked(cols, rows uint16) bool {
	if a == nil || cols < 2 || rows < 1 {
		return false
	}
	return !a.hasAnnouncedSize || a.announcedCols != cols || a.announcedRows != rows
}

func (a *ptyAttachment) noteSizeLocked(cols, rows uint16) {
	a.hasAnnouncedSize = true
	a.announcedCols = cols
	a.announcedRows = rows
}

type sizeCommitKind int

const (
	sizeCommitInput sizeCommitKind = iota
	sizeCommitRefreshController
)

// CommitSize is the public entry point to change a session's authoritative
// terminal size. It serializes the PTY apply with recording the effective size
// at the current output head and waking every attachment. A failed apply
// returns the error and leaves the authoritative size unchanged.
func (s *Session) CommitSize(cols, rows uint16, refresh bool) error {
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	s.sizeMu.Lock()
	defer s.sizeMu.Unlock()
	return s.applyAndRecordSizeLocked(cols, rows, refresh)
}

// commitAttachmentSize re-checks attachment authorization and derives any
// attachment-owned dimensions under s.mu while holding s.sizeMu so a demoted
// controller or delayed refresh cannot overwrite a newer controller's or shared
// writer's size.
func (s *Session) commitAttachmentSize(a *ptyAttachment, kind sizeCommitKind, reqCols, reqRows uint16, reqRefresh bool) error {
	s.sizeMu.Lock()
	defer s.sizeMu.Unlock()

	s.mu.Lock()
	if s.closed || s.exited || a == nil || s.attachments[a.gen] != a {
		s.mu.Unlock()
		return nil
	}
	var cols, rows uint16
	var refresh bool
	switch kind {
	case sizeCommitInput:
		if a.role != proto.PTYRoleController && s.effectiveWriteModeLocked() != proto.PTYWriteModeShared {
			s.mu.Unlock()
			return nil
		}
		cols, rows, refresh = reqCols, reqRows, reqRefresh
	case sizeCommitRefreshController:
		if s.controllerID != a.gen {
			s.mu.Unlock()
			return nil
		}
		if s.sizeIntentSeq != a.refreshSizeSeq {
			if s.sizeIntentSeq != s.sizeCommitSeq {
				// A newer deferred intent (e.g. from a shared writer while SSH
				// is disconnected) is already queued on the handle for reconnect.
				// Do not overwrite it with older attach-time or session dimensions.
				s.mu.Unlock()
				return nil
			}
			// Another resize committed live since attach: refresh at the current
			// authoritative size instead of reverting to attach-time dimensions.
			cols, rows = s.cols, s.rows
		} else {
			cols, rows = a.cols, a.rows
			if cols < 2 || rows < 1 {
				cols, rows = s.cols, s.rows
			}
		}
		refresh = true
	}
	s.mu.Unlock()

	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	return s.applyAndRecordSizeLocked(cols, rows, refresh)
}

// CommitReplacedShell runs apply while holding sizeMu (serialized with every
// size commit). On success, it records the applied size returned by apply at
// the current output head and wakes all attachments. apply must not call
// CommitSize; it may call ReplaceShell (which acquires s.mu).
func (s *Session) CommitReplacedShell(apply func() (cols, rows uint16, err error)) error {
	s.sizeMu.Lock()
	defer s.sizeMu.Unlock()

	s.mu.Lock()
	if s.closed || s.exited {
		s.mu.Unlock()
		return ErrSessionClosed
	}
	s.mu.Unlock()

	cols, rows, err := apply()
	if err != nil {
		return err
	}
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	s.mu.Lock()
	if !s.closed && !s.exited {
		s.sizeIntentSeq++
		s.sizeCommitSeq = s.sizeIntentSeq
		if s.recordSizeLocked(s.totalBytes, cols, rows) {
			s.broadcastLocked()
		}
	}
	s.mu.Unlock()
	return nil
}

// applyAndRecordSizeLocked applies (cols, rows) to the PTY handle and records
// the resulting effective size. Caller must hold s.sizeMu and must NOT hold s.mu.
// The handle Resize/RefreshSize call is the one external call taken inside
// sizeMu: it must not acquire s.mu and must not call CommitSize.
func (s *Session) applyAndRecordSizeLocked(cols, rows uint16, refresh bool) error {
	if cols < 2 || rows < 1 {
		return fmt.Errorf("pty size %dx%d is below the minimum", cols, rows)
	}
	s.mu.Lock()
	if s.closed || s.exited {
		s.mu.Unlock()
		return ErrSessionClosed
	}
	s.mu.Unlock()

	var err error
	if refresh {
		err = s.pty.RefreshSize(cols, rows)
	} else {
		err = s.pty.Resize(cols, rows)
	}
	if errors.Is(err, ErrPTYSizeDeferred) {
		s.mu.Lock()
		if !s.closed && !s.exited {
			s.sizeIntentSeq++
		}
		s.mu.Unlock()
		return err
	}
	if err != nil {
		slog.Warn("pty size commit failed", "session", s.id, "cols", cols, "rows", rows, "error", err)
		return err
	}
	cols, rows = appliedHandleSize(s.pty, cols, rows)
	s.mu.Lock()
	if !s.closed && !s.exited {
		s.sizeIntentSeq++
		s.sizeCommitSeq = s.sizeIntentSeq
		if s.recordSizeLocked(s.totalBytes, cols, rows) {
			s.broadcastLocked()
		}
	}
	s.mu.Unlock()
	return nil
}
