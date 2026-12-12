package netd

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"errors"
	"sshmon/mesh/frame"
	"sshmon/mesh/ptyhost"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

func (d *Daemon) resolvePTYCallerIdentity(
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
) ptyhost.Caller {
	id := ptyhost.Caller{
		Pub:              callerPub,
		ClientInstanceID: strings.TrimSpace(req.ClientInstanceID),
		DeviceName:       strings.TrimSpace(req.DeviceName),
	}
	if ticketPayload != nil {
		id.IsGuest = true
		id.GrantID = strings.TrimSpace(ticketPayload.GrantID)
		id.ShareID = strings.TrimSpace(ticketPayload.ShareCodeID)
		id.UserID = strings.TrimSpace(ticketPayload.GranteeUserID)
		id.MaxSessions = ticketPayload.MaxSessions
		id.GrantExpiresAt = ticketPayload.ExpiresAt
		if peer, ok := d.findAnyKnownPeerByPubKey(callerPub); ok {
			id.NodeID = peer.ID
			id.DeviceName = cmp.Or(strings.TrimSpace(id.DeviceName), strings.TrimSpace(peer.Name), strings.TrimSpace(peer.Hostname), strings.TrimSpace(peer.ID))
		}
		return id
	}
	if peer, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
		id.UserID = strings.TrimSpace(peer.OwnerUserID)
		id.NodeID = peer.ID
		id.DeviceName = cmp.Or(strings.TrimSpace(id.DeviceName), strings.TrimSpace(peer.Name), strings.TrimSpace(peer.Hostname), strings.TrimSpace(peer.ID))
	}
	return id
}

func (d *Daemon) serveInboundPTY(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	sessionID := ptyhost.SanitizeSessionID(req.SessionID)
	if err := validateInboundPTYOpen(req, sessionID); err != nil {
		bs.rejectOpen(err, linkType)
		return
	}
	caller := d.resolvePTYCallerIdentity(callerPub, req, ticketPayload)
	sess, resumed, err := d.openInboundPTY(sessionID, caller, req)
	if errors.Is(err, ptyhost.ErrCallerDenied) {
		if denial, expired := d.ptyControlExpiry(ticketPayload, time.Now()); expired {
			bs.deny(denial)
		} else {
			bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		}
		return
	}
	if err != nil {
		bs.rejectOpen(err, linkType)
		return
	}
	if ctx.Err() != nil {
		if !resumed {
			d.ptyManager.TerminateIfMatch(sessionID, sess)
		}
		_ = bs.Close()
		return
	}
	_, _ = sess.AttachStream(ctx, bs, caller, req, resumed, ptyhost.AttachmentHooks{
		Open: func(resp proto.StreamOpenResponse) error {
			resp.LinkType = linkType
			return bs.respond(resp)
		},
	})
}

func validateInboundPTYOpen(req proto.StreamOpenRequest, sessionID string) error {
	reject := func(message string) error {
		return peerStreamProtocolError{code: proto.StreamOpenInvalidRequest, message: message}
	}
	if sessionID == "" {
		return reject("valid sessionId is required")
	}
	if strings.TrimSpace(req.ClientInstanceID) == "" {
		return reject(ptyhost.ErrClientInstanceIDRequired.Error())
	}
	switch req.AttachMode {
	case proto.PTYAttachAttach, proto.PTYAttachObserve, proto.PTYAttachTakeover:
		return nil
	case proto.PTYAttachCreate:
		if req.ResumeOffset != 0 {
			return reject("resumeOffset is invalid for attachMode create")
		}
		return nil
	default:
		return reject("valid attachMode is required")
	}
}

