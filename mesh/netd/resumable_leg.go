package netd

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"sshmon/mesh/frame"
	"time"

	"sshmon/mesh/proto"
)

func (c *ResumableClientStream) reconnectLeg(resumeOffset uint64, fastUpgrade bool) (*trackedStream, proto.StreamOpenResponse, error) {
	deadline := time.Now().Add(resumableReconnectWindow)
	backoff := 40 * time.Millisecond
	if fastUpgrade {
		backoff = 5 * time.Millisecond
	}

	for {
		if c.daemon.ctx.Err() != nil {
			return nil, proto.StreamOpenResponse{}, net.ErrClosed
		}
		c.mu.Lock()
		closed := c.localClosed
		var grantID string
		if c.activeLeg != nil {
			grantID = c.activeLeg.peerGrant.grantID
		}
		c.mu.Unlock()
		if closed {
			return nil, proto.StreamOpenResponse{}, net.ErrClosed
		}
		if time.Now().After(deadline) {
			return nil, proto.StreamOpenResponse{}, errors.New("resumable stream reconnect window expired")
		}

		if _, err := c.daemon.lookupPeerForStream(c.peerID, grantID); err != nil {
			return nil, proto.StreamOpenResponse{}, err
		}

		req := c.baseReq
		req.SessionID = c.sessionID
		req.Resumable = true
		req.ResumeOffset = resumeOffset

		netGenBefore := c.daemon.networkChangeGen.Load()
		attemptCtx, cancel := context.WithTimeout(c.daemon.ctx, 5*time.Second)
		leg, resp, err := c.daemon.openRawPeerStream(attemptCtx, c.peerID, req)
		cancel()
		if err == nil && leg != nil {
			if !resp.Resumable {
				_ = leg.Close()
				return nil, proto.StreamOpenResponse{}, errors.New("peer rejected resumable reattach")
			}
			return leg, resp, nil
		}
		var rejected peerStreamOpenRejection
		if isPeerStreamPolicyError(err) || errors.As(err, &rejected) {
			return nil, resp, err
		}

		if c.daemon.networkChangeGen.Load() != netGenBefore {
			backoff = 20 * time.Millisecond
			continue
		}

		timer := time.NewTimer(backoff)
		select {
		case <-c.daemon.ctx.Done():
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			return nil, proto.StreamOpenResponse{}, net.ErrClosed
		case <-c.closedCh:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			return nil, proto.StreamOpenResponse{}, net.ErrClosed
		case <-timer.C:
		}
		if backoff < 800*time.Millisecond {
			backoff *= 2
		}
	}
}

func (c *ResumableClientStream) runSingleLeg(leg *trackedStream, resp proto.StreamOpenResponse) (migrating bool) {
	legCtx, legCancel := context.WithCancel(c.daemon.ctx)
	defer legCancel()
	c.mu.Lock()
	c.legStopFn = legCancel
	c.txRing.ack(resp.ServerReadOffset)
	tx := resumableLegTransmit{
		cursor:       max(resp.ServerReadOffset, c.txRing.base),
		lastAck:      c.rxConsumed,
		ackThreshold: resumableAckWindowThreshold(len(c.txRing.buf)),
		chunk:        make([]byte, resumableMaxFrameChunk),
	}
	c.wakeWriteLocked()
	c.signalTXWake()
	c.mu.Unlock()

	fw := frame.NewWriter(leg)
	if tx.lastAck > 0 {
		if err := writeResumableOffset(fw, proto.ResumableFrameAck, tx.lastAck); err != nil {
			c.recordLegPolicyError(err, leg.peerGrant)
		}
	}

	var upCh <-chan struct{}
	var unsubUpgrade func()
	if leg.entry != nil && leg.entry.canUpgradeToBetterDirect() {
		upCh, unsubUpgrade = c.daemon.subscribeConnUpgrade(c.peerID, leg.entry)
	}
	if unsubUpgrade != nil {
		defer unsubUpgrade()
	}

	rxDone := make(chan struct{})
	go func() {
		defer close(rxDone)
		defer legCancel()
		c.receiveLeg(leg)
	}()

	migrating = c.transmitLeg(legCtx, &tx, fw, upCh, leg.peerGrant)
	c.finishLeg(leg, fw, tx.sentHalfClose, migrating)
	legCancel()
	leg.CancelRead(0)
	_ = leg.Close()
	<-rxDone
	return migrating
}

func (c *ResumableClientStream) receiveLeg(leg *trackedStream) {
	var scratch []byte
	for {
		var ft byte
		var payload []byte
		var err error
		ft, payload, scratch, err = frame.ReadInto(leg, scratch)
		if err != nil {
			c.recordLegPolicyError(err, leg.peerGrant)
			return
		}
		switch ft {
		case proto.ResumableFrameData:
			if len(payload) == 0 {
				continue
			}
			c.mu.Lock()
			if c.terminalErr != nil {
				c.mu.Unlock()
				return
			}
			c.rxBuf = append(c.rxBuf, payload...)
			c.rxReceived += uint64(len(payload))
			c.wakeReadLocked()
			c.mu.Unlock()
		case proto.ResumableFrameAck:
			if len(payload) >= 8 {
				c.mu.Lock()
				if c.txRing.ack(binary.BigEndian.Uint64(payload)) {
					c.wakeWriteLocked()
				}
				c.mu.Unlock()
			}
		case proto.ResumableFrameHalfClose:
			if len(payload) >= 8 {
				c.mu.Lock()
				c.rxHasFinal = true
				c.rxFinalOffset = binary.BigEndian.Uint64(payload)
				if c.localHalfClosed && c.rxReceived >= c.rxFinalOffset && c.txRing.base == c.txRing.total {
					c.remoteClosed = true
					c.wakeAllLocked()
				} else {
					c.wakeReadLocked()
					c.signalTXWake()
				}
				c.mu.Unlock()
			}
		case proto.ResumableFrameClose:
			c.mu.Lock()
			c.remoteClosed = true
			c.wakeAllLocked()
			c.mu.Unlock()
			return
		}
	}
}

// Preserve typed policy failures before transport recovery can replace them
// with EOF or a subsequent dial error. The connsvc hook maps the error.
func (c *ResumableClientStream) recordLegPolicyError(err error, grant peerGrantRef) {
	if !isPeerStreamPolicyError(err) {
		return
	}
	err = grant.enrich(err)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.terminalErr == nil {
		c.remoteClosed = true
		c.terminalErr = err
		c.rxBuf = nil
		c.wakeAllLocked()
	}
}

func (c *ResumableClientStream) finishLeg(leg *trackedStream, fw *frame.Writer, sentHalfClose, migrating bool) {
	// Single-writer leg shutdown: send ResumableFrameClose or ResumableFrameMigrate exclusively
	// from this TX goroutine so no concurrent frame.Writer or SetWriteDeadline race can occur.
	c.mu.Lock()
	localClosed := c.localClosed
	denied := c.terminalErr != nil
	bothDone := c.localHalfClosed && c.rxHasFinal && c.rxReceived >= c.rxFinalOffset && c.txRing.base == c.txRing.total
	finalTX := c.txRing.total
	c.mu.Unlock()
	if denied {
		return
	}
	if localClosed {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
	} else if bothDone {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		if !sentHalfClose {
			_ = writeResumableOffset(fw, proto.ResumableFrameHalfClose, finalTX)
		}
		_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
	} else if migrating {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		_ = fw.WriteFrame(proto.ResumableFrameMigrate, nil)
	}

}
