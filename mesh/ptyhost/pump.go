package ptyhost

import (
	"context"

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
		// Repaint only once, after sending all bytes present at attach.
		// Further output must not postpone refresh indefinitely.
		if myAttach.refreshPending && cursor >= myAttach.refreshOffset {
			myAttach.refreshPending = false
			if s.controllerID == myAttach.gen && !s.exited {
				cols, rows := s.cols, s.rows
				s.mu.Unlock()
				if err := s.pty.RefreshSize(cols, rows); err != nil {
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
		if myAttach.pendingPong {
			myAttach.pendingPong = false
			s.mu.Unlock()
			if err := fw.WritePong(); err != nil {
				return nil, err
			}
			continue
		}
		if len(myAttach.pendingCtrl) > 0 {
			ctrlRaw := myAttach.pendingCtrl[0]
			copy(myAttach.pendingCtrl, myAttach.pendingCtrl[1:])
			myAttach.pendingCtrl[len(myAttach.pendingCtrl)-1] = nil
			myAttach.pendingCtrl = myAttach.pendingCtrl[:len(myAttach.pendingCtrl)-1]
			s.mu.Unlock()
			if err := fw.WriteFrame(proto.PTYFrameControl, ctrlRaw); err != nil {
				return nil, err
			}
			continue
		}

		rawBase := s.baseOffsetLocked()
		if cursor < rawBase {
			if err := s.writeOverflowResetAndUnlock(myAttach, fw, rawBase, &cursor, &outScratch, recoveryBytes, hooks.Output); err != nil {
				return nil, err
			}
			continue
		}

		if cursor < s.totalBytes {
			var chunk []byte
			var nextCursor uint64
			chunk, outScratch, nextCursor = s.copyFromOffsetIntoLocked(cursor, maxPTYOutboundChunk, outScratch)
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
	nextCursor := aligned
	if aligned < curTotal {
		chunk, *outScratch, nextCursor = s.copyFromOffsetIntoLocked(aligned, maxPTYOutboundChunk, *outScratch)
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
