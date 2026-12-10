package netd

import (
	"context"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

type attachmentACK struct {
	timer   *time.Timer
	wake    <-chan time.Time
	armedAt time.Time
	due     bool
}

func (a *attachmentACK) arm() {
	if a.wake != nil || a.due {
		return
	}
	if a.timer == nil {
		a.timer = time.NewTimer(resumableAckDelay)
	} else {
		a.timer.Reset(resumableAckDelay)
	}
	a.armedAt = time.Now()
	a.wake = a.timer.C
}

func (a *attachmentACK) expire() {
	a.wake = nil
	a.due = true
}

func (a *attachmentACK) stop() {
	if a.wake != nil && !a.timer.Stop() {
		select {
		case <-a.wake:
		default:
		}
	}
	a.wake = nil
	a.due = false
}

type attachmentTX struct {
	cursor, lastAck, ackThreshold uint64
	sentHalfClose                 bool
	ack                           attachmentACK
}

func (s *resumableSession) runAttachmentTX(ctx context.Context, bs *inboundPeerWire, offset, lastAck, ackThreshold uint64) {
	fw := frame.NewWriter(bs)
	tx := attachmentTX{cursor: offset, lastAck: lastAck, ackThreshold: ackThreshold}
	defer tx.ack.stop()
	chunk := make([]byte, resumableMaxFrameChunk)
	for s.waitAttachmentTX(ctx, &tx) {
		unacked := s.rxTotal - tx.lastAck
		sendData := tx.cursor < s.txRing.total
		timelyACK := tx.ack.due && (!sendData || time.Since(tx.ack.armedAt) >= resumableAckMaxDelay)
		if unacked >= ackThreshold || (unacked > 0 && (s.rxHalfClosed || timelyACK)) {
			value := s.rxTotal
			s.mu.Unlock()
			if err := writeResumableOffset(fw, proto.ResumableFrameAck, value); err != nil {
				return
			}
			tx.lastAck = value
			tx.ack.stop()
			continue
		}
		if unacked > 0 {
			tx.ack.arm()
		}
		if sendData {
			n, err := s.txRing.copyAt(tx.cursor, chunk)
			s.mu.Unlock()
			if err != nil {
				s.terminate()
				return
			}
			if err := fw.WriteFrame(proto.ResumableFrameData, chunk[:n]); err != nil {
				return
			}
			tx.cursor += uint64(n)
			continue
		}
		if !tx.sentHalfClose {
			final := s.txRing.total
			s.mu.Unlock()
			if err := writeResumableOffset(fw, proto.ResumableFrameHalfClose, final); err != nil {
				return
			}
			tx.sentHalfClose = true
			continue
		}
		s.mu.Unlock()
		_ = bs.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
		s.terminate()
		return
	}
}

// waitAttachmentTX leaves s.mu locked when work is ready.
func (s *resumableSession) waitAttachmentTX(ctx context.Context, tx *attachmentTX) bool {
	select {
	case <-tx.ack.wake:
		tx.ack.expire()
	default:
	}
	for {
		s.mu.Lock()
		if s.closed || ctx.Err() != nil {
			s.mu.Unlock()
			return false
		}
		unacked := s.rxTotal - tx.lastAck
		needAck := unacked >= tx.ackThreshold || (unacked > 0 && (s.rxHalfClosed || tx.ack.due))
		needEOF := s.backendEOF && !tx.sentHalfClose && tx.cursor == s.txRing.total
		bothDone := s.backendEOF && s.rxHalfClosed && s.txRing.base == s.txRing.total && tx.sentHalfClose
		if needAck || tx.cursor < s.txRing.total || needEOF || bothDone {
			return true
		}
		if unacked > 0 {
			tx.ack.arm()
		}
		s.mu.Unlock()
		select {
		case <-s.txWakeCh:
		case <-tx.ack.wake:
			tx.ack.expire()
		case <-ctx.Done():
		}
	}
}
