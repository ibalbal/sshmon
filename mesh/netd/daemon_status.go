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

func (d *Daemon) updatePeerLinkMeta(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, lastErr string) {
	var updatedAt time.Time
	if rttMillis > 0 {
		updatedAt = time.Now()
	}
	d.updatePeerLinkMetaAt(peerID, link, remoteAddr, rttMillis, updatedAt, lastErr)
}

func (d *Daemon) updatePeerLinkMetaAt(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, rttUpdatedAt time.Time, lastErr string) {
	d.updateState(func(tx *stateTx) {
		tx.SetPeerLink(peerID, link, remoteAddr)
		if rttMillis >= 0 {
			tx.SetPeerRTT(peerID, rttMillis, rttUpdatedAt)
		}
		tx.SetPeerError(peerID, lastErr)
	})
}

// ActivePeerLink returns the active LinkType for peerID (inspecting live QUIC connections first).
func (d *Daemon) ActivePeerLink(peerID string) (proto.LinkType, string) {
	link, addr, _ := d.peerLink(peerID)
	return link, addr
}

func (d *Daemon) peerLink(peerID string) (proto.LinkType, string, bool) {
	d.connMu.Lock()
	if entry, ok := d.activeConns[peerID]; ok && entry.conn.Context().Err() == nil && !entry.draining.Load() {
		lt, ra := entry.linkType, entry.remoteAddr
		d.connMu.Unlock()
		return lt, ra, true
	}
	d.connMu.Unlock()

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if meta, ok := d.peerMeta[peerID]; ok && meta.linkType != "" {
		return meta.linkType, meta.remoteAddr, false
	}
	return proto.LinkDisconnected, "", false
}

func (d *Daemon) GetPeerStatus(peerID string) proto.PeerRuntimeStatus {
	lt, ra, active := d.peerLink(peerID)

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

	if d.magicsock != nil {
		addr, udpRTT, observedAt := d.magicsock.LastDirectRTT(peerID)
		matchesLink := !active || (lt == proto.LinkDirect && (ra == "" || addr == nil || ra == addr.String()))
		if udpRTT > 0 && (matchesLink || rtt == 0) && (rtt <= 0 || observedAt.After(rttUpdatedAt)) {
			rtt = directRTTMillis(int64(udpRTT))
			rttUpdatedAt = observedAt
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
	var selfID string
	var nat proto.NATType
	var eps []proto.CandidateEndpoint
	var subnets []string
	d.updateState(func(tx *stateTx) {
		if d.homeRelayID == regionID {
			return
		}
		tx.SetHomeRelay(regionID)
		if regionID != "" && d.signalConnected.Load() {
			selfID, nat = d.identity.NodeID, d.selfNAT
			eps = slices.Clone(d.selfEndpoints)
			subnets = slices.Clone(d.selfLANSubnets)
		}
	})
	if selfID != "" {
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

// updateStatusRelayRegions applies the optional regions in a signaling message.
func (d *Daemon) updateStatusRelayRegions(regions []proto.RelayRegion) (string, []proto.RelayRegion) {
	var server string
	var current []proto.RelayRegion
	d.updateState(func(tx *stateTx) {
		if len(regions) > 0 {
			tx.SetRelayRegions(regions)
		}
		server, current = d.session.ServerURL, slices.Clone(d.relayRegions)
	})
	return server, current
}

func (d *Daemon) onDirectReady(peerID string, addr *net.UDPAddr, _ time.Duration) {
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
	needUpgrade := shouldUpgradeExistingConn(cur, addr, usesAux)
	d.connMu.Unlock()

	if needUpgrade {
		go d.tryUpgradeToDirect(d.ctx, peerID, addr)
	}
}
