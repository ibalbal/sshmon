package netd

import (
	"maps"
	"reflect"
	"slices"
	"time"

	"sshmon/mesh/proto"
)

type stateTx struct {
	d            *Daemon
	changed      bool
	accountEvent bool
}

// updateState batches visible changes under stateMu and notifies readers after
// releasing the lock. A callback must not retain its transaction.
func (d *Daemon) updateState(fn func(tx *stateTx)) {
	var disconnect func()
	changed := func() bool {
		d.stateMu.Lock()
		defer d.stateMu.Unlock()
		// Reuse the transaction under the write lock rather than letting
		// the pointer passed to fn allocate on every update.
		d.stateWrite = stateTx{d: d}
		fn(&d.stateWrite)
		if d.stateWrite.accountEvent && d.Service != nil {
			disconnect = d.Service.AdvanceAccount(d.session.accountUserID())
		}
		return d.stateWrite.changed
	}()
	if disconnect != nil {
		disconnect()
	}
	if changed {
		d.publishDaemonStatusChange()
	}
}

// initialize runs before the daemon or its connection service is exposed.
func (tx *stateTx) initialize(identity *persistedIdentity, session *persistedSession, prefs proto.NetPreferences) {
	d := tx.d
	d.identity = identity
	d.session = session
	d.selfNAT = proto.NATUnknown
	d.netPrefs = prefs
	d.peers = make(map[string]proto.NodeInfo)
	d.peerMeta = make(map[string]*peerRuntimeMeta)
	d.peerKeyConflict = make(map[string]bool)
}

// initializeNetwork sets the status baseline discovered before startup completes.
func (tx *stateTx) initializeNetwork(hasIPv6 bool, endpoints []proto.CandidateEndpoint, subnets []string) {
	if hasIPv6 {
		tx.d.selfNAT = proto.NATPublicOrIPv6
	}
	tx.d.selfEndpoints = endpoints
	tx.d.selfLANSubnets = subnets
}

func (tx *stateTx) SetSelfPolicy(policy proto.NodeSelfPolicy) {
	if !reflect.DeepEqual(tx.d.identity.SelfPolicy, policy) {
		tx.d.identity.SelfPolicy = cloneSelfPolicy(policy)
		tx.changed = true
	}
}

func (tx *stateTx) SetSelfNodeID(id string) {
	if tx.d.identity.NodeID != id {
		tx.d.identity.NodeID = id
		tx.changed = true
	}
}

func (s *persistedSession) accountUserID() string {
	if s == nil || !s.LoggedIn || s.User == nil {
		return ""
	}
	return s.User.ID
}

func (tx *stateTx) SetSession(session *persistedSession) {
	// Even a new login to the same account replaces the old session.
	tx.accountEvent = true
	previous := tx.d.session
	tx.d.session = session
	if previous.LoggedIn != session.LoggedIn || previous.ServerURL != session.ServerURL ||
		!equalStatusUser(previous.User, session.User) {
		tx.changed = true
	}
}

func equalStatusUser(a, b *proto.UserInfo) bool {
	return a == b || (a != nil && b != nil && *a == *b)
}

// RefreshSession preserves the session's identity for in-flight directory reads.
func (tx *stateTx) RefreshSession(auth proto.AuthResponse) {
	session := tx.d.session
	session.AccessToken = auth.AccessToken
	if auth.RefreshToken != "" {
		session.RefreshToken = auth.RefreshToken
	}
	if auth.ExpiresAt > 0 {
		session.ExpiresAt = auth.ExpiresAt
	}
	if auth.ServerPublicKey != "" {
		session.ServerPublicKey = auth.ServerPublicKey
		if key, err := DecodeEd25519PublicKey(auth.ServerPublicKey); err == nil {
			tx.d.serverPubKey = key
		}
	}
	if auth.User.ID != "" && !equalStatusUser(session.User, &auth.User) {
		if session.accountUserID() != auth.User.ID {
			tx.accountEvent = true
		}
		user := auth.User
		session.User = &user
		tx.changed = true
	}
}

func (tx *stateTx) SetSelfNAT(nat proto.NATType) {
	if tx.d.selfNAT != nat {
		tx.d.selfNAT = nat
		tx.changed = true
	}
}

func (tx *stateTx) SetHomeRelay(id string) {
	if tx.d.homeRelayID != id {
		tx.d.homeRelayID = id
		tx.changed = true
	}
}

func (tx *stateTx) SetRelayRegions(regions []proto.RelayRegion) {
	if !slices.Equal(tx.d.relayRegions, regions) {
		tx.d.relayRegions = slices.Clone(regions)
		tx.changed = true
	}
}

func (tx *stateTx) SetNetPrefs(prefs proto.NetPreferences) {
	if !reflect.DeepEqual(tx.d.netPrefs, prefs) {
		prefs.PublicSTUNServers = slices.Clone(prefs.PublicSTUNServers)
		tx.d.netPrefs = prefs
		tx.changed = true
	}
}

