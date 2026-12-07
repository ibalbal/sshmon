package server

import (
	"errors"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/time/rate"
)

const (
	relayNodeIDHeaderLen   = 36
	relayConnSendQueueSize = 256
	relayConnPongQueueSize = 4
	relayConnWriteTimeout  = 5 * time.Second
	relayConnPingPeriod    = 30 * time.Second

	relayAuthSWRLead   = 5 * time.Second
	relayAuthSWRGrace  = 5 * time.Second
	relayAuthMaxAsync  = 4
)

var errRelaySendQueueFull = errors.New("relay outbound queue full")

type relayConn struct {
	nodeID     string
	userID     string
	ws         *websocket.Conn
	sendCh     chan []byte
	pongCh     chan []byte
	closeCh    chan struct{}
	writerDone chan struct{}
	closeOnce  sync.Once
	dropped    atomic.Int64
}

func newRelayConn(nodeID, userID string, ws *websocket.Conn) *relayConn {
	return &relayConn{
		nodeID:     nodeID,
		userID:     userID,
		ws:         ws,
		sendCh:     make(chan []byte, relayConnSendQueueSize),
		pongCh:     make(chan []byte, relayConnPongQueueSize),
		closeCh:    make(chan struct{}),
		writerDone: make(chan struct{}),
	}
}

func (c *relayConn) startWriter() {
	go c.writeLoop()
}

func (c *relayConn) writeLoop() {
	defer close(c.writerDone)
	ticker := time.NewTicker(relayConnPingPeriod)
	defer ticker.Stop()
	defer c.Close()

	for {
		select {
		case <-c.closeCh:
			return
		default:
		}
		select {
		case pongData := <-c.pongCh:
			if err := c.ws.WriteControl(websocket.PongMessage, pongData, time.Now().Add(relayConnWriteTimeout)); err != nil {
				return
			}
			continue
		default:
		}

		select {
		case <-c.closeCh:
			return
		case pongData := <-c.pongCh:
			if err := c.ws.WriteControl(websocket.PongMessage, pongData, time.Now().Add(relayConnWriteTimeout)); err != nil {
				return
			}
		case <-ticker.C:
			if err := c.ws.WriteControl(websocket.PingMessage, nil, time.Now().Add(relayConnWriteTimeout)); err != nil {
				return
			}
		case frame := <-c.sendCh:
			select {
			case <-c.closeCh:
				return
			default:
			}
			_ = c.ws.SetWriteDeadline(time.Now().Add(relayConnWriteTimeout))
			if err := c.ws.WriteMessage(websocket.BinaryMessage, frame); err != nil {
				return
			}
		}
	}
}

// SendBinary enqueues a binary relay frame without ever blocking the caller (UDP shard or peer WSS loop).
// If the destination peer's bounded queue is full, the excess frame is tail-dropped cleanly.
func (c *relayConn) SendBinary(frame []byte) error {
	if c == nil || c.sendCh == nil {
		return websocket.ErrCloseSent
	}
	select {
	case <-c.closeCh:
		return websocket.ErrCloseSent
	default:
	}
	select {
	case c.sendCh <- frame:
		return nil
	case <-c.closeCh:
		return websocket.ErrCloseSent
	default:
		c.dropped.Add(1)
		return errRelaySendQueueFull
	}
}

func (c *relayConn) SendPong(appData []byte) error {
	if c == nil || c.pongCh == nil {
		return websocket.ErrCloseSent
	}
	select {
	case <-c.closeCh:
		return websocket.ErrCloseSent
	default:
	}
	cp := append([]byte(nil), appData...)
	select {
	case c.pongCh <- cp:
	case <-c.closeCh:
		return websocket.ErrCloseSent
	default:
		select {
		case <-c.pongCh:
		default:
		}
		select {
		case c.pongCh <- cp:
		default:
		}
	}
	return nil
}

