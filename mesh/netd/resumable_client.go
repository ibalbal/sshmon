package netd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"time"

	"sshmon/mesh/proto"

	"github.com/quic-go/quic-go"
)

const resumableReconnectWindow = 45 * time.Second

func newResumableSessionID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return "rs-" + hex.EncodeToString(b[:])
}

// ResumableClientStream multiplexes a single logical stream session over replaceable QUIC stream legs,
// providing zero-drop 0ms Relay -> Direct upgrades and Wi-Fi <-> Cellular roaming recovery.
type ResumableClientStream struct {
	daemon    *Daemon
	peerID    string
	sessionID string
	baseReq   proto.StreamOpenRequest

	mu              sync.Mutex
	txRing          slidingByteRing
	rxBuf           []byte
	rxConsumed      uint64
	rxReceived      uint64
	rxFinalOffset   uint64
	rxHasFinal      bool
	localHalfClosed bool
	localClosed     bool
	remoteClosed    bool
	terminalErr     error
	readDeadline    time.Time
	writeDeadline   time.Time
	readWakeCh      chan struct{} // lazy broadcast channel; nil when no Read caller is blocked
	writeWakeCh     chan struct{} // lazy broadcast channel; nil when no Write caller is blocked
	txWakeCh        chan struct{} // cap-1 signal for single active runSingleLeg TX loop

	activeLeg      *trackedStream
	activeLinkType proto.LinkType
	activeRemote   string
	legStopFn      context.CancelFunc
	routeChanged   chan struct{}

	closeOnce sync.Once
	closedCh  chan struct{}
	doneCh    chan struct{}
}

func newResumableClientStream(
	d *Daemon,
	peerID string,
	req proto.StreamOpenRequest,
	initialLeg *trackedStream,
	initialResp proto.StreamOpenResponse,
) *ResumableClientStream {
	cs := &ResumableClientStream{
		daemon:         d,
		peerID:         peerID,
		sessionID:      req.SessionID,
		baseReq:        req,
		txRing:         newSlidingByteRing(resumableRingCapacity),
		txWakeCh:       make(chan struct{}, 1),
		activeLeg:      initialLeg,
		activeLinkType: initialLeg.LinkType(),
		activeRemote:   initialLeg.RemoteAddr(),
		routeChanged:   make(chan struct{}),
		closedCh:       make(chan struct{}),
		doneCh:         make(chan struct{}),
	}
	if cs.activeLinkType == "" {
		cs.activeLinkType = initialResp.LinkType
	}
	go cs.supervisorLoop(initialLeg, initialResp)
	return cs
}

func (c *ResumableClientStream) wakeReadLocked() {
	if c.readWakeCh != nil {
		close(c.readWakeCh)
		c.readWakeCh = nil
	}
}

func (c *ResumableClientStream) wakeWriteLocked() {
	if c.writeWakeCh != nil {
		close(c.writeWakeCh)
		c.writeWakeCh = nil
	}
}

func (c *ResumableClientStream) signalTXWake() {
	signalWakeChan(c.txWakeCh)
}

func (c *ResumableClientStream) wakeAllLocked() {
	c.wakeReadLocked()
	c.wakeWriteLocked()
	c.signalTXWake()
}

func (c *ResumableClientStream) LinkType() proto.LinkType {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.localClosed {
		return proto.LinkDisconnected
	}
	return c.activeLinkType
}

func (c *ResumableClientStream) RemoteAddr() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.activeRemote
}

func (c *ResumableClientStream) SetDeadline(t time.Time) error {
	c.mu.Lock()
	c.readDeadline = t
	c.writeDeadline = t
	c.wakeReadLocked()
	c.wakeWriteLocked()
	c.mu.Unlock()
	return nil
}

func (c *ResumableClientStream) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.readDeadline = t
	c.wakeReadLocked()
	c.mu.Unlock()
	return nil
}

func (c *ResumableClientStream) SetWriteDeadline(t time.Time) error {
	c.mu.Lock()
	c.writeDeadline = t
	c.wakeWriteLocked()
	c.mu.Unlock()
	return nil
}

func (c *ResumableClientStream) CancelRead(_ quic.StreamErrorCode) {
	_ = c.Close()
}

func (c *ResumableClientStream) CancelWrite(_ quic.StreamErrorCode) {
	_ = c.Close()
}

func (c *ResumableClientStream) waitSignalLocked(chPtr *chan struct{}, deadline time.Time) error {
	if *chPtr == nil {
		*chPtr = make(chan struct{})
	}
	w := *chPtr
	if deadline.IsZero() {
		c.mu.Unlock()
		<-w
		c.mu.Lock()
		return nil
	}
	rem := time.Until(deadline)
	if rem <= 0 {
		return os.ErrDeadlineExceeded
	}
	timer := time.NewTimer(rem)
	c.mu.Unlock()
	var err error
	select {
	case <-w:
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
	case <-timer.C:
		err = os.ErrDeadlineExceeded
	}
	c.mu.Lock()
	return err
}

