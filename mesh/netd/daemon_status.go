package netd

import (
	"net"
	"os"
	"slices"
	"sort"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// publishDaemonStatusChange notifies clients that the shared control status has
// changed. Embedded daemons publish to the host's service, which owns the epoch.
func (d *Daemon) publishDaemonStatusChange() {
	if d != nil && d.Service != nil {
		d.Service.PublishDaemonStatus()
	}
}

func (d *Daemon) updatePeerLinkMeta(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, lastErr string) bool {
	var updatedAt time.Time
	if rttMillis > 0 {
		updatedAt = time.Now()
	}
	return d.updatePeerLinkMetaAt(peerID, link, remoteAddr, rttMillis, updatedAt, lastErr)
}

func (d *Daemon) updatePeerLinkMetaAt(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, rttUpdatedAt time.Time, lastErr string) bool {
	d.stateMu.Lock()
	meta, ok := d.peerMeta[peerID]
	if !ok {
		meta = &peerRuntimeMeta{}
		d.peerMeta[peerID] = meta
	}
	previous := *meta
	if link != "" {
		meta.linkType = link
	}
	if remoteAddr != "" {
		meta.remoteAddr = remoteAddr
	}
	if rttMillis >= 0 {
		meta.rttMillis = rttMillis
		if !rttUpdatedAt.IsZero() && (meta.rttUpdatedAt.IsZero() || rttUpdatedAt.After(meta.rttUpdatedAt)) {
			meta.rttUpdatedAt = rttUpdatedAt
		}
	}
	meta.lastError = lastErr
	_, known := d.peers[peerID]
	changed := previous != *meta
	d.stateMu.Unlock()
	if known && changed {
		d.publishDaemonStatusChange()
		return true
	}
	return false
}

// ActivePeerLink returns the active LinkType for peerID (inspecting live QUIC connections first).
func (d *Daemon) ActivePeerLink(peerID string) (proto.LinkType, string) {
	d.connMu.Lock()
	if entry, ok := d.activeConns[peerID]; ok && entry.conn.Context().Err() == nil && !entry.draining.Load() {
		lt, ra := entry.linkType, entry.remoteAddr
		d.connMu.Unlock()
		return lt, ra
	}
	d.connMu.Unlock()

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if meta, ok := d.peerMeta[peerID]; ok && meta.linkType != "" {
		return meta.linkType, meta.remoteAddr
	}
	return proto.LinkDisconnected, ""
}

func (d *Daemon) GetPeerStatus(peerID string) proto.PeerRuntimeStatus {
	lt, ra := d.ActivePeerLink(peerID)
	var udpAddr *net.UDPAddr
	var udpRTT time.Duration
	var udpPongAt time.Time
	var hasUDP bool
	if d.magicsock != nil {
		udpAddr, udpRTT, udpPongAt, _, hasUDP = d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration)
	}

	d.stateMu.RLock()
	node := d.peers[peerID]
	conflict := d.peerKeyConflict[peerID]
	var rtt int64
	var rttUpdatedAt time.Time
	var lastErr string
	if meta, ok := d.peerMeta[peerID]; ok {
		rtt = meta.rttMillis
		rttUpdatedAt = meta.rttUpdatedAt
		lastErr = meta.lastError
		if ra == "" {
			ra = meta.remoteAddr
		}
	}
	d.stateMu.RUnlock()

	if hasUDP && udpRTT > 0 && !udpPongAt.IsZero() {
		matchesLink := lt == proto.LinkDisconnected ||
			(lt == proto.LinkDirect && (ra == "" || udpAddr == nil || ra == udpAddr.String()))
		if matchesLink && (rtt <= 0 || udpPongAt.After(rttUpdatedAt)) {
			ms := udpRTT.Milliseconds()
			if ms == 0 {
				ms = 1
			}
			rtt = ms
			rttUpdatedAt = udpPongAt
		}
	}
	if conflict && lastErr == "" {
		lastErr = "检测到节点公钥指纹变更，已锁定阻断"
	}
	var rttUpdatedAtMs int64
	if !rttUpdatedAt.IsZero() {
		rttUpdatedAtMs = rttUpdatedAt.UnixMilli()
	}
	return proto.PeerRuntimeStatus{
		Node:         node,
		LinkType:     lt,
		RTTMillis:    rtt,
		RTTUpdatedAt: rttUpdatedAtMs,
		RemoteAddr:   ra,
		LastError:    lastErr,
		KeyConflict:  conflict,
	}
}