func (d *Daemon) openInboundPTY(sessionID string, caller ptyhost.Caller, req proto.StreamOpenRequest) (*ptyhost.Session, bool, error) {
	if req.AttachMode != proto.PTYAttachCreate {
		session := d.ptyManager.Lookup(sessionID)
		if session == nil {
			return nil, false, peerStreamProtocolError{code: proto.StreamOpenSessionNotFound, message: "peer PTY session no longer exists"}
		}
		if err := session.AuthorizeCaller(caller); err != nil {
			return nil, false, err
		}
		return session, true, nil
	}
	session, resumed, err := d.ptyManager.GetOrCreate(sessionID, caller, ptyhost.CreateOptions{
		Cols: req.Cols,
		Rows: req.Rows,
		Spec: ptyhost.LaunchSpec{
			Cwd:     req.Cwd,
			Command: req.Command,
			Args:    req.Args,
			Env:     req.Env,
			Term:    ptyhost.SanitizeTerm(req.Term),
		},
		AttachMode:        proto.PTYAttachCreate,
		Labels:            req.Labels,
		RingCapacityBytes: req.RingCapacityBytes,
	})
	if err == nil && !resumed {
		d.noteActivePTYCount()
	}
	return session, resumed, err
}

func (d *Daemon) serveInboundPTYCtrl(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	openReq proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	defer bs.Close()

	if denial, expired := d.ptyControlExpiry(ticketPayload, time.Now()); expired {
		bs.deny(denial)
		return
	}
	if ctx.Err() != nil {
		_ = bs.Close()
		return
	}
	if err := bs.respond(proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		return
	}

	caller := d.resolvePTYCallerIdentity(callerPub, openReq, ticketPayload)
	stop := context.AfterFunc(ctx, bs.abort)
	defer stop()
	d.runInboundPTYCtrl(ctx, bs, caller, ticketPayload)
}

func (d *Daemon) ptyControlExpiry(ticket *proto.GrantTicketPayload, now time.Time) (proto.PeerDenial, bool) {
	if ticket == nil || ticket.ExpiresAt <= 0 || now.Unix() < ticket.ExpiresAt {
		return proto.PeerDenial{}, false
	}
	expiry := d.givenGrantExpiry(ticket)
	if expiry != nil && now.Before(*expiry) {
		expiry = nil
	}
	return proto.PeerDenial{DenyReason: proto.DenyExpired, DenyDetail: proto.DenyDetail{ExpiresAt: expiry}}, true
}

func (d *Daemon) runInboundPTYCtrl(ctx context.Context, bs *inboundPeerWire, caller ptyhost.Caller, ticketPayload *proto.GrantTicketPayload) {
	for ctx.Err() == nil {
		now := time.Now()
		deadline := now.Add(30 * time.Second)
		if ticketPayload != nil && ticketPayload.ExpiresAt > 0 {
			if expiry := time.Unix(ticketPayload.ExpiresAt, 0); expiry.Before(deadline) {
				deadline = expiry
			}
		}
		_ = bs.SetReadDeadline(deadline)
		var ctrlReq proto.PTYCtrlRequest
		err := frame.ReadJSONLine(bs.br, frame.MaxHeaderLine, &ctrlReq)
		if denial, expired := d.ptyControlExpiry(ticketPayload, time.Now()); expired {
			bs.deny(denial)
			return
		}
		if err != nil || ctx.Err() != nil {
			return
		}
		_ = bs.SetReadDeadline(time.Time{})

		resp, createdSess := d.ptyManager.HandleCtrlRequestWithSession(caller, ctrlReq)
		if resp.OK && strings.EqualFold(strings.TrimSpace(ctrlReq.Action), proto.PTYCtrlCreateSession) {
			d.noteActivePTYCount()
		}
		denial, expired := d.ptyControlExpiry(ticketPayload, time.Now())
		if ctx.Err() != nil || expired {
			if createdSess != nil {
				d.ptyManager.TerminateIfMatch(createdSess.ID(), createdSess)
			}
			if expired {
				bs.deny(denial)
			}
			return
		}
		if err := frame.WriteJSONLine(bs, resp); err != nil {
			return
		}
	}
}
