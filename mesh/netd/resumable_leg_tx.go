package netd

import (
	"context"
	"encoding/binary"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// resumableLegTransmit is owned by the single writer of one QUIC leg.
type resumableLegTransmit struct {
	cursor        uint64
	lastAck       uint64
	ackThreshold  uint64
	sentHalfClose bool
	chunk         []byte
	offset        [8]byte
	ackTimer      *time.Timer
	ackTimerCh    <-chan time.Time
	ackStarted    time.Time
	ackDue        bool
}

func (c *ResumableClientStream) transmitLeg(ctx context.Context, tx *resumableLegTransmit, fw *frame.Writer, upgrade <-chan struct{}, grant peerGrantRef) (migrating bool) {
	defer tx.stopAck()
	for {
		select {
		case <-upgrade:
			return true
		default:
		}
		select {
		case <-tx.ackTimerCh:
			tx.ackReady()
		default:
		}
		c.mu.Lock()
		if c.localClosed || c.remoteClosed || ctx.Err() != nil {
			c.mu.Unlock()
			return false
		}
		kind, payload, err := tx.nextFrameLocked(c)
		c.mu.Unlock()
		if err != nil {
			return false
		}
		if kind != 0 {
			if err := fw.WriteFrame(kind, payload); err != nil {
				c.recordLegPolicyError(err, grant)
				return false
			}
			continue
		}
		select {
		case <-c.txWakeCh:
		case <-tx.ackTimerCh:
			tx.ackReady()
		case <-upgrade:
			return true
		case <-ctx.Done():
			return false
		}
	}
}

func (tx *resumableLegTransmit) nextFrameLocked(c *ResumableClientStream) (byte, []byte, error) {
	unacked := c.rxConsumed - tx.lastAck
	rxFinalConsumed := c.rxHasFinal && c.rxConsumed >= c.rxFinalOffset
	urgentAck := unacked >= tx.ackThreshold || (rxFinalConsumed && unacked > 0)
	staleAck := tx.ackDue && unacked > 0 && time.Since(tx.ackStarted) >= resumableAckMaxDelay
	if urgentAck || staleAck {
		return tx.ack(c.rxConsumed)
	}
	if unacked > 0 {
		tx.armAck()
	}
	if tx.cursor < c.txRing.total {
		n, err := c.txRing.copyAt(tx.cursor, tx.chunk)
		tx.cursor += uint64(n)
		return proto.ResumableFrameData, tx.chunk[:n], err
	}
	if tx.ackDue && unacked > 0 {
		return tx.ack(c.rxConsumed)
	}
	if c.localHalfClosed && !tx.sentHalfClose {
		tx.sentHalfClose = true
		binary.BigEndian.PutUint64(tx.offset[:], c.txRing.total)
		return proto.ResumableFrameHalfClose, tx.offset[:], nil
	}
	return 0, nil, nil
}

func (tx *resumableLegTransmit) ack(n uint64) (byte, []byte, error) {
	tx.lastAck = n
	tx.stopAck()
	binary.BigEndian.PutUint64(tx.offset[:], n)
	return proto.ResumableFrameAck, tx.offset[:], nil
}

func (tx *resumableLegTransmit) armAck() {
	if tx.ackTimerCh != nil || tx.ackDue {
		return
	}
	if tx.ackTimer == nil {
		tx.ackTimer = time.NewTimer(resumableAckDelay)
	} else {
		tx.ackTimer.Reset(resumableAckDelay)
	}
	tx.ackTimerCh = tx.ackTimer.C
	tx.ackStarted = time.Now()
}

func (tx *resumableLegTransmit) ackReady() {
	tx.ackTimerCh = nil
	tx.ackDue = true
}

func (tx *resumableLegTransmit) stopAck() {
	if tx.ackTimerCh != nil && !tx.ackTimer.Stop() {
		select {
		case <-tx.ackTimerCh:
		default:
		}
	}
	tx.ackTimerCh = nil
	tx.ackDue = false
}

func writeResumableOffset(fw *frame.Writer, kind byte, offset uint64) error {
	var payload [8]byte
	binary.BigEndian.PutUint64(payload[:], offset)
	return fw.WriteFrame(kind, payload[:])
}