func (c *relayConn) Close() {
	if c == nil {
		return
	}
	c.closeOnce.Do(func() {
		if c.closeCh != nil {
			close(c.closeCh)
		}
		if c.ws != nil {
			_ = c.ws.Close()
		}
	})
}

type cachedPairAuth struct {
	nodeA         string
	nodeB         string
	refreshAt     time.Time
	softExpiresAt time.Time
	hardExpiresAt time.Time
	generation    uint64
}

func makeCachedPairAuth(nodeA, nodeB string, now, until, hardLimit time.Time, gen uint64) cachedPairAuth {
	refreshAt := until.Add(-relayAuthSWRLead)
	if refreshAt.Before(now) {
		refreshAt = now
	}
	hardExpiresAt := until.Add(relayAuthSWRGrace)
	if !hardLimit.IsZero() && hardLimit.Before(hardExpiresAt) {
		hardExpiresAt = hardLimit
	}
	if hardExpiresAt.Before(until) {
		hardExpiresAt = until
	}
	return cachedPairAuth{
		nodeA:         nodeA,
		nodeB:         nodeB,
		refreshAt:     refreshAt,
		softExpiresAt: until,
		hardExpiresAt: hardExpiresAt,
		generation:    gen,
	}
}

type userRateLimiter struct {
	kbpsCap int
	lim     *rate.Limiter // nil means unlimited
}

// RelayHub implements the zero-knowledge WebSocket binary packet switch (/relay).
type RelayHub struct {
	srv *Server

	mu    sync.RWMutex
	conns map[string]*relayConn

	authMu         sync.RWMutex
	authCache      map[string]cachedPairAuth
	authRefreshing map[string]uint64
	authGen        uint64
	authClosed     bool
	authSem        chan struct{}
	closeCh        chan struct{}
	closeOnce      sync.Once
	refreshWg      sync.WaitGroup

	limiters sync.Map // userID -> *userRateLimiter

	activeSessions atomic.Int64
	bytesForwarded atomic.Int64
	droppedRateLim atomic.Int64
	droppedQueue   atomic.Int64
}

func newRelayHub(srv *Server) *RelayHub {
	return &RelayHub{
		srv:            srv,
		conns:          make(map[string]*relayConn),
		authCache:      make(map[string]cachedPairAuth),
		authRefreshing: make(map[string]uint64),
		authSem:        make(chan struct{}, relayAuthMaxAsync),
		closeCh:        make(chan struct{}),
	}
}

func (r *RelayHub) ActiveSessions() int {
	total := int(r.activeSessions.Load())
	if r.srv != nil && r.srv.udpRelay != nil {
		total += r.srv.udpRelay.ActiveSessions()
	}
	return total
}

func (r *RelayHub) BytesForwarded() int64 {
	total := r.bytesForwarded.Load()
	if r.srv != nil && r.srv.udpRelay != nil {
		total += r.srv.udpRelay.BytesForwarded()
	}
	return total
}

// InvalidateAuthCache clears cached authorization decisions immediately (called on grant/share revoke, etc.)
// and increments the epoch so any in-flight async SWR DB read cannot repopulate stale authorization.
func (r *RelayHub) InvalidateAuthCache() {
	r.authMu.Lock()
	r.authGen++
	clear(r.authCache)
	clear(r.authRefreshing)
	r.authMu.Unlock()
}

func (r *RelayHub) invalidateNodeAuth(nodeID string) {
	if nodeID == "" {
		return
	}
	r.authMu.Lock()
	r.authGen++
	for k, e := range r.authCache {
		if e.nodeA == nodeID || e.nodeB == nodeID {
			delete(r.authCache, k)
			delete(r.authRefreshing, k)
		}
	}
	r.authMu.Unlock()
}

func (r *RelayHub) UpdateUserLimiter(userID string, kbpsCap int) {
	r.limiters.Store(userID, buildUserLimiter(kbpsCap))
	if r.srv != nil && r.srv.udpRelay != nil {
		r.srv.udpRelay.UpdateUserLimiter(userID, kbpsCap)
	}
}