func (c *ResumableClientStream) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()

	for {
		if len(c.rxBuf) > 0 {
			n := copy(p, c.rxBuf)
			if n == len(c.rxBuf) {
				c.rxBuf = c.rxBuf[:0]
			} else {
				c.rxBuf = c.rxBuf[n:]
				if cap(c.rxBuf) > 64*1024 && len(c.rxBuf) < 8*1024 {
					compact := make([]byte, len(c.rxBuf))
					copy(compact, c.rxBuf)
					c.rxBuf = compact
				}
			}
			c.rxConsumed += uint64(n)
			c.signalTXWake()
			return n, nil
		}
		if c.localClosed {
			return 0, net.ErrClosed
		}
		if c.remoteClosed && c.terminalErr != nil {
			return 0, c.terminalErr
		}
		if c.rxHasFinal && c.rxReceived >= c.rxFinalOffset {
			return 0, io.EOF
		}
		if c.remoteClosed {
			return 0, io.EOF
		}
		if err := c.waitSignalLocked(&c.readWakeCh, c.readDeadline); err != nil {
			return 0, err
		}
	}
}

func (c *ResumableClientStream) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	written := 0
	c.mu.Lock()
	defer c.mu.Unlock()

	for written < len(p) {
		if c.remoteClosed && c.terminalErr != nil {
			return written, c.terminalErr
		}
		if c.localClosed || c.localHalfClosed {
			if written > 0 {
				return written, net.ErrClosed
			}
			return 0, net.ErrClosed
		}
		free := c.txRing.freeSpace()
		if free > 0 {
			take := min(len(p)-written, free)
			c.txRing.append(p[written : written+take])
			written += take
			c.signalTXWake()
			continue
		}
		if err := c.waitSignalLocked(&c.writeWakeCh, c.writeDeadline); err != nil {
			return written, err
		}
	}
	return written, nil
}

// CloseWrite half-closes the client -> server write direction while keeping Read() open until server EOF.
func (c *ResumableClientStream) CloseWrite() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.remoteClosed && c.terminalErr != nil {
		return c.terminalErr
	}
	if !c.localClosed && !c.localHalfClosed {
		c.localHalfClosed = true
		c.wakeWriteLocked()
		c.signalTXWake()
	}
	return nil
}

func (c *ResumableClientStream) Close() error {
	c.closeOnce.Do(func() {
		c.mu.Lock()
		c.localClosed = true
		if c.closedCh != nil {
			close(c.closedCh)
		}
		c.wakeAllLocked()
		c.mu.Unlock()
	})
	return nil
}

func (c *ResumableClientStream) supervisorLoop(initialLeg *trackedStream, initialResp proto.StreamOpenResponse) {
	defer close(c.doneCh)
	curLeg := initialLeg
	curResp := initialResp

	for {
		migrating := c.runSingleLeg(curLeg, curResp)
		_ = curLeg.Close()

		c.mu.Lock()
		if c.localClosed || c.remoteClosed || (c.localHalfClosed && c.rxHasFinal && c.rxReceived >= c.rxFinalOffset && c.txRing.base == c.txRing.total) {
			c.activeLeg = nil
			c.wakeAllLocked()
			c.mu.Unlock()
			return
		}
		resumeAt := c.rxReceived
		c.mu.Unlock()

		if !migrating && curLeg.entry != nil {
			c.daemon.evictConnEntry(c.peerID, curLeg.entry)
		}

		nextLeg, nextResp, err := c.reconnectLeg(resumeAt, migrating)
		if err != nil {
			c.mu.Lock()
			c.remoteClosed = true
			if c.terminalErr == nil && !errors.Is(err, io.EOF) {
				c.terminalErr = err
			}
			c.activeLeg = nil
			c.wakeAllLocked()
			c.mu.Unlock()
			return
		}

		c.mu.Lock()
		if c.localClosed {
			c.mu.Unlock()
			_ = nextLeg.Close()
			return
		}
		c.activeLeg = nextLeg
		c.activeLinkType = nextLeg.LinkType()
		c.activeRemote = nextLeg.RemoteAddr()
		if c.routeChanged != nil {
			close(c.routeChanged)
		}
		c.routeChanged = make(chan struct{})
		c.wakeAllLocked()
		c.mu.Unlock()

		curLeg = nextLeg
		curResp = nextResp
	}
}
