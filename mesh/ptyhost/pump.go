package ptyhost

import (
	"context"
	"errors"
	"fmt"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// runAttachmentPump drains pending replies, repairs an overflow or sends buffered output, then delivers exit or waits for more data.
func (s *Session) runAttachmentPump(
	attachCtx context.Context,
	myAttach *ptyAttachment,
	fw *frame.Writer,
	cursor uint64,
	hooks AttachmentHooks,
) (*int, error) {
	outScratch := make([]byte, 0, 16*1024)
	recoveryBytes := []byte(OverflowRecoverySequence)
	for {
		s.mu.Lock()
		if s.attachments[myAttach.gen] != myAttach {
			s.mu.Unlock()
			return nil, nil
		}
		if myAttach.closeCapacityFailed {
			s.mu.Unlock()
			if err := fw.WriteControlJSON(conn.PTYErrorControlMessage{
				Type:  conn.PTYControlTypeError,
				Error: conn.APIError{Code: conn.ErrCodeInvalidRequest, Stage: conn.StageChannel, Message: ErrCloseVerdictCapacity.Error()},
			}); err != nil {
				return nil, err
			}
			return nil, ErrCloseVerdictCapacity
		}
		// Repaint only once, after sending all bytes present at attach.
		// Further output must not postpone refresh indefinitely.
		if myAttach.refreshPending && cursor >= myAttach.refreshOffset {
			myAttach.refreshPending = false
			if s.controllerID == myAttach.gen && !s.exited {
				s.mu.Unlock()
				if err := s.commitAttachmentSize(myAttach, sizeCommitRefreshController, 0, 0, true); err != nil && !errors.Is(err, ErrPTYSizeDeferred) {
					// A concurrent process exit owns the terminal frame.
					s.mu.Lock()
					exited := s.exited
					s.mu.Unlock()
					if !exited {
						return nil, err
					}
				}
				continue
			}
		}
		if myAttach.shellGeneration < s.shellGeneration {
			myAttach.shellGeneration++
			generation := myAttach.shellGeneration
			s.mu.Unlock()
			if err := fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlShellReplaced, ShellGeneration: generation}); err != nil {
				return nil, err
			}
			continue
		}
		if myAttach.droppedBytes > 0 {
			dropped := myAttach.droppedBytes
			myAttach.droppedBytes = 0
			s.mu.Unlock()
			if err := fw.WriteControlJSON(proto.PTYControlPayload{Type: proto.PTYControlInputDropped, Bytes: dropped}); err != nil {
				return nil, err
			}
			continue
		}
		if myAttach.pendingCloseDenied != nil {
			denied := *myAttach.pendingCloseDenied
			myAttach.pendingCloseDenied = nil
			s.mu.Unlock()
			if err := fw.WriteControlJSON(denied); err != nil {
				return nil, err
			}
			continue
		}
		if len(myAttach.pendingDenied) > 0 {
			ctrlRaw := myAttach.pendingDenied[0].raw
			copy(myAttach.pendingDenied, myAttach.pendingDenied[1:])
			myAttach.pendingDenied[len(myAttach.pendingDenied)-1] = pendingDeniedFrame{}
			myAttach.pendingDenied = myAttach.pendingDenied[:len(myAttach.pendingDenied)-1]
			s.mu.Unlock()
			if err := fw.WriteFrame(proto.PTYFrameControl, ctrlRaw); err != nil {
				return nil, err
			}
			continue
		}
		if len(myAttach.pendingRoute) > 0 {
			ctrlRaw := myAttach.pendingRoute
			myAttach.pendingRoute = nil
			s.mu.Unlock()
			if err := fw.WriteFrame(proto.PTYFrameControl, ctrlRaw); err != nil {
				return nil, err
			}
			continue
		}
		rawBase := s.baseOffsetLocked()
		var sizeLimit uint64
		if cursor >= rawBase {
			var cols, rows uint16
			cols, rows, sizeLimit = s.sizeAtLocked(cursor)
			if myAttach.needsSizeLocked(cols, rows) {
				myAttach.noteSizeLocked(cols, rows)
				s.mu.Unlock()
				if err := fw.WriteControlJSON(proto.PTYOutputSizePayload{
					Type:     proto.PTYControlOutputSize,
					Cols:     cols,
					Rows:     rows,
					AtOffset: cursor,
				}); err != nil {
					return nil, err
				}
				continue
			}
		}
		if myAttach.pendingPresence {
			myAttach.pendingPresence = false
			ctrlRaw, err := s.marshalPresenceUpdateLocked(myAttach)
			s.mu.Unlock()
			if err == nil {
				if err := fw.WriteFrame(proto.PTYFrameControl, ctrlRaw); err != nil {
					return nil, err
				}
			}
			continue
		}
		if myAttach.pendingPong {
			myAttach.pendingPong = false
			s.mu.Unlock()
			if err := fw.WritePong(); err != nil {
				return nil, err
			}
			continue
		}

		if cursor < rawBase {
			if err := s.writeOverflowResetAndUnlock(myAttach, fw, rawBase, &cursor, &outScratch, recoveryBytes, hooks.Output); err != nil {
				return nil, err
			}
			continue
		}

		if cursor < s.totalBytes {
			chunkGen, genEnd := s.generationRangeAtLocked(cursor)
			if !myAttach.hasAnnouncedGen || myAttach.announcedGen != chunkGen {
				myAttach.hasAnnouncedGen = true
				myAttach.announcedGen = chunkGen
				s.mu.Unlock()
				if err := fw.WriteControlJSON(proto.PTYOutputGenerationPayload{
					Type:            proto.PTYControlOutputGeneration,
					ShellGeneration: chunkGen,
					AtOffset:        cursor,
				}); err != nil {
					return nil, err
				}
				continue
			}
			end := genEnd
			if sizeLimit < end {
				end = sizeLimit
			}
			if end <= cursor {
				s.mu.Unlock()
				return nil, fmt.Errorf("pty output boundary did not advance at offset %d", cursor)
			}
			maxChunk := maxPTYOutboundChunk
			if remain := end - cursor; remain < uint64(maxChunk) {
				maxChunk = int(remain)
			}
			var chunk []byte
			var nextCursor uint64
			chunk, outScratch, nextCursor = s.copyFromOffsetIntoLocked(cursor, maxChunk, outScratch)
			s.mu.Unlock()
			if err := s.writeAttachmentChunk(myAttach, fw, chunk, &cursor, nextCursor, hooks.Output); err != nil {
				return nil, err
			}
			continue
		}

		if s.exited {
			code := s.exitCode
			s.mu.Unlock()
			return s.writeAttachmentExit(fw, code, hooks.WriteExit)
		}
		if s.closed {
			s.mu.Unlock()
			return nil, nil
		}
		wakeCh := myAttach.wakeCh
		s.mu.Unlock()

		select {
		case <-wakeCh:
		case <-attachCtx.Done():
			return nil, nil
		}
	}
}

