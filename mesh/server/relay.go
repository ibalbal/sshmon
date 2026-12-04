package server

import (
	"context"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/time/rate"
)

const relayNodeIDHeaderLen = 36

type relayConn struct {
	nodeID  string
	userID  string
	ws      *websocket.Conn
	writeMu sync.Mutex
	closed  bool
}

func (c *relayConn) SendBinary(frame []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed {
		return websocket.ErrCloseSent
	}
	_ = c.ws.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return c.ws.WriteMessage(websocket.BinaryMessage, frame)
}

func (c *relayConn) Close() {
	c.writeMu.Lock()
	if !c.closed {
		c.closed = true
		_ = c.ws.Close()
	}
	c.writeMu.Unlock()
}

type cachedPairAuth struct {
	expiresAt time.Time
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

	authMu    sync.RWMutex
	authCache map[string]cachedPairAuth

	limMu    sync.Mutex
	limiters map[string]*userRateLimiter

	activeSessions atomic.Int64
	bytesForwarded atomic.Int64
}

func newRelayHub(srv *Server) *RelayHub {
	return &RelayHub{
		srv:       srv,
		conns:     make(map[string]*relayConn),
		authCache: make(map[string]cachedPairAuth),
		limiters:  make(map[string]*userRateLimiter),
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

// InvalidateAuthCache clears cached authorization decisions immediately (called on grant/share revoke, etc.).
func (r *RelayHub) InvalidateAuthCache() {
	r.authMu.Lock()
	clear(r.authCache)
	r.authMu.Unlock()
}

func (r *RelayHub) UpdateUserLimiter(userID string, kbpsCap int) {
	r.limMu.Lock()
	r.limiters[userID] = buildUserLimiter(kbpsCap)
	r.limMu.Unlock()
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

func (r *RelayHub) getLimiter(userID string, defaultKbps int) *rate.Limiter {
	r.limMu.Lock()
	defer r.limMu.Unlock()
	ul, ok := r.limiters[userID]
	if !ok || ul.kbpsCap != defaultKbps {
		ul = buildUserLimiter(defaultKbps)
		r.limiters[userID] = ul
	}
	return ul.lim
}

func canonicalPairKey(a, b string) string {
	if a < b {
		return a + "|" + b
	}
	return b + "|" + a
}

func (r *RelayHub) isAuthorizedFast(nodeA, nodeB string, now time.Time) bool {
	if nodeA == "" || nodeB == "" || nodeA == nodeB {
		return false
	}
	key := canonicalPairKey(nodeA, nodeB)
	r.authMu.RLock()
	entry, ok := r.authCache[key]
	r.authMu.RUnlock()
	if ok && now.Before(entry.expiresAt) {
		return true
	}

	okAuth, until := r.srv.checkNodePairAuth(nodeA, nodeB, now)
	if !okAuth {
		if ok {
			r.authMu.Lock()
			delete(r.authCache, key)
			r.authMu.Unlock()
		}
		return false
	}
	r.authMu.Lock()
	r.authCache[key] = cachedPairAuth{expiresAt: until}
	r.authMu.Unlock()
	return true
}

func (r *RelayHub) DisconnectNode(nodeID string) {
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

// ForwardFromUDP delivers a packet originated on stateless UDP relay into a destination peer's /relay WebSocket.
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
	if err := destConn.SendBinary(outFrame); err == nil {
		r.bytesForwarded.Add(int64(len(payload)))
		return true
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

	rc := &relayConn{
		nodeID: selfNodeID,
		userID: user.ID,
		ws:     ws,
	}

	_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
	ws.SetPongHandler(func(string) error {
		_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
		return nil
	})
	ws.SetPingHandler(func(appData string) error {
		_ = ws.SetReadDeadline(time.Now().Add(90 * time.Second))
		rc.writeMu.Lock()
		defer rc.writeMu.Unlock()
		if rc.closed {
			return websocket.ErrCloseSent
		}
		return ws.WriteControl(websocket.PongMessage, []byte(appData), time.Now().Add(5*time.Second))
	})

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
	doneCh := make(chan struct{})

	go func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-doneCh:
				return
			case <-ticker.C:
				rc.writeMu.Lock()
				closed := rc.closed
				var perr error
				if !closed {
					perr = ws.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second))
				}
				rc.writeMu.Unlock()
				if closed || perr != nil {
					rc.Close()
					return
				}
			}
		}
	}()

	defer func() {
		close(doneCh)
		r.activeSessions.Add(-1)
		rc.Close()
		r.mu.Lock()
		if r.conns[selfNodeID] == rc {
			delete(r.conns, selfNodeID)
		}
		r.mu.Unlock()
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

		if lim := r.getLimiter(user.ID, kbpsCap); lim != nil {
			ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
			waitErr := lim.WaitN(ctx, len(payload))
			cancel()
			if waitErr != nil {
				continue
			}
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

		if err := destConn.SendBinary(outFrame); err == nil {
			r.bytesForwarded.Add(int64(len(payload)))
		}
	}
}
