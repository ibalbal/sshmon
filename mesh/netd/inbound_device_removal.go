package netd

import (
	"crypto/ed25519"
	"reflect"

	"sshmon/mesh/proto"
)

type removedDirectoryPeer struct {
	id      string
	removed bool
	denials []inboundDenial
}

func (d *Daemon) isRemovedPeerKey(pub ed25519.PublicKey) bool {
	if len(pub) != ed25519.PublicKeySize {
		return false
	}
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.isRemovedPeerKeyLocked([ed25519.PublicKeySize]byte(pub))
}

func (d *Daemon) isRemovedPeerKeyLocked(key [ed25519.PublicKeySize]byte) bool {
	_, ok := d.removedPeerKeys[key]
	return ok
}

func (d *Daemon) isRemovedPeerID(id string) bool {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	_, ok := d.removedPeerIDs[id]
	return ok
}

func (d *Daemon) forgetRemovedPeerLocked(id string) {
	if key, ok := d.removedPeerIDs[id]; ok {
		delete(d.removedPeerIDs, id)
		if d.removedPeerKeys[key] == id {
			delete(d.removedPeerKeys, key)
		}
	}
	if pub := d.peerPubByID[id]; len(pub) == ed25519.PublicKeySize {
		delete(d.removedPeerKeys, [ed25519.PublicKeySize]byte(pub))
	}
}

func (d *Daemon) removeDeviceLocked(id string) []inboundDenial {
	var key [ed25519.PublicKeySize]byte
	pub := d.peerPubByID[id]
	if len(pub) != ed25519.PublicKeySize {
		pub, _ = DecodeEd25519PublicKey(d.knownPeerKeys[id])
	}
	if len(pub) == ed25519.PublicKeySize {
		key = [ed25519.PublicKeySize]byte(pub)
	}
	if d.removedPeerIDs == nil {
		d.removedPeerIDs = make(map[string][ed25519.PublicKeySize]byte)
		d.removedPeerKeys = make(map[[ed25519.PublicKeySize]byte]string)
	}
	d.removedPeerIDs[id] = key
	if len(pub) != ed25519.PublicKeySize {
		return nil
	}
	if current := d.peerIDByPubKey[key]; current != "" && current != id {
		// Re-registration can replace a retired node ID with the same device key.
		return nil
	}
	d.removedPeerKeys[key] = id
	var denials []inboundDenial
	for streamID, stream := range d.inboundPeerStreams {
		if stream.key == key {
			denials = append(denials, inboundDenial{stream.deny, proto.PeerDenial{DenyReason: proto.DenyDeviceRemoved}})
			delete(d.inboundPeerStreams, streamID)
		}
	}
	return denials
}

func (d *Daemon) removeAbsentPeersLocked(present map[string]bool, keepPending bool) []removedDirectoryPeer {
	var removals []removedDirectoryPeer
	for id, peer := range d.peers {
		if present[id] || (keepPending && peer.PendingApproval) {
			continue
		}
		// A vanished shared peer can mean a grant expired or was revoked. Only
		// an authoritative same-account directory entry identifies a device here.
		device := !peer.IsSharedWithMe && d.session != nil && d.session.User != nil && peer.OwnerUserID == d.session.User.ID
		removal := removedDirectoryPeer{id: id, removed: device}
		if device {
			removal.denials = d.removeDeviceLocked(id)
		}
		delete(d.peers, id)
		delete(d.peerMeta, id)
		delete(d.peerLatestKeys, id)
		delete(d.peerKeyConflict, id)
		d.removePeerKeyIndexLocked(id)
		removals = append(removals, removal)
	}
	return removals
}

func (d *Daemon) applyPeerRemovals(removals []removedDirectoryPeer) {
	var denials []inboundDenial
	for _, removal := range removals {
		denials = append(denials, removal.denials...)
	}
	dispatchInboundDenials(denials)
	for _, removal := range removals {
		d.retirePeerConnection(removal.id, removal.removed)
	}
}

func (d *Daemon) applyDirectoryPeers(nodes []proto.NodeInfo, keepPending bool) {
	selfID := d.SelfNodeID()
	var pinnedSnap map[string]string
	d.stateMu.Lock()
	present := make(map[string]bool, len(nodes))
	pinnedChanged, statusChanged := false, false
	for _, node := range nodes {
		if node.ID == "" || node.ID == selfID {
			continue
		}
		present[node.ID] = true
		previous, known := d.peers[node.ID]
		conflict := d.peerKeyConflict[node.ID]
		if d.applyTOFUAndStorePeerLocked(node) {
			pinnedChanged = true
		}
		statusChanged = statusChanged || !known || conflict != d.peerKeyConflict[node.ID] || !reflect.DeepEqual(previous, d.peers[node.ID])
	}
	removals := d.removeAbsentPeersLocked(present, keepPending)
	if pinnedChanged {
		pinnedSnap = copyStringMap(d.knownPeerKeys)
	}
	prewarmList := make([]proto.NodeInfo, 0, len(d.peers))
	for id, peer := range d.peers {
		if !d.peerKeyConflict[id] {
			prewarmList = append(prewarmList, peer)
		}
	}
	d.stateMu.Unlock()
	d.applyPeerRemovals(removals)
	if statusChanged || len(removals) != 0 {
		d.publishDaemonStatusChange()
	}
	if len(removals) > 0 && !keepPending {
		d.ticketRefreshMu.Lock()
		for _, removal := range removals {
			delete(d.ticketRefreshNextAt, removal.id)
		}
		d.ticketRefreshMu.Unlock()
	}
	if pinnedSnap != nil {
		_ = saveKnownPeerKeys(d.cfg.StateDir, pinnedSnap)
	}
	d.prewarmPeerDirectPaths(prewarmList)
}

func (d *Daemon) applySignalPeerSnapshot(env proto.SignalEnvelope) {
	srvURL, _ := d.updateStatusRelayRegions(env.RelayRegions)
	if d.magicsock != nil && ((env.UDPRelayPort > 0 && env.UDPRelayToken != "") || len(env.RelayRegions) > 0) {
		d.magicsock.ConfigureRelayRegionsAsync(srvURL, env.UDPRelayPort, env.UDPRelayToken, env.RelayRegions)
	}
	if len(env.RevokedGrants) > 0 || len(env.RevokedShares) > 0 {
		d.ReconcileRevocations(env.RevokedGrants, env.RevokedShares)
	}
	// Pending approvals are retained until the next HTTP directory snapshot.
	// The signaling snapshot deliberately omits them.
	d.applyDirectoryPeers(env.Peers, true)
}