func equalPeer(a, b proto.NodeInfo) bool {
	return reflect.DeepEqual(a, b)
}

func (tx *stateTx) SetPeer(peer proto.NodeInfo) {
	if previous, exists := tx.d.peers[peer.ID]; !exists || !equalPeer(previous, peer) {
		tx.d.peers[peer.ID] = peer
		tx.changed = true
	}
}

func (tx *stateTx) DeletePeer(id string) {
	if _, exists := tx.d.peers[id]; exists {
		delete(tx.d.peers, id)
		tx.changed = true
	}
}

func (tx *stateTx) ReplacePeers(peers map[string]proto.NodeInfo) {
	if !maps.EqualFunc(tx.d.peers, peers, equalPeer) {
		tx.d.peers = peers
		tx.changed = true
	}
}

// ResetPeerDiagnostics is used with a directory reset.
func (tx *stateTx) ResetPeerDiagnostics() {
	for id := range tx.d.peers {
		tx.DeletePeerDiagnostics(id)
	}
	clear(tx.d.peerMeta)
	clear(tx.d.peerKeyConflict)
}

func (tx *stateTx) DeletePeerDiagnostics(id string) {
	meta := tx.d.peerMeta[id]
	if tx.d.peerKeyConflict[id] || (meta != nil && (meta.rttMillis != 0 || !meta.rttUpdatedAt.IsZero() ||
		meta.remoteAddr != "" || meta.lastError != "" || (meta.linkType != "" && meta.linkType != linkDisconnected))) {
		tx.markKnownPeerChanged(id)
	}
	delete(tx.d.peerMeta, id)
	delete(tx.d.peerKeyConflict, id)
}

func (tx *stateTx) SetPeerKeyConflict(id string, conflict bool) {
	if tx.d.peerKeyConflict[id] != conflict {
		tx.d.peerKeyConflict[id] = conflict
		tx.markKnownPeerChanged(id)
	}
}

func (tx *stateTx) ensurePeerMeta(id string) *peerRuntimeMeta {
	meta := tx.d.peerMeta[id]
	if meta == nil {
		meta = &peerRuntimeMeta{linkType: linkDisconnected}
		tx.d.peerMeta[id] = meta
	}
	return meta
}

func (tx *stateTx) markKnownPeerChanged(id string) {
	if _, known := tx.d.peers[id]; known {
		tx.changed = true
	}
}

func (tx *stateTx) SetPeerLink(id string, link peerLinkType, addr string) {
	meta := tx.ensurePeerMeta(id)
	if link != "" && meta.linkType != link {
		meta.linkType = link
		tx.markKnownPeerChanged(id)
	}
	if addr != "" && meta.remoteAddr != addr {
		meta.remoteAddr = addr
		tx.markKnownPeerChanged(id)
	}
}

func (tx *stateTx) SetPeerRTT(id string, ms int64, at time.Time) {
	meta := tx.ensurePeerMeta(id)
	pathChanged := meta.rttLink != meta.linkType || meta.rttAddr != meta.remoteAddr
	// Cached discovery replies can predate a ping on this same path.
	if !pathChanged && !at.IsZero() && at.Before(meta.rttUpdatedAt) {
		return
	}
	changed := meta.rttMillis != ms || (ms > 0 && pathChanged)
	meta.rttMillis = ms
	meta.rttLink, meta.rttAddr = meta.linkType, meta.remoteAddr
	if !at.IsZero() && (pathChanged || at.After(meta.rttUpdatedAt)) {
		changed = changed || meta.rttUpdatedAt.IsZero() || meta.rttUpdatedAt.UnixMilli() != at.UnixMilli()
		meta.rttUpdatedAt = at
	}
	if changed {
		tx.markKnownPeerChanged(id)
	}
}

func (tx *stateTx) SetPeerError(id, lastError string) {
	meta := tx.ensurePeerMeta(id)
	if meta.lastError != lastError {
		meta.lastError = lastError
		tx.markKnownPeerChanged(id)
	}
}

// SetPeerLastPunch changes scheduling metadata, which is private to the daemon.
func (tx *stateTx) SetPeerLastPunch(id string, at time.Time) {
	tx.ensurePeerMeta(id).lastPunch = at
}

func (tx *stateTx) SetMyShares(shares []proto.ShareCodeInfo) {
	if !slices.EqualFunc(tx.d.myShares, shares, func(a, b proto.ShareCodeInfo) bool { return reflect.DeepEqual(a, b) }) {
		tx.d.myShares = shares
		tx.changed = true
	}
}

func (tx *stateTx) SetReceivedGrants(grants []proto.ShareGrantInfo) {
	if !slices.EqualFunc(tx.d.receivedGrants, grants, func(a, b proto.ShareGrantInfo) bool { return reflect.DeepEqual(a, b) }) {
		tx.d.receivedGrants = grants
		tx.changed = true
	}
}