func (s *Session) writeAttachmentExit(fw *frame.Writer, code int, write func(*frame.Writer, int) error) (*int, error) {
	if write == nil {
		write = func(fw *frame.Writer, code int) error { return fw.WriteExit(code) }
	}
	if err := write(fw, code); err != nil {
		return nil, err
	}
	return &code, nil
}

// writeOverflowResetAndUnlock must be called with s.mu held and returns with it released: it
// aligns the lagging cursor under the lock, then sends overflow_reset, the recovery sequence and
// the first chunk outside it.
func (s *Session) writeOverflowResetAndUnlock(
	myAttach *ptyAttachment,
	fw *frame.Writer,
	rawBase uint64,
	cursor *uint64,
	outScratch *[]byte,
	recoveryBytes []byte,
	onOutput func(),
) error {
	// Align forward to a clean UTF-8/VT boundary and advertise the exact new base offset.
	aligned := s.alignReplayOffsetLocked(rawBase)
	curTotal := s.totalBytes
	role := myAttach.role
	var chunk []byte
	var announceGen uint64
	var needAnnounce bool
	cols, rows, sizeLimit := s.sizeAtLocked(aligned)
	needSize := cols >= 2 && rows >= 1
	if needSize {
		myAttach.noteSizeLocked(cols, rows)
	}
	nextCursor := aligned
	if aligned < curTotal {
		chunkGen, genEnd := s.generationRangeAtLocked(aligned)
		if !myAttach.hasAnnouncedGen || myAttach.announcedGen != chunkGen {
			myAttach.hasAnnouncedGen = true
			myAttach.announcedGen = chunkGen
			announceGen = chunkGen
			needAnnounce = true
		}
		end := genEnd
		if sizeLimit < end {
			end = sizeLimit
		}
		maxChunk := maxPTYOutboundChunk
		if remain := end - aligned; remain < uint64(maxChunk) {
			maxChunk = int(remain)
		}
		if maxChunk > 0 {
			chunk, *outScratch, nextCursor = s.copyFromOffsetIntoLocked(aligned, maxChunk, *outScratch)
		}
	}
	*cursor = aligned
	myAttach.cursor = aligned
	if s.controllerID == myAttach.gen {
		s.notifyReaderSpaceLocked()
	}
	s.mu.Unlock()

	if err := fw.WriteControlJSON(proto.PTYControlPayload{
		Type:             proto.PTYControlOverflowReset,
		BaseOffset:       aligned,
		CurrentOffset:    curTotal,
		RecoveryBytes:    len(recoveryBytes),
		YourAttachmentID: myAttach.gen,
		YourRole:         role,
	}); err != nil {
		return err
	}
	// Size, then generation, then the recovery bytes. Both boundaries describe
	// the bytes that follow, and a reset always re-announces the size in effect
	// at the aligned offset.
	if needSize {
		if err := fw.WriteControlJSON(proto.PTYOutputSizePayload{
			Type:     proto.PTYControlOutputSize,
			Cols:     cols,
			Rows:     rows,
			AtOffset: aligned,
		}); err != nil {
			return err
		}
	}
	if needAnnounce {
		if err := fw.WriteControlJSON(proto.PTYOutputGenerationPayload{
			Type:            proto.PTYControlOutputGeneration,
			ShellGeneration: announceGen,
			AtOffset:        aligned,
		}); err != nil {
			return err
		}
	}
	if err := fw.WriteData(recoveryBytes); err != nil {
		return err
	}
	if len(chunk) > 0 {
		return s.writeAttachmentChunk(myAttach, fw, chunk, cursor, nextCursor, onOutput)
	}
	return nil
}

// writeAttachmentChunk sends data outside s.mu, then records progress under s.mu when data was sent.
func (s *Session) writeAttachmentChunk(myAttach *ptyAttachment, fw *frame.Writer, chunk []byte, cursor *uint64, nextCursor uint64, onOutput func()) error {
	if len(chunk) == 0 {
		*cursor = nextCursor
		return nil
	}
	if err := fw.WriteData(chunk); err != nil {
		return err
	}
	s.mu.Lock()
	*cursor = nextCursor
	if s.attachments[myAttach.gen] == myAttach {
		myAttach.cursor = *cursor
		if s.controllerID == myAttach.gen {
			s.notifyReaderSpaceLocked()
		}
	}
	s.mu.Unlock()
	if onOutput != nil {
		onOutput()
	}
	return nil
}