func buildUserLimiter(kbpsCap int) *userRateLimiter {
	if kbpsCap <= 0 {
		return &userRateLimiter{kbpsCap: kbpsCap, lim: nil}
	}
	// kbpsCap is kilobits per second -> bytes/sec = kbpsCap * 1000 / 8 (minimum 1024 B/s).
	bytesPerSec := (kbpsCap * 1000) / 8
	if bytesPerSec < 1024 {
		bytesPerSec = 1024
	}
	burst := bytesPerSec
	if burst < 64*1024 {
		burst = 64 * 1024
	}
	return &userRateLimiter{
		kbpsCap: kbpsCap,
		lim:     rate.NewLimiter(rate.Limit(bytesPerSec), burst),
	}
}

func (r *RelayHub) syncLimiterOnConnect(userID string, kbpsCap int) {
	if cur, ok := r.limiters.Load(userID); ok {
		if cur.(*userRateLimiter).kbpsCap == kbpsCap {
			return
		}
	}
	r.limiters.Store(userID, buildUserLimiter(kbpsCap))
}

func (r *RelayHub) allowUserBytes(userID string, defaultKbps int, now time.Time, nBytes int) bool {
	if nBytes <= 0 {
		return true
	}
	var ul *userRateLimiter
	if cur, ok := r.limiters.Load(userID); ok {
		ul = cur.(*userRateLimiter)
	} else {
		actual, _ := r.limiters.LoadOrStore(userID, buildUserLimiter(defaultKbps))
		ul = actual.(*userRateLimiter)
	}
	if ul == nil || ul.lim == nil {
		return true
	}
	return ul.lim.AllowN(now, nBytes)
}

func canonicalPairKey(a, b string) string {
	if a < b {
		return a + "|" + b
	}
	return b + "|" + a
}

func (r *RelayHub) scheduleAuthRefresh(key, nodeA, nodeB string, startGen uint64, reqNow time.Time) {
	if r.srv == nil || r.srv.db == nil {
		return
	}
	r.authMu.Lock()
	if r.authClosed || r.authGen != startGen {
		r.authMu.Unlock()
		return
	}
	if _, busy := r.authRefreshing[key]; busy {
		r.authMu.Unlock()
		return
	}
	select {
	case r.authSem <- struct{}{}:
	default:
		r.authMu.Unlock()
		return
	}
	r.authRefreshing[key] = startGen
	r.refreshWg.Add(1)
	r.authMu.Unlock()

	go func() {
		defer r.refreshWg.Done()
		defer func() { <-r.authSem }()
		defer func() {
			r.authMu.Lock()
			if r.authRefreshing[key] == startGen {
				delete(r.authRefreshing, key)
			}
			r.authMu.Unlock()
		}()
		select {
		case <-r.closeCh:
			return
		default:
		}
		refreshNow := time.Now().UTC()
		if reqNow.After(refreshNow) {
			refreshNow = reqNow
		}
		okAuth, until, hardLimit := r.srv.checkNodePairAuthWithHardLimit(nodeA, nodeB, refreshNow)
		r.authMu.Lock()
		defer r.authMu.Unlock()
		if r.authClosed || r.authGen != startGen {
			// Revocation/invalidation occurred while the DB read was in flight; discard result.
			return
		}
		if !okAuth {
			delete(r.authCache, key)
			return
		}
		r.authCache[key] = makeCachedPairAuth(nodeA, nodeB, refreshNow, until, hardLimit, startGen)
	}()
}

