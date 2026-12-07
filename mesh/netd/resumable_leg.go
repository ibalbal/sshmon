package netd

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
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
		c.mu.Unlock()
		if closed {
			return nil, proto.StreamOpenResponse{}, net.ErrClosed
		}
		if time.Now().After(deadline) {
			return nil, proto.StreamOpenResponse{}, errors.New("resumable stream reconnect window expired")
		}

		c.daemon.stateMu.RLock()
		peer, ok := c.daemon.peers[c.peerID]
		conflict := c.daemon.peerKeyConflict[c.peerID]
		c.daemon.stateMu.RUnlock()
		if !ok || conflict || peer.PendingApproval {
			return nil, proto.StreamOpenResponse{}, errors.New("peer quarantined or removed during stream recovery")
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
		if err != nil && resp.Error != "" {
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
	c.mu.Lock()
	c.legStopFn = legCancel
	c.txRing.ack(resp.ServerReadOffset)
	txCursor := resp.ServerReadOffset
	if txCursor < c.txRing.base {
		txCursor = c.txRing.base
	}
	initConsumed := c.rxConsumed
	ackThreshold := resumableAckWindowThreshold(len(c.txRing.buf))
	c.wakeWriteLocked()
	c.signalTXWake()
	c.mu.Unlock()

	fw := NewPTYFrameWriter(leg)
	if initConsumed > 0 {
		var ackBuf [8]byte
		binary.BigEndian.PutUint64(ackBuf[:], initConsumed)
		_ = fw.WriteFrame(proto.ResumableFrameAck, ackBuf[:])
	}

	var upCh <-chan struct{}
	var unsubUpgrade func()
	if leg.entry != nil && leg.entry.canUpgradeToBetterDirect() {
		upCh, unsubUpgrade = c.daemon.subscribeConnUpgrade(c.peerID, leg.entry)
	}
	defer func() {
		legCancel()
		if unsubUpgrade != nil {
			unsubUpgrade()
		}
	}()

	rxDone := make(chan struct{})
	go func() {
		defer close(rxDone)
		var scratch []byte
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, scratch, err = ReadPTYFrameInto(leg, scratch)
			if err != nil {
				legCancel()
				return
			}
			switch ft {
			case proto.ResumableFrameData:
				if len(payload) == 0 {
					continue
				}
				c.mu.Lock()
				c.rxBuf = append(c.rxBuf, payload...)
				c.rxReceived += uint64(len(payload))
				c.wakeReadLocked()
				c.mu.Unlock()

			case proto.ResumableFrameAck:
				if len(payload) >= 8 {
					ackOff := binary.BigEndian.Uint64(payload[:8])
					c.mu.Lock()
					if c.txRing.ack(ackOff) {
						c.wakeWriteLocked()
					}
					c.mu.Unlock()
				}

			case proto.ResumableFrameHalfClose:
				if len(payload) >= 8 {
					finalOff := binary.BigEndian.Uint64(payload[:8])
					c.mu.Lock()
					c.rxHasFinal = true
					c.rxFinalOffset = finalOff
					if c.localHalfClosed && c.rxReceived >= finalOff && c.txRing.base == c.txRing.total {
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
				legCancel()
				return
			}
		}
	}()

	var ackTimer *time.Timer
	var ackTimerCh <-chan time.Time
	var ackArmedAt time.Time
	ackArmed := false
	ackDue := false
	armAckTimer := func() {
		if ackArmed || ackDue {
			return
		}
		if ackTimer == nil {
			ackTimer = time.NewTimer(resumableAckDelay)
		} else {
			ackTimer.Reset(resumableAckDelay)
		}
		ackTimerCh = ackTimer.C
		ackArmedAt = time.Now()
		ackArmed = true
	}
	stopAckTimer := func() {
		if ackTimer != nil && ackArmed {
			if !ackTimer.Stop() {
				select {
				case <-ackTimer.C:
				default:
				}
			}
		}
		ackTimerCh = nil
		ackArmed = false
		ackDue = false
	}
	defer stopAckTimer()

	sentHalfClose := false
	lastAckSent := initConsumed
	chunk := make([]byte, resumableMaxFrameChunk)
	for {
		if upCh != nil {
			select {
			case <-upCh:
				migrating = true
			default:
			}
			if migrating {
				break
			}
		}
		if ackArmed {
			select {
			case <-ackTimerCh:
				ackTimerCh = nil
				ackArmed = false
				ackDue = true
			default:
			}
		}
		c.mu.Lock()
		for !c.localClosed && !c.remoteClosed && legCtx.Err() == nil {
			var unacked uint64
			if c.rxConsumed > lastAckSent {
				unacked = c.rxConsumed - lastAckSent
			}
			rxFinalConsumed := c.rxHasFinal && c.rxConsumed >= c.rxFinalOffset
			urgentAck := unacked >= ackThreshold || (rxFinalConsumed && unacked > 0)
			delayedAck := ackDue && unacked > 0
			needData := txCursor < c.txRing.total
			needEOF := c.localHalfClosed && !sentHalfClose && txCursor == c.txRing.total
			if needData || urgentAck || delayedAck || needEOF {
				break
			}
			if unacked > 0 {
				armAckTimer()
			}
			c.mu.Unlock()
			select {
			case <-c.txWakeCh:
			case <-ackTimerCh:
				ackTimerCh = nil
				ackArmed = false
				ackDue = true
			case <-upCh:
				migrating = true
				c.mu.Lock()
				goto exitTXLoop
			case <-legCtx.Done():
			}
			c.mu.Lock()
		}
		if c.localClosed || c.remoteClosed || legCtx.Err() != nil {
			c.mu.Unlock()
			break
		}
		var unacked uint64
		if c.rxConsumed > lastAckSent {
			unacked = c.rxConsumed - lastAckSent
		}
		rxFinalConsumed := c.rxHasFinal && c.rxConsumed >= c.rxFinalOffset
		urgentAck := unacked >= ackThreshold || (rxFinalConsumed && unacked > 0)
		staleAck := ackDue && unacked > 0 && time.Since(ackArmedAt) >= resumableAckMaxDelay
		if urgentAck || staleAck {
			ackVal := c.rxConsumed
			c.mu.Unlock()
			var ackBuf [8]byte
			binary.BigEndian.PutUint64(ackBuf[:], ackVal)
			if fw.WriteFrame(proto.ResumableFrameAck, ackBuf[:]) != nil {
				break
			}
			lastAckSent = ackVal
			stopAckTimer()
			continue
		}
		if unacked > 0 {
			armAckTimer()
		}
		if txCursor < c.txRing.total {
			n, cerr := c.txRing.copyAt(txCursor, chunk)
			c.mu.Unlock()
			if cerr != nil {
				break
			}
			if fw.WriteFrame(proto.ResumableFrameData, chunk[:n]) != nil {
				break
			}
			txCursor += uint64(n)
			continue
		}
		if ackDue && unacked > 0 {
			ackVal := c.rxConsumed
			c.mu.Unlock()
			var ackBuf [8]byte
			binary.BigEndian.PutUint64(ackBuf[:], ackVal)
			if fw.WriteFrame(proto.ResumableFrameAck, ackBuf[:]) != nil {
				break
			}
			lastAckSent = ackVal
			stopAckTimer()
			continue
		}
		if c.localHalfClosed && !sentHalfClose && txCursor == c.txRing.total {
			finalTX := c.txRing.total
			c.mu.Unlock()
			var eofBuf [8]byte
			binary.BigEndian.PutUint64(eofBuf[:], finalTX)
			if fw.WriteFrame(proto.ResumableFrameHalfClose, eofBuf[:]) != nil {
				break
			}
			sentHalfClose = true
			continue
		}
		c.mu.Unlock()
	}
	goto afterTXLoop

exitTXLoop:
	c.mu.Unlock()

afterTXLoop:
	// Single-writer leg shutdown: send ResumableFrameClose or ResumableFrameMigrate exclusively
	// from this TX goroutine so no concurrent PTYFrameWriter or SetWriteDeadline race can occur.
	c.mu.Lock()
	localClosed := c.localClosed
	bothDone := c.localHalfClosed && c.rxHasFinal && c.rxReceived >= c.rxFinalOffset && c.txRing.base == c.txRing.total
	finalTX := c.txRing.total
	c.mu.Unlock()
	if localClosed {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
	} else if bothDone {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		if !sentHalfClose {
			var eofBuf [8]byte
			binary.BigEndian.PutUint64(eofBuf[:], finalTX)
			_ = fw.WriteFrame(proto.ResumableFrameHalfClose, eofBuf[:])
		}
		_ = fw.WriteFrame(proto.ResumableFrameClose, nil)
	} else if migrating {
		_ = leg.SetWriteDeadline(time.Now().Add(150 * time.Millisecond))
		_ = fw.WriteFrame(proto.ResumableFrameMigrate, nil)
	}

	legCancel()
	leg.CancelRead(0)
	_ = leg.Close()
	<-rxDone
	return migrating
}