func (d *Daemon) BuildStatus() proto.DaemonStatus {
	d.stateMu.RLock()
	selfID := d.identity.NodeID
	selfPub := d.identity.PublicKey
	selfPol := cloneSelfPolicy(d.identity.SelfPolicy)
	selfNAT := d.selfNAT
	netPrefs := d.netPrefs
	loggedIn := d.session.LoggedIn
	serverURL := d.session.ServerURL
	var userCopy *proto.UserInfo
	if d.session.User != nil {
		u := *d.session.User
		userCopy = &u
	}
	peerIDs := make([]string, 0, len(d.peers))
	for pid := range d.peers {
		peerIDs = append(peerIDs, pid)
	}
	myShares := append([]proto.ShareCodeInfo{}, d.myShares...)
	recGrants := append([]proto.ShareGrantInfo{}, d.receivedGrants...)
	homeRelayID := d.homeRelayID
	relayRegions := append([]proto.RelayRegion(nil), d.relayRegions...)
	d.stateMu.RUnlock()

	if homeRelayID == "" && d.magicsock != nil {
		homeRelayID = d.magicsock.HomeRelayID()
	}

	sort.Strings(peerIDs)
	peerStatuses := make([]proto.PeerRuntimeStatus, 0, len(peerIDs))
	for _, pid := range peerIDs {
		peerStatuses = append(peerStatuses, d.GetPeerStatus(pid))
	}

	portMapStatus := "disabled"
	if d.portMapper != nil {
		portMapStatus = d.portMapper.StatusString()
	}
	udpRelayActive := d.magicsock != nil && d.magicsock.IsUDPRelayActive()

	return proto.DaemonStatus{
		Running:         true,
		Hibernated:      d.hibernated.Load(),
		Version:         DaemonVersion,
		PID:             os.Getpid(),
		LoggedIn:        loggedIn,
		ServerURL:       serverURL,
		SignalConnected: d.signalConnected.Load(),
		SelfNodeID:      selfID,
		SelfPublicKey:   selfPub,
		SelfNATType:     selfNAT,
		SelfPolicy:      selfPol,
		NetPrefs:        netPrefs,
		PortMapStatus:   portMapStatus,
		UDPRelayActive:  udpRelayActive,
		HomeRelayID:     homeRelayID,
		RelayRegions:    relayRegions,
		LocalForwards:   d.ListLocalForwards(""),
		User:            userCopy,
		Peers:           peerStatuses,
		MyShares:        myShares,
		ReceivedGrants:  recGrants,
	}
}

// GetHomeRelayID returns the node's lowest-RTT regional relay identifier.
func (d *Daemon) GetHomeRelayID() string {
	d.stateMu.RLock()
	id := d.homeRelayID
	d.stateMu.RUnlock()
	if id == "" && d.magicsock != nil {
		id = d.magicsock.HomeRelayID()
	}
	return id
}

func (d *Daemon) onHomeRelayChanged(regionID string, _ time.Duration) {
	regionID = strings.TrimSpace(regionID)
	if regionID == "" {
		return
	}
	d.stateMu.Lock()
	changed := d.homeRelayID != regionID
	d.homeRelayID = regionID
	selfID := d.identity.NodeID
	nat := d.selfNAT
	eps := append([]proto.CandidateEndpoint(nil), d.selfEndpoints...)
	subnets := append([]string(nil), d.selfLANSubnets...)
	d.stateMu.Unlock()

	if changed {
		d.publishDaemonStatusChange()
	}
	if changed && d.signalConnected.Load() {
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:        "hello",
			FromNodeID:  selfID,
			NATType:     nat,
			HomeRelayID: regionID,
			Endpoints:   eps,
			LANSubnets:  subnets,
			Timestamp:   time.Now().Unix(),
		})
	}
}

// setSignalConnected publishes only actual signaling transitions.
func (d *Daemon) setSignalConnected(connected bool) {
	if d.signalConnected.Swap(connected) != connected {
		d.publishDaemonStatusChange()
	}
}

// updateStatusUserLocked updates the publicly visible account data after token refresh.
func (d *Daemon) updateStatusUserLocked(user proto.UserInfo) bool {
	if user.ID == "" || (d.session.User != nil && *d.session.User == user) {
		return false
	}
	d.session.User = &user
	return true
}

// updateStatusRelayRegions applies the optional regions in a signaling message.
func (d *Daemon) updateStatusRelayRegions(regions []proto.RelayRegion) (string, []proto.RelayRegion) {
	d.stateMu.Lock()
	changed := len(regions) > 0 && !slices.Equal(d.relayRegions, regions)
	if changed {
		d.relayRegions = slices.Clone(regions)
	}
	server, current := d.session.ServerURL, slices.Clone(d.relayRegions)
	d.stateMu.Unlock()
	if changed {
		d.publishDaemonStatusChange()
	}
	return server, current
}
func (d *Daemon) onDirectReady(peerID string, addr *net.UDPAddr, rtt time.Duration) {
	if addr == nil {
		return
	}
	usesAux := false
	if d.magicsock != nil {
		if best, _, _, pinnedAux, ok := d.magicsock.VerifiedUDPPath(peerID, directPathFreshDuration); ok && udpAddrEqual(best, addr) {
			usesAux = pinnedAux
		}
	}

	d.connMu.Lock()
	cur := d.activeConns[peerID]
	curLive := cur != nil && cur.conn.Context().Err() == nil && !cur.draining.Load()
	matchesActiveDirect := curLive && cur.linkType == proto.LinkDirect && (cur.remoteUDP == nil || udpAddrEqual(cur.remoteUDP, addr))
	needUpgrade := shouldUpgradeExistingConn(cur, addr, usesAux)
	d.connMu.Unlock()

	if rtt > 0 {
		ms := rtt.Milliseconds()
		if ms == 0 {
			ms = 1
		}
		now := time.Now()
		d.stateMu.Lock()
		meta, ok := d.peerMeta[peerID]
		if !ok {
			meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
			d.peerMeta[peerID] = meta
		}
		if !curLive || matchesActiveDirect || meta.rttMillis == 0 {
			meta.rttMillis = ms
			meta.rttUpdatedAt = now
		}
		d.stateMu.Unlock()
	}

	d.publishDaemonStatusChange()
	if needUpgrade {
		go d.tryUpgradeToDirect(d.ctx, peerID, addr)
	}
}
