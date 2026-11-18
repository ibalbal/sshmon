package server

import (
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

var wsUpgrader = websocket.Upgrader{
	ReadBufferSize:  32 * 1024,
	WriteBufferSize: 32 * 1024,
	CheckOrigin: func(r *http.Request) bool {
		return true
	},
}

type signalConn struct {
	nodeID    string
	userID    string
	ws        *websocket.Conn
	sendCh    chan proto.SignalEnvelope
	closeCh   chan struct{}
	closeOnce sync.Once
}

func newSignalConn(nodeID, userID string, ws *websocket.Conn) *signalConn {
	return &signalConn{
		nodeID:  nodeID,
		userID:  userID,
		ws:      ws,
		sendCh:  make(chan proto.SignalEnvelope, 128),
		closeCh: make(chan struct{}),
	}
}

func (c *signalConn) Send(env proto.SignalEnvelope) bool {
	select {
	case <-c.closeCh:
		return false
	default:
	}
	select {
	case c.sendCh <- env:
		return true
	case <-c.closeCh:
		return false
	default:
		return false
	}
}

func (c *signalConn) writePump() {
	defer c.Close()
	for {
		select {
		case <-c.closeCh:
			return
		case env := <-c.sendCh:
			_ = c.ws.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if err := c.ws.WriteJSON(env); err != nil {
				return
			}
		}
	}
}

func (c *signalConn) Close() {
	c.closeOnce.Do(func() {
		close(c.closeCh)
		_ = c.ws.Close()
	})
}

// SignalHub manages active /ws/signal WebSocket connections per nodeId.
type SignalHub struct {
	srv   *Server
	mu    sync.RWMutex
	conns map[string]*signalConn
}

func newSignalHub(srv *Server) *SignalHub {
	return &SignalHub{
		srv:   srv,
		conns: make(map[string]*signalConn),
	}
}

func (h *SignalHub) IsOnline(nodeID string) bool {
	h.mu.RLock()
	_, ok := h.conns[nodeID]
	h.mu.RUnlock()
	return ok
}

func (h *SignalHub) OnlineCount() int {
	h.mu.RLock()
	n := len(h.conns)
	h.mu.RUnlock()
	return n
}

func (h *SignalHub) SendToNode(nodeID string, env proto.SignalEnvelope) bool {
	h.mu.RLock()
	c := h.conns[nodeID]
	h.mu.RUnlock()
	if c == nil {
		return false
	}
	return c.Send(env)
}

func (h *SignalHub) DisconnectNode(nodeID string) {
	h.mu.Lock()
	c := h.conns[nodeID]
	delete(h.conns, nodeID)
	h.mu.Unlock()
	if c != nil {
		c.Close()
	}
}

func (h *SignalHub) DisconnectUserNodes(userID string) {
	var toClose []*signalConn
	h.mu.Lock()
	for id, c := range h.conns {
		if c.userID == userID {
			toClose = append(toClose, c)
			delete(h.conns, id)
		}
	}
	h.mu.Unlock()
	for _, c := range toClose {
		c.Close()
	}
}

func (h *SignalHub) CloseAll() {
	var toClose []*signalConn
	h.mu.Lock()
	for id, c := range h.conns {
		toClose = append(toClose, c)
		delete(h.conns, id)
	}
	h.mu.Unlock()
	for _, c := range toClose {
		c.Close()
	}
}

func (h *SignalHub) ServeWS(w http.ResponseWriter, r *http.Request) {
	user, err := h.srv.authenticateRequest(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, err.Error())
		return
	}
	nodeID := strings.TrimSpace(r.URL.Query().Get("nodeId"))
	if nodeID == "" {
		writeError(w, http.StatusBadRequest, "missing nodeId query parameter")
		return
	}

	var node NodeModel
	if err := h.srv.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID {
		writeError(w, http.StatusForbidden, "node does not belong to authenticated user")
		return
	}

	ws, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(256 * 1024)

	sc := newSignalConn(nodeID, user.ID, ws)

	now := time.Now().UTC()
	// Enqueue initial peers_snapshot BEFORE publishing sc into h.conns so peers_snapshot
	// is strictly guaranteed to be the first message delivered on the WebSocket.
	peers := h.srv.buildAuthorizedNodesForUser(user.ID, nodeID)
	sc.Send(proto.SignalEnvelope{
		Type:      "peers_snapshot",
		ToNodeID:  nodeID,
		Peers:     peers,
		Timestamp: now.Unix(),
	})

	h.mu.Lock()
	prev := h.conns[nodeID]
	h.conns[nodeID] = sc
	h.mu.Unlock()
	if prev != nil {
		prev.Close()
	}

	go sc.writePump()

	_ = h.srv.db.Model(&NodeModel{}).Where("id = ?", nodeID).Updates(map[string]any{
		"online":       true,
		"last_seen_at": now,
	}).Error

	// Notify authorized peers that this node is now online.
	h.srv.broadcastPeerUpdate(nodeID)

	defer func() {
		sc.Close()
		var wasCurrent bool
		h.mu.Lock()
		if h.conns[nodeID] == sc {
			delete(h.conns, nodeID)
			wasCurrent = true
		}
		h.mu.Unlock()
		if wasCurrent {
			discTime := time.Now().UTC()
			_ = h.srv.db.Model(&NodeModel{}).Where("id = ?", nodeID).Updates(map[string]any{
				"online":       false,
				"last_seen_at": discTime,
			}).Error
			h.srv.broadcastPeerUpdate(nodeID)
		}
	}()

	for {
		var env proto.SignalEnvelope
		if err := ws.ReadJSON(&env); err != nil {
			return
		}
		h.handleEnvelope(sc, env)
	}
}

