package server

import (
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

func (h *SignalHub) newUpgrader() websocket.Upgrader {
	return websocket.Upgrader{
		ReadBufferSize:  32 * 1024,
		WriteBufferSize: 32 * 1024,
		CheckOrigin: func(r *http.Request) bool {
			pubURL := ""
			var allowed []string
			if h.srv != nil {
				pubURL = h.srv.getSettings().PublicServerURL
				allowed = h.srv.cfg.AllowedOrigins
			}
			return IsAllowedBrowserOrigin(r, pubURL, allowed...)
		},
	}
}

type signalApprovalDecisionEnvelope struct {
	Type      string                 `json:"type"`
	ToNodeID  string                 `json:"toNodeId"`
	CommandID string                 `json:"commandId"`
	Decision  ApprovalCommandPayload `json:"decision"`
	Timestamp int64                  `json:"timestamp"`
}

type signalConn struct {
	nodeID    string
	userID    string
	ws        *websocket.Conn
	sendCh    chan any
	closeCh   chan struct{}
	closeOnce sync.Once

	metaMu           sync.Mutex
	nodeName         string
	allowHostMetrics bool
	pendingApproval  bool
	lastMetricsRate  int
}

func newSignalConn(nodeID, userID, nodeName string, allowHostMetrics bool, pendingApproval bool, ws *websocket.Conn) *signalConn {
	return &signalConn{
		nodeID:           nodeID,
		userID:           userID,
		ws:               ws,
		sendCh:           make(chan any, 128),
		closeCh:          make(chan struct{}),
		nodeName:         nodeName,
		allowHostMetrics: allowHostMetrics,
		pendingApproval:  pendingApproval,
		lastMetricsRate:  idleSyncIntervalSeconds,
	}
}

func (c *signalConn) getNodeName() string {
	c.metaMu.Lock()
	name := c.nodeName
	c.metaMu.Unlock()
	return name
}

func (c *signalConn) isAllowHostMetrics() bool {
	c.metaMu.Lock()
	ok := c.allowHostMetrics
	c.metaMu.Unlock()
	return ok
}

func (c *signalConn) updateMeta(name string, allowMetrics bool) {
	c.metaMu.Lock()
	if name != "" {
		c.nodeName = name
	}
	c.allowHostMetrics = allowMetrics
	c.metaMu.Unlock()
}

func (c *signalConn) isPendingApproval() bool {
	c.metaMu.Lock()
	pending := c.pendingApproval
	c.metaMu.Unlock()
	return pending
}

func (c *signalConn) setPendingApproval(pending bool) {
	c.metaMu.Lock()
	c.pendingApproval = pending
	c.metaMu.Unlock()
}

func (c *signalConn) setMetricsRateIfChanged(rate int) bool {
	if rate <= 0 {
		return false
	}
	c.metaMu.Lock()
	changed := c.lastMetricsRate != rate
	if changed {
		c.lastMetricsRate = rate
	}
	c.metaMu.Unlock()
	return changed
}

func (c *signalConn) Send(env proto.SignalEnvelope) bool {
	return c.SendRaw(env)
}

func (c *signalConn) SendRaw(msg any) bool {
	select {
	case <-c.closeCh:
		return false
	default:
	}
	select {
	case c.sendCh <- msg:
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

type cachedPunchNode struct {
	node          NodeModel
	ownerUsername string
	ownerDisabled bool
	expiresAt     time.Time
}

// SignalHub manages active /ws/signal WebSocket connections per nodeId.
type SignalHub struct {
	srv          *Server
	mu           sync.RWMutex
	conns        map[string]*signalConn
	punchCacheMu sync.RWMutex
	punchCache   map[string]cachedPunchNode
}

func newSignalHub(srv *Server) *SignalHub {
	return &SignalHub{
		srv:        srv,
		conns:      make(map[string]*signalConn),
		punchCache: make(map[string]cachedPunchNode),
	}
}

func (h *SignalHub) invalidatePunchCache(nodeID string) {
	h.punchCacheMu.Lock()
	delete(h.punchCache, nodeID)
	h.punchCacheMu.Unlock()
}

func (h *SignalHub) loadPunchNodeFast(nodeID string, now time.Time) (NodeModel, string, bool) {
	h.punchCacheMu.RLock()
	entry, ok := h.punchCache[nodeID]
	h.punchCacheMu.RUnlock()
	if ok && now.Before(entry.expiresAt) {
		return entry.node, entry.ownerUsername, !entry.ownerDisabled
	}

	var node NodeModel
	if err := h.srv.db.First(&node, "id = ?", nodeID).Error; err != nil {
		return NodeModel{}, "", false
	}
	var owner UserModel
	if err := h.srv.db.First(&owner, "id = ?", node.OwnerUserID).Error; err != nil {
		return NodeModel{}, "", false
	}

	h.punchCacheMu.Lock()
	h.punchCache[nodeID] = cachedPunchNode{
		node:          node,
		ownerUsername: owner.Username,
		ownerDisabled: owner.Disabled,
		expiresAt:     now.Add(5 * time.Second),
	}
	h.punchCacheMu.Unlock()
	return node, owner.Username, !owner.Disabled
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

// SendApprovalDecision pushes a signed approval decision envelope to an online approved node
// strictly belonging to userID (preventing cross-account WS frame injection).
func (h *SignalHub) SendApprovalDecision(userID, nodeID, commandID string, decision ApprovalCommandPayload, now time.Time) bool {
	if strings.TrimSpace(userID) == "" || strings.TrimSpace(nodeID) == "" {
		return false
	}
	h.mu.RLock()
	c := h.conns[nodeID]
	h.mu.RUnlock()
	if c == nil || c.userID != userID || c.isPendingApproval() {
		return false
	}
	return c.SendRaw(signalApprovalDecisionEnvelope{
		Type:      "approval_decision",
		ToNodeID:  nodeID,
		CommandID: commandID,
		Decision:  decision,
		Timestamp: now.UTC().Unix(),
	})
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

func (h *SignalHub) UpdateNodeMeta(nodeID string, name string, allowMetrics bool) {
	h.mu.RLock()
	c := h.conns[nodeID]
	h.mu.RUnlock()
	if c != nil {
		c.updateMeta(name, allowMetrics)
	}
}

func (h *SignalHub) SetNodePendingApproval(nodeID string, pending bool) {
	h.mu.RLock()
	c := h.conns[nodeID]
	h.mu.RUnlock()
	if c != nil {
		c.setPendingApproval(pending)
	}
}

func (h *SignalHub) NotifyNodeMetricsRate(nodeID string, intervalSec int) {
	h.mu.RLock()
	c := h.conns[nodeID]
	h.mu.RUnlock()
	if c != nil && c.setMetricsRateIfChanged(intervalSec) {
		c.Send(proto.SignalEnvelope{
			Type:            "metrics_rate",
			ToNodeID:        c.nodeID,
			IntervalSeconds: intervalSec,
		})
	}
}

func (h *SignalHub) NotifyUserMetricsRate(userID string, intervalSec int) {
	h.mu.RLock()
	var targets []*signalConn
	for _, c := range h.conns {
		if c.userID == userID {
			targets = append(targets, c)
		}
	}
	h.mu.RUnlock()

	for _, c := range targets {
		if c.setMetricsRateIfChanged(intervalSec) {
			c.Send(proto.SignalEnvelope{
				Type:            "metrics_rate",
				ToNodeID:        c.nodeID,
				IntervalSeconds: intervalSec,
			})
		}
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

	upgrader := h.newUpgrader()
	ws, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(256 * 1024)

	sc := newSignalConn(nodeID, user.ID, node.Name, node.AllowHostMetrics, node.PendingApproval, ws)

	now := time.Now().UTC()
	// Enqueue initial peers_snapshot BEFORE publishing sc into h.conns so peers_snapshot
	// is strictly guaranteed to be the first message delivered on the WebSocket.
	sc.Send(h.srv.buildPeersSnapshotEnvelope(nodeID, user.ID, node.PendingApproval, now))

	if h.srv.snapshots != nil {
		if recRate := h.srv.snapshots.RecommendedIntervalSeconds(user.ID, now); sc.setMetricsRateIfChanged(recRate) {
			sc.Send(proto.SignalEnvelope{
				Type:            "metrics_rate",
				ToNodeID:        nodeID,
				IntervalSeconds: recRate,
			})
		}
	}

	h.mu.Lock()
	prev := h.conns[nodeID]
	h.conns[nodeID] = sc
	h.mu.Unlock()
	if prev != nil {
		prev.Close()
	}

	// Flush unacked inbox commands AFTER publishing sc & closing prev (so no concurrent
	// decision is dropped into prev) and BEFORE starting writePump (keeping peers_snapshot first).
	if !node.PendingApproval {
		h.srv.flushNodeInboxToWS(user.ID, nodeID, sc, now)
	}

	go sc.writePump()

	_ = h.srv.db.Model(&NodeModel{}).Where("id = ?", nodeID).Updates(map[string]any{
		"online":       true,
		"last_seen_at": now,
	}).Error

	if h.srv.alerts != nil {
		h.srv.alerts.OnNodeConnected(user.ID, nodeID, node.Name, now)
	}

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
			if h.srv.snapshots != nil {
				h.srv.snapshots.MarkNodeDisconnected(user.ID, nodeID, discTime)
			}
			if h.srv.alerts != nil {
				h.srv.alerts.OnNodeDisconnected(user.ID, nodeID, sc.getNodeName(), discTime)
			}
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
		var udpRelayPort int
		var udpRelayToken string
		var relayRegions []proto.RelayRegion
		if !sc.isPendingApproval() {
			relayRegions = h.srv.EffectiveRelayRegions()
			udpRelayPort = h.srv.UDPRelayPort()
			if udpRelayPort == 0 && len(relayRegions) > 0 {
				udpRelayPort = relayRegions[0].UDPRelayPort
			}
			if udpRelayPort > 0 || len(relayRegions) > 0 {
				udpRelayToken = h.srv.IssueUDPRelayToken(sc.nodeID, now)
			}
		}
		sc.Send(proto.SignalEnvelope{
			Type:          "pong",
			ToNodeID:      sc.nodeID,
			UDPRelayPort:  udpRelayPort,
			UDPRelayToken: udpRelayToken,
			RelayRegions:  relayRegions,
			Timestamp:     now.Unix(),
		})

	case "metrics":
		// Strictly zero DB reads and zero DB writes for live metrics!
		if env.Metrics != nil && sc.isAllowHostMetrics() && h.srv.snapshots != nil {
			snap := h.srv.snapshots.UpsertNodeMetrics(sc.userID, sc.nodeID, sc.getNodeName(), *env.Metrics, now)
			if h.srv.alerts != nil {
				h.srv.alerts.IngestSnapshot(sc.userID, snap, now)
			}
		}
		if h.srv.snapshots != nil {
			desired := h.srv.snapshots.RecommendedIntervalSeconds(sc.userID, now)
			if sc.setMetricsRateIfChanged(desired) {
				sc.Send(proto.SignalEnvelope{
					Type:            "metrics_rate",
					ToNodeID:        sc.nodeID,
					IntervalSeconds: desired,
				})
			}
		}

	case "hello":
		var node NodeModel
		if err := h.srv.db.First(&node, "id = ?", sc.nodeID).Error; err != nil {
			return
		}
		if env.NATType != "" {
			node.NATType = string(env.NATType)
		}
		if hr := strings.TrimSpace(env.HomeRelayID); hr != "" && len(hr) <= 64 {
			node.HomeRelayID = hr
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
		h.invalidatePunchCache(sc.nodeID)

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
	authorized := false
	if h.srv.relay != nil {
		authorized = h.srv.relay.isAuthorizedFast(sc.nodeID, targetNodeID, now)
	} else {
		authorized, _ = h.srv.checkNodePairAuth(sc.nodeID, targetNodeID, now)
	}
	if !authorized {
		return
	}

	fromNode, fromUsername, fromOK := h.loadPunchNodeFast(sc.nodeID, now)
	if !fromOK {
		return
	}
	toNode, toUsername, toOK := h.loadPunchNodeFast(targetNodeID, now)
	if !toOK {
		return
	}

	infoToForFrom := h.srv.buildPeerNodeInfoForViewer(&toNode, toUsername, fromNode.OwnerUserID, now)
	infoFromForTo := h.srv.buildPeerNodeInfoForViewer(&fromNode, fromUsername, toNode.OwnerUserID, now)

	// Send punch_start simultaneously to BOTH fromNodeId and toNodeId.
	envForFrom := proto.SignalEnvelope{
		Type:        "punch_start",
		FromNodeID:  toNode.ID,
		ToNodeID:    fromNode.ID,
		NATType:     infoToForFrom.NATType,
		HomeRelayID: infoToForFrom.HomeRelayID,
		Endpoints:   infoToForFrom.Endpoints,
		LANSubnets:  infoToForFrom.LANSubnets,
		Node:        &infoToForFrom,
		Timestamp:   now.Unix(),
	}
	envForTo := proto.SignalEnvelope{
		Type:        "punch_start",
		FromNodeID:  fromNode.ID,
		ToNodeID:    toNode.ID,
		NATType:     infoFromForTo.NATType,
		HomeRelayID: infoFromForTo.HomeRelayID,
		Endpoints:   infoFromForTo.Endpoints,
		LANSubnets:  infoFromForTo.LANSubnets,
		Node:        &infoFromForTo,
		Timestamp:   now.Unix(),
	}

	sc.Send(envForFrom)
	h.SendToNode(toNode.ID, envForTo)
}