func (r *RelayHub) isAuthorizedFast(nodeA, nodeB string, now time.Time) bool {
	if nodeA == "" || nodeB == "" || nodeA == nodeB {
		return false
	}
	key := canonicalPairKey(nodeA, nodeB)
	r.authMu.RLock()
	closed := r.authClosed
	startGen := r.authGen
	entry, ok := r.authCache[key]
	r.authMu.RUnlock()
	if closed {
		return false
	}
	if ok {
		if now.Before(entry.refreshAt) {
			return true
		}
		if now.Before(entry.hardExpiresAt) {
			r.scheduleAuthRefresh(key, nodeA, nodeB, startGen, now)
			return true
		}
	}

	if r.srv == nil || r.srv.db == nil {
		return false
	}
	// Cache miss, invalidated entry, or past hard SWR grace window: verify synchronously and fail closed.
	okAuth, until, hardLimit := r.srv.checkNodePairAuthWithHardLimit(nodeA, nodeB, now)
	if !okAuth {
		if ok {
			r.authMu.Lock()
			delete(r.authCache, key)
			r.authMu.Unlock()
		}
		return false
	}
	r.authMu.Lock()
	if r.authClosed || r.authGen != startGen {
		r.authMu.Unlock()
		return false
	}
	r.authCache[key] = makeCachedPairAuth(nodeA, nodeB, now, until, hardLimit, startGen)
	r.authMu.Unlock()
	return true
}

func (r *RelayHub) DisconnectNode(nodeID string) {
	r.invalidateNodeAuth(nodeID)
	if r.srv != nil && r.srv.udpRelay != nil {
		r.srv.udpRelay.DisconnectNode(nodeID)
	}
	r.mu.Lock()
	c := r.conns[nodeID]
	delete(r.conns, nodeID)
	r.mu.Unlock()
	if c != nil {
		c.Close()
	}
}

func (r *RelayHub) DisconnectUserNodes(userID string) {
	r.InvalidateAuthCache()
	r.limiters.Delete(userID)
	if r.srv != nil && r.srv.udpRelay != nil {
		r.srv.udpRelay.DisconnectUserNodes(userID)
	}
	var toClose []*relayConn
	r.mu.Lock()
	for id, c := range r.conns {
		if c.userID == userID {
			toClose = append(toClose, c)
			delete(r.conns, id)
		}
	}
	r.mu.Unlock()
	for _, c := range toClose {
		c.Close()
	}
}

func (r *RelayHub) CloseAll() {
	r.authMu.Lock()
	r.authClosed = true
	r.authGen++
	clear(r.authCache)
	clear(r.authRefreshing)
	r.closeOnce.Do(func() {
		if r.closeCh != nil {
			close(r.closeCh)
		}
	})
	r.authMu.Unlock()

	var toClose []*relayConn
	r.mu.Lock()
	for id, c := range r.conns {
		toClose = append(toClose, c)
		delete(r.conns, id)
	}
	r.mu.Unlock()
	for _, c := range toClose {
		c.Close()
	}
	r.refreshWg.Wait()
}

func formatPaddedNodeID(nodeID string) [relayNodeIDHeaderLen]byte {
	var hdr [relayNodeIDHeaderLen]byte
	for i := range hdr {
		hdr[i] = ' '
	}
	copy(hdr[:], nodeID)
	return hdr
}

func parsePaddedNodeID(hdr []byte) string {
	return strings.Trim(string(hdr), " \t\r\n\x00")
}

// ForwardFromUDP delivers a packet originated on stateless UDP relay into a destination peer's /relay WebSocket
// using a strictly non-blocking enqueue onto the destination's per-connection writer goroutine.
func (r *RelayHub) ForwardFromUDP(srcNodeID, dstNodeID string, payload []byte) bool {
	if len(srcNodeID) == 0 || len(srcNodeID) > relayNodeIDHeaderLen {
		return false
	}
	r.mu.RLock()
	destConn := r.conns[dstNodeID]
	r.mu.RUnlock()
	if destConn == nil {
		return false
	}
	srcHdr := formatPaddedNodeID(srcNodeID)
	outFrame := make([]byte, relayNodeIDHeaderLen+len(payload))
	copy(outFrame[:relayNodeIDHeaderLen], srcHdr[:])
	copy(outFrame[relayNodeIDHeaderLen:], payload)
	err := destConn.SendBinary(outFrame)
	if err == nil {
		r.bytesForwarded.Add(int64(len(payload)))
		return true
	}
	if errors.Is(err, errRelaySendQueueFull) {
		r.droppedQueue.Add(1)
	}
	return false
}