func (h *SignalHub) handleEnvelope(sc *signalConn, env proto.SignalEnvelope) {
	now := time.Now().UTC()
	switch env.Type {
	case "ping":
		_ = h.srv.db.Model(&NodeModel{}).Where("id = ?", sc.nodeID).Update("last_seen_at", now).Error
		sc.Send(proto.SignalEnvelope{
			Type:      "pong",
			ToNodeID:  sc.nodeID,
			Timestamp: now.Unix(),
		})

	case "hello":
		var node NodeModel
		if err := h.srv.db.First(&node, "id = ?", sc.nodeID).Error; err != nil {
			return
		}
		if env.NATType != "" {
			node.NATType = string(env.NATType)
		}
		if env.Endpoints != nil {
			node.SetEndpoints(env.Endpoints)
		}
		if env.LANSubnets != nil {
			node.SetLANSubnets(env.LANSubnets)
		}
		node.Online = true
		node.LastSeenAt = now
		node.UpdatedAt = now
		_ = h.srv.db.Save(&node).Error

		h.srv.broadcastPeerUpdate(sc.nodeID)

	case "punch_request":
		targetNodeID := strings.TrimSpace(env.ToNodeID)
		if targetNodeID == "" || targetNodeID == sc.nodeID {
			return
		}
		h.handlePunchRequest(sc, targetNodeID, now)
	}
}

func (h *SignalHub) handlePunchRequest(sc *signalConn, targetNodeID string, now time.Time) {
	authorized, _ := h.srv.checkNodePairAuth(sc.nodeID, targetNodeID, now)
	if !authorized {
		return
	}

	var fromNode, toNode NodeModel
	if err := h.srv.db.First(&fromNode, "id = ?", sc.nodeID).Error; err != nil {
		return
	}
	if err := h.srv.db.First(&toNode, "id = ?", targetNodeID).Error; err != nil {
		return
	}

	var fromOwner, toOwner UserModel
	if err := h.srv.db.First(&fromOwner, "id = ?", fromNode.OwnerUserID).Error; err != nil || fromOwner.Disabled {
		return
	}
	if err := h.srv.db.First(&toOwner, "id = ?", toNode.OwnerUserID).Error; err != nil || toOwner.Disabled {
		return
	}

	infoToForFrom := h.srv.buildPeerNodeInfoForViewer(&toNode, toOwner.Username, fromOwner.ID, now)
	infoFromForTo := h.srv.buildPeerNodeInfoForViewer(&fromNode, fromOwner.Username, toOwner.ID, now)

	// Send punch_start simultaneously to BOTH fromNodeId and toNodeId.
	envForFrom := proto.SignalEnvelope{
		Type:       "punch_start",
		FromNodeID: toNode.ID,
		ToNodeID:   fromNode.ID,
		NATType:    infoToForFrom.NATType,
		Endpoints:  infoToForFrom.Endpoints,
		LANSubnets: infoToForFrom.LANSubnets,
		Node:       &infoToForFrom,
		Timestamp:  now.Unix(),
	}
	envForTo := proto.SignalEnvelope{
		Type:       "punch_start",
		FromNodeID: fromNode.ID,
		ToNodeID:   toNode.ID,
		NATType:    infoFromForTo.NATType,
		Endpoints:  infoFromForTo.Endpoints,
		LANSubnets: infoFromForTo.LANSubnets,
		Node:       &infoFromForTo,
		Timestamp:  now.Unix(),
	}

	sc.Send(envForFrom)
	h.SendToNode(toNode.ID, envForTo)
}
