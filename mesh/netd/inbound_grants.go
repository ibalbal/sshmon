package netd

import (
	"context"
	"net/http"
	"reflect"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// A grant ID by itself is insufficient when consuming a directory snapshot.
// Match the grant, share and target from the validated ticket.
type grantStreamKey struct {
	grantID string
	shareID string
	nodeID  string
}

func ticketGrantKey(payload *proto.GrantTicketPayload) grantStreamKey {
	return grantStreamKey{payload.GrantID, payload.ShareCodeID, payload.TargetNodeID}
}

type activeGrantStream struct {
	id   uint64
	key  grantStreamKey
	deny func(proto.PeerDenial)

	expiresAt time.Time
	timer     *time.Timer
}

// givenGrantExpiry uses the owner account's existing /api/v1/shares data.
// The signed ticket's own expiry is a separate credential deadline.
func (d *Daemon) givenGrantExpiry(payload *proto.GrantTicketPayload) *time.Time {
	d.aclMu.Lock()
	expiry, ok := d.givenGrantExpiries[ticketGrantKey(payload)]
	d.aclMu.Unlock()
	if !ok || expiry.IsZero() {
		return nil
	}
	return &expiry
}

func (d *Daemon) syncGivenGrants(selfID string, records []proto.ShareGrantInfo) {
	expiries := make(map[grantStreamKey]time.Time)
	for _, record := range records {
		if record.NodeID == selfID && record.ID != "" {
			var expiry time.Time
			if record.ExpiresAt != nil {
				expiry = record.ExpiresAt.UTC()
			}
			expiries[grantStreamKey{record.ID, record.ShareCodeID, record.NodeID}] = expiry
		}
	}
	d.aclMu.Lock()
	if selfID == "" {
		d.givenGrantRefreshAfter = time.Time{}
	}
	for _, stream := range d.grantStreams {
		if _, present := expiries[stream.key]; !present && stream.key.nodeID == selfID {
			if known, ok := d.givenGrantExpiries[stream.key]; ok {
				expiries[stream.key] = known
			}
		}
		d.setGrantStreamExpiryLocked(stream, expiries[stream.key])
	}
	d.givenGrantExpiries = expiries
	d.aclMu.Unlock()
}

func (d *Daemon) registerGrantStream(payload *proto.GrantTicketPayload, deny func(proto.PeerDenial)) (*activeGrantStream, error) {
	key := ticketGrantKey(payload)
	d.aclMu.Lock()
	stream, err := d.registerGrantStreamLocked(key, payload.MaxSessions, deny)
	d.aclMu.Unlock()
	if err == nil {
		d.maybeRefreshSharesDirectory()
	}
	return stream, err
}

func (d *Daemon) registerGrantStreamLocked(key grantStreamKey, maxSessions int, deny func(proto.PeerDenial)) (*activeGrantStream, error) {
	now := time.Now()
	if denial, revoked := d.grantRevocationLocked(key.grantID, key.shareID, now.Unix()); revoked {
		return nil, denial
	}
	expiry := d.givenGrantExpiries[key]
	if !expiry.IsZero() && !now.Before(expiry) {
		return nil, expiredGrant(expiry)
	}
	if maxSessions > 0 && key.grantID != "" {
		active := 0
		for _, stream := range d.grantStreams {
			if stream.key.grantID == key.grantID {
				active++
			}
		}
		if active >= maxSessions {
			return nil, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	}
	d.nextStreamSeq++
	stream := &activeGrantStream{id: d.nextStreamSeq, key: key, deny: deny}
	if d.grantStreams == nil {
		d.grantStreams = make(map[uint64]*activeGrantStream)
	}
	d.grantStreams[stream.id] = stream
	d.setGrantStreamExpiryLocked(stream, expiry)
	return stream, nil
}

func (d *Daemon) setGrantStreamExpiryLocked(stream *activeGrantStream, expiry time.Time) {
	if stream.expiresAt.Equal(expiry) {
		return
	}
	if stream.timer != nil {
		stream.timer.Stop()
		stream.timer = nil
	}
	stream.expiresAt = expiry
	if !expiry.IsZero() {
		// Capture this timer so rescheduling, including A -> B -> A, retires the
		// previous callback even if its goroutine has already started.
		var timer *time.Timer
		timer = time.AfterFunc(time.Until(expiry), func() {
			d.aclMu.Lock()
			if d.grantStreams[stream.id] != stream || stream.timer != timer {
				d.aclMu.Unlock()
				return
			}
			d.removeGrantStreamLocked(stream.id)
			d.aclMu.Unlock()
			if stream.deny != nil {
				stream.deny(expiredGrant(expiry))
			}
		})
		stream.timer = timer
	}
}

func expiredGrant(expiry time.Time) proto.PeerDenial {
	return proto.PeerDenial{DenyReason: proto.DenyExpired, DenyDetail: proto.DenyDetail{ExpiresAt: &expiry}}
}

func (d *Daemon) unregisterGrantStream(id uint64) {
	d.aclMu.Lock()
	d.removeGrantStreamLocked(id)
	d.aclMu.Unlock()
}

func (d *Daemon) removeGrantStreamLocked(id uint64) {
	if stream := d.grantStreams[id]; stream != nil && stream.timer != nil {
		stream.timer.Stop()
	}
	delete(d.grantStreams, id)
}

func (d *Daemon) grantRevocationLocked(grantID, shareID string, nowUnix int64) (proto.PeerDenial, bool) {
	var revoked bool
	var revokedAt int64
	observe := func(entry persistedRevocationEntry, ok bool) {
		if !ok || (entry.ExpiresAt != 0 && nowUnix > entry.ExpiresAt) {
			return
		}
		revoked = true
		if entry.RevokedAt > 0 && (revokedAt == 0 || entry.RevokedAt < revokedAt) {
			revokedAt = entry.RevokedAt
		}
	}
	if grantID != "" {
		entry, ok := d.revokedGrants[grantID]
		observe(entry, ok)
	}
	if shareID != "" {
		entry, ok := d.revokedShares[shareID]
		observe(entry, ok)
	}
	denial := proto.PeerDenial{DenyReason: proto.DenyRevoked}
	if revokedAt > 0 {
		at := time.Unix(revokedAt, 0).UTC()
		denial.RevokedAt = &at
	}
	return denial, revoked
}

type inboundRevocation struct {
	id        string
	revokedAt int64 // 0 when a signaling snapshot did not supply a timestamp
	expiresAt int64 // retention horizon for replay protection
}

// RevokeGrantOrShare records revocation locally and closes its streams and sessions.
func (d *Daemon) RevokeGrantOrShare(grantID, shareID string) int {
	now := time.Now()
	return d.revokeGrantOrShareAt(grantID, shareID, now.Unix(), proto.RevocationExpiryUnix(now, nil))
}

func (d *Daemon) revokeGrantOrShareWithExpiry(grantID, shareID string, expiresAt int64) int {
	return d.revokeGrantOrShareAt(grantID, shareID, time.Now().Unix(), expiresAt)
}

func (d *Daemon) revokeGrantOrShareAt(grantID, shareID string, revokedAt, expiresAt int64) int {
	grantID = strings.TrimSpace(grantID)
	shareID = strings.TrimSpace(shareID)
	count := d.applyGrantRevocations(
		[]inboundRevocation{{grantID, revokedAt, expiresAt}},
		[]inboundRevocation{{shareID, revokedAt, expiresAt}},
	)
	if grantID != "" {
		d.stateMu.Lock()
		changed := false
		for id, peer := range d.peers {
			if peer.IsSharedWithMe && peer.GrantID == grantID {
				delete(d.peers, id)
				changed = true
				d.removePeerKeyIndexLocked(id)
			}
		}
		d.stateMu.Unlock()
		if changed {
			d.publishDaemonStatusChange()
		}
	}
	return count
}

// ReconcileRevocations applies the bounded snapshots sent over signaling. These
// identify revoked grants and shares, but omit their original timestamps.
func (d *Daemon) ReconcileRevocations(grants, shares []proto.RevocationRecord) {
	convert := func(records []proto.RevocationRecord) []inboundRevocation {
		out := make([]inboundRevocation, 0, len(records))
		for _, record := range records {
			out = append(out, inboundRevocation{id: record.ID, expiresAt: record.ExpiresAt})
		}
		return out
	}
	d.applyGrantRevocations(convert(grants), convert(shares))
}

func (d *Daemon) applyGrantRevocations(grants, shares []inboundRevocation) int {
	nowUnix := time.Now().Unix()
	d.aclMu.Lock()
	if d.revokedGrants == nil {
		d.revokedGrants = make(map[string]persistedRevocationEntry)
	}
	if d.revokedShares == nil {
		d.revokedShares = make(map[string]persistedRevocationEntry)
	}
	grantIDs, changedGrants := mergeInboundRevocations(d.revokedGrants, grants, nowUnix)
	shareIDs, changedShares := mergeInboundRevocations(d.revokedShares, shares, nowUnix)
	var denials []inboundDenial
	for id, stream := range d.grantStreams {
		if denial, revoked := d.grantRevocationLocked(stream.key.grantID, stream.key.shareID, nowUnix); revoked {
			denials = append(denials, inboundDenial{stream.deny, denial})
			d.removeGrantStreamLocked(id)
		}
	}
	// The live callbacks must see revocations even when the bounded persisted
	// store drops some records during a large reconciliation.
	changedGrants = pruneRevocationMapLocked(d.revokedGrants, nowUnix, maxPersistedRevokedEntries) || changedGrants
	changedShares = pruneRevocationMapLocked(d.revokedShares, nowUnix, maxPersistedRevokedEntries) || changedShares
	d.aclMu.Unlock()

	dispatchInboundDenials(denials)
	for _, id := range grantIDs {
		d.revokeGrantSessions(id, "")
	}
	for _, id := range shareIDs {
		d.revokeGrantSessions("", id)
	}
	if changedGrants || changedShares {
		d.persistRevocations()
	}
	return len(denials)
}

func mergeInboundRevocations(entries map[string]persistedRevocationEntry, records []inboundRevocation, nowUnix int64) ([]string, bool) {
	var ids []string
	changed := false
	for _, record := range records {
		if id := strings.TrimSpace(record.id); id != "" {
			if record.expiresAt == 0 || nowUnix <= record.expiresAt {
				ids = append(ids, id)
			}
			changed = mergeRevocationEntryWithTimestampLocked(entries, id, record.revokedAt, nowUnix, record.expiresAt, true) || changed
		}
	}
	return ids, changed
}

func (d *Daemon) revokeGrantSessions(grantID, shareID string) {
	if d.ptyManager != nil {
		d.ptyManager.RevokeByGrantOrShare(grantID, shareID)
	}
	if d.resumableManager != nil {
		d.resumableManager.RevokeByGrantOrShare(grantID, shareID)
	}
}

func (d *Daemon) reconcileShareRevocations(selfID string, grants []proto.ShareGrantInfo, shares []proto.ShareCodeInfo) {
	knownRevocation := func(id string, revokedAt time.Time, expiresAt *time.Time) inboundRevocation {
		return inboundRevocation{id, revokedAt.Unix(), proto.RevocationExpiryUnix(revokedAt, expiresAt)}
	}
	var revokedGrants, revokedShares []inboundRevocation
	for _, grant := range grants {
		if grant.NodeID == selfID && grant.RevokedAt != nil {
			revokedGrants = append(revokedGrants, knownRevocation(grant.ID, *grant.RevokedAt, grant.ExpiresAt))
		}
	}
	for _, share := range shares {
		if share.NodeID == selfID && share.RevokedAt != nil {
			revokedShares = append(revokedShares, knownRevocation(share.ID, *share.RevokedAt, share.ExpiresAt))
		}
	}
	if len(revokedGrants) > 0 || len(revokedShares) > 0 {
		d.applyGrantRevocations(revokedGrants, revokedShares)
	}
}

func (d *Daemon) refreshSharesDirectory(ctx context.Context) error {
	d.stateMu.RLock()
	session := d.session
	d.stateMu.RUnlock()
	var snapshot struct {
		Created        []proto.ShareCodeInfo  `json:"created"`
		GrantsGiven    []proto.ShareGrantInfo `json:"grantsGiven"`
		GrantsReceived []proto.ShareGrantInfo `json:"grantsReceived"`
	}
	if _, err := d.doAuthedServerJSON(ctx, http.MethodGet, "/api/v1/shares", nil, &snapshot); err != nil {
		return err
	}
	selfID := d.SelfNodeID()
	d.stateMu.Lock()
	if d.session != session {
		d.stateMu.Unlock()
		return nil
	}
	changed := !reflect.DeepEqual(d.myShares, snapshot.Created) || !reflect.DeepEqual(d.receivedGrants, snapshot.GrantsReceived)
	d.myShares = snapshot.Created
	d.receivedGrants = snapshot.GrantsReceived
	d.stateMu.Unlock()
	if changed {
		d.publishDaemonStatusChange()
	}
	// Report a revocation before scheduling timers for records that also have
	// an elapsed expiry.
	d.reconcileShareRevocations(selfID, snapshot.GrantsGiven, snapshot.Created)
	d.syncGivenGrants(selfID, snapshot.GrantsGiven)
	return nil
}

// A redemption does not push the new GrantsGiven record to the target daemon.
// Fetch its existing share directory when a verified active grant is absent
// from the snapshot. Offline authorization still uses the signed ticket.
func (d *Daemon) maybeRefreshSharesDirectory() {
	if d.ctx == nil || !d.signalConnected.Load() {
		return
	}
	d.aclMu.Lock()
	if time.Now().Before(d.givenGrantRefreshAfter) {
		d.aclMu.Unlock()
		return
	}
	var missing bool
	for _, stream := range d.grantStreams {
		if _, known := d.givenGrantExpiries[stream.key]; !known && stream.key.grantID != "" {
			missing = true
			break
		}
	}
	if missing {
		d.givenGrantRefreshAfter = time.Now().Add(grantTicketRefreshErrCooldown)
	}
	d.aclMu.Unlock()
	if missing {
		go func() {
			ctx, cancel := context.WithTimeout(d.ctx, 5*time.Second)
			defer cancel()
			_ = d.refreshSharesDirectory(ctx)
		}()
	}
}