func (r *RelayHub) ServeWS(w http.ResponseWriter, req *http.Request) {
	user, err := r.srv.authenticateRequest(req)
	if err != nil {
		writeError(w, http.StatusUnauthorized, err.Error())
		return
	}
	selfNodeID := strings.TrimSpace(req.URL.Query().Get("nodeId"))
	if selfNodeID == "" {
		writeError(w, http.StatusBadRequest, "missing nodeId query parameter")
		return
	}
	if len(selfNodeID) > relayNodeIDHeaderLen {
		writeError(w, http.StatusBadRequest, "nodeId exceeds 36-byte relay frame header")
		return
	}

	var node NodeModel
	if err := r.srv.db.First(&node, "id = ?", selfNodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID {
		writeError(w, http.StatusForbidden, "node does not belong to authenticated user")
		return
	}

	if node.PendingApproval {
		writeError(w, http.StatusForbidden, "node is pending owner approval")
		return
	}

	upgrader := r.srv.signal.newUpgrader()
	ws, err := upgrader.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(128 * 1024)

	rc := newRelayConn(selfNodeID, user.ID, ws)

	_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
	ws.SetPongHandler(func(string) error {
		_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
		return nil
	})
	ws.SetPingHandler(func(appData string) error {
		_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
		return rc.SendPong([]byte(appData))
	})

	rc.startWriter()

	r.mu.Lock()
	prev := r.conns[selfNodeID]
	r.conns[selfNodeID] = rc
	r.mu.Unlock()
	if prev != nil {
		prev.Close()
	}

	r.activeSessions.Add(1)
	srcHdr := formatPaddedNodeID(selfNodeID)
	kbpsCap := user.RelayKbpsCap
	r.syncLimiterOnConnect(user.ID, kbpsCap)

	defer func() {
		r.activeSessions.Add(-1)
		rc.Close()
		r.mu.Lock()
		if r.conns[selfNodeID] == rc {
			delete(r.conns, selfNodeID)
		}
		r.mu.Unlock()
		<-rc.writerDone
	}()

	for {
		msgType, data, err := ws.ReadMessage()
		if err != nil {
			return
		}
		_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
		if msgType != websocket.BinaryMessage {
			continue
		}
		if len(data) <= relayNodeIDHeaderLen {
			continue
		}

		peerNodeID := parsePaddedNodeID(data[:relayNodeIDHeaderLen])
		payload := data[relayNodeIDHeaderLen:]
		if peerNodeID == "" || peerNodeID == selfNodeID {
			continue
		}

		now := time.Now().UTC()
		if !r.isAuthorizedFast(selfNodeID, peerNodeID, now) {
			continue
		}

		if !r.allowUserBytes(user.ID, kbpsCap, now, len(payload)) {
			r.droppedRateLim.Add(1)
			continue
		}

		// Prefer stateless UDP relay if destination has an active UDP registration; fall back to WSS /relay.
		if r.srv != nil && r.srv.udpRelay != nil && r.srv.udpRelay.ForwardToUDP(selfNodeID, peerNodeID, payload) {
			continue
		}

		r.mu.RLock()
		destConn := r.conns[peerNodeID]
		r.mu.RUnlock()
		if destConn == nil {
			continue
		}

		outFrame := make([]byte, relayNodeIDHeaderLen+len(payload))
		copy(outFrame[:relayNodeIDHeaderLen], srcHdr[:])
		copy(outFrame[relayNodeIDHeaderLen:], payload)

		err = destConn.SendBinary(outFrame)
		if err == nil {
			r.bytesForwarded.Add(int64(len(payload)))
		} else if errors.Is(err, errRelaySendQueueFull) {
			r.droppedQueue.Add(1)
		}
	}
}
