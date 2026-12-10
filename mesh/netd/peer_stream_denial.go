package netd

import (
	"errors"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/proto"
)

// peerStreamDenial recognizes transport denials without translating them into API errors.
// Transport recovery needs to preserve these failures for the connection-service hook.
func peerStreamDenial(err error) (proto.PeerDenial, bool) {
	var denial proto.PeerDenial
	if errors.As(err, &denial) {
		return denial, true
	}
	var ptr *proto.PeerDenial
	if errors.As(err, &ptr) && ptr != nil {
		return *ptr, true
	}
	var streamErr *quic.StreamError
	if errors.As(err, &streamErr) && streamErr.Remote {
		reason, ok := proto.DenyReasonFromStreamErrorCode(uint64(streamErr.ErrorCode))
		return proto.PeerDenial{DenyReason: reason}, ok
	}
	var appErr *quic.ApplicationError
	if errors.As(err, &appErr) {
		reason, _ := proto.DenyReasonFromStreamErrorCode(uint64(appErr.ErrorCode))
		// The local daemon also uses deviceRemoved when an authoritative
		// directory update retires an outbound connection.
		return proto.PeerDenial{DenyReason: reason}, reason == proto.DenyDeviceRemoved || (appErr.Remote && reason == proto.DenyUnidentified)
	}
	return denial, false
}

func isPeerStreamPolicyError(err error) bool {
	_, ok := peerStreamDenial(err)
	return ok
}

// peerGrantRef identifies the signed grant used to open an outbound stream.
// A QUIC reset provides only the reason. The grant ID lets the recipient look
// up available timestamps from an authoritative directory or signaling update.
type peerGrantRef struct {
	daemon           *Daemon
	grantID, shareID string
}

func (d *Daemon) peerGrantForStream(peerID, ticket string) peerGrantRef {
	if ticket == "" {
		return peerGrantRef{}
	}
	payload, err := proto.VerifyGrantTicket(ticket, d.GetServerPublicKey(), time.Now())
	if err != nil {
		var expired *proto.ExpiredGrantTicketError
		if !errors.As(err, &expired) {
			return peerGrantRef{}
		}
		payload = &expired.Payload
	}
	if payload.TargetNodeID != peerID {
		return peerGrantRef{}
	}
	return peerGrantRef{daemon: d, grantID: payload.GrantID, shareID: payload.ShareCodeID}
}

func (g peerGrantRef) detail(denial proto.PeerDenial) *proto.DenyDetail {
	switch denial.DenyReason {
	case proto.DenyExpired:
		when := denial.ExpiresAt
		if when == nil && g.daemon != nil {
			grant := g.daemon.receivedGrant("", g.grantID)
			if grant.ExpiresAt != nil && !time.Now().Before(*grant.ExpiresAt) {
				when = grant.ExpiresAt
			}
		}
		if when != nil {
			return &proto.DenyDetail{ExpiresAt: when}
		}
	case proto.DenyRevoked:
		when := denial.RevokedAt
		if when == nil && g.daemon != nil {
			g.daemon.aclMu.Lock()
			known, _ := g.daemon.grantRevocationLocked(g.grantID, g.shareID, time.Now().Unix())
			g.daemon.aclMu.Unlock()
			when = known.RevokedAt
			if when == nil {
				when = g.daemon.receivedGrant("", g.grantID).RevokedAt
			}
		}
		if when != nil {
			return &proto.DenyDetail{RevokedAt: when}
		}
	}
	return nil
}

func (g peerGrantRef) enrich(err error) error {
	denial, denied := peerStreamDenial(err)
	if !denied {
		return err
	}
	if detail := g.detail(denial); detail != nil {
		denial.DenyDetail = *detail
	}
	return denial
}

func (d *Daemon) receivedGrant(peerID, grantID string) proto.ShareGrantInfo {
	var newest proto.ShareGrantInfo
	if peerID == "" && grantID == "" {
		return newest
	}
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	for _, grant := range d.receivedGrants {
		if grantID != "" {
			if grant.ID == grantID {
				return grant
			}
		} else if grant.NodeID == peerID && (newest.ID == "" || grant.CreatedAt.After(newest.CreatedAt)) {
			newest = grant
		}
	}
	return newest
}

func (d *Daemon) directoryPeerDenial(peerID, grantID string) (proto.PeerDenial, bool) {
	if d.isRemovedPeerID(peerID) {
		return proto.PeerDenial{DenyReason: proto.DenyDeviceRemoved}, true
	}
	grant := d.receivedGrant(peerID, grantID)
	if grant.RevokedAt != nil {
		return proto.PeerDenial{DenyReason: proto.DenyRevoked, DenyDetail: proto.DenyDetail{RevokedAt: grant.RevokedAt}}, true
	}
	if grantID == "" {
		grantID = grant.ID
	}
	now := time.Now()
	d.aclMu.Lock()
	denial, revoked := d.grantRevocationLocked(grantID, grant.ShareCodeID, now.Unix())
	d.aclMu.Unlock()
	if revoked {
		return denial, true
	}
	if grant.ExpiresAt != nil && !now.Before(*grant.ExpiresAt) {
		return proto.PeerDenial{DenyReason: proto.DenyExpired, DenyDetail: proto.DenyDetail{ExpiresAt: grant.ExpiresAt}}, true
	}
	return proto.PeerDenial{}, false
}
