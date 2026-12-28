package netd

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"errors"
	"strings"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

func (d *Daemon) resolvePTYCallerIdentity(
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
) ptyhost.Caller {
	localID := d.localPTYCallerIdentity()
	id := ptyhost.Caller{
		Pub:              callerPub,
		HostDeviceName:   localID.DeviceName,
		ClientInstanceID: strings.TrimSpace(req.ClientInstanceID),
		DeviceName:       strings.TrimSpace(req.DeviceName),
	}
	if ticketPayload != nil {
		id.IsGuest = true
		id.OwnerUserID = cmp.Or(strings.TrimSpace(ticketPayload.OwnerUserID), localID.UserID)
		id.GrantID = strings.TrimSpace(ticketPayload.GrantID)
		id.ShareID = strings.TrimSpace(ticketPayload.ShareCodeID)
		id.UserID = strings.TrimSpace(ticketPayload.GranteeUserID)
		id.MaxSessions = ticketPayload.MaxSessions
		id.GrantExpiresAt = ticketPayload.ExpiresAt
		id.ShareLabel, id.ShareExpiresAt, _ = d.ptyShareInfo(ticketPayload)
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

// Read the directory deadlines. The PTY host also applies the signed ticket
// deadline, even when the directory has not arrived yet.
func (d *Daemon) ptyShareInfo(ticket *proto.GrantTicketPayload) (string, *time.Time, bool) {
	expiry := d.givenGrantExpiry(ticket)
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	for _, share := range d.myShares {
		if share.ID == ticket.ShareCodeID && share.NodeID == ticket.TargetNodeID {
			if share.ExpiresAt != nil && (expiry == nil || share.ExpiresAt.Before(*expiry)) {
				at := share.ExpiresAt.UTC()
				expiry = &at
			}
			return share.Note, expiry, true
		}
	}
	return "", expiry, false
}

// A verified ticket can start a shell before the owner's share directory
// arrives. Wait for that snapshot independently of the opening stream.
func (d *Daemon) trackPTYShare(sess *ptyhost.Session, ticket *proto.GrantTicketPayload) {
	if ticket == nil {
		return
	}
	var changed <-chan struct{}
	if d.Service != nil {
		changed = d.Service.DaemonStatusChanged()
	}
	label, expiry, found := d.ptyShareInfo(ticket)
	sess.UpdateShare(label, expiry)
	if (found && expiry != nil) || changed == nil {
		return
	}
	key := proto.GrantTicketPayload{GrantID: ticket.GrantID, ShareCodeID: ticket.ShareCodeID, TargetNodeID: ticket.TargetNodeID}
	go func() {
		for changed != nil {
			select {
			case <-sess.Done():
				return
			case <-changed:
			}
			changed = d.Service.DaemonStatusChanged()
			label, expiry, found := d.ptyShareInfo(&key)
			sess.UpdateShare(label, expiry)
			if found && expiry != nil {
				return
			}
		}
	}()
}

func (d *Daemon) serveInboundPTY(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	routeKind proto.RouteKind,
) {
	sessionID := ptyhost.SanitizeSessionID(req.SessionID)
	if !bs.validateInboundPTYOpen(req, sessionID) {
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
		bs.rejectOpen(err, routeKind)
		return
	}
	if ctx.Err() != nil {
		if !resumed {
			d.ptyManager.TerminateIfMatch(sessionID, sess)
		}
		_ = bs.Close()
		return
	}
	if !resumed {
		d.trackPTYShare(sess, ticketPayload)
	}
	opened := false
	_, attachErr := sess.AttachStream(ctx, bs, caller, req, resumed, ptyhost.AttachmentHooks{
		Open: func(resp proto.StreamOpenResponse) error {
			resp.RouteKind = routeKind
			err := bs.respond(resp)
			opened = err == nil && resp.OK
			return err
		},
	})
	if attachErr != nil && !resumed && !opened {
		d.ptyManager.TerminateIfMatch(sessionID, sess)
	}
}

// Validate all three PTY stream headers before acknowledging a control
// stream, disclosing capabilities, or touching the session inventory.
func (bs *inboundPeerWire) validateInboundPTYOpen(req proto.StreamOpenRequest, sessionID string) bool {
	reject := func(message string) bool {
		bs.rejectOpen(peerStreamProtocolError{code: proto.StreamOpenInvalidRequest, message: message}, bs.routeKind)
		return false
	}
	local := proto.PeerControlProtocolHandshake("netd", DaemonVersion)
	remote := proto.ProtocolHandshake{ProtocolVersion: req.ControlProtocol, MinProtocolVersion: local.MinProtocolVersion}
	if proto.EvaluateHandshake(local, remote) == proto.UpgradeRequired {
		// Upgrade targets are relative to the caller receiving the response.
		upgrade := &proto.Upgrade{Target: "localNetd", RequiredVersion: local.MinProtocolVersion}
		if req.ControlProtocol != "" {
			order, err := proto.CompareProtocolVersions(req.ControlProtocol, local.ProtocolVersion)
			if err != nil {
				return reject("invalid controlProtocol")
			}
			if order > 0 {
				upgrade.Target, upgrade.RequiredVersion = "peerNetd", req.ControlProtocol
			}
		}
		defer bs.Close()
		if err := bs.respond(proto.StreamOpenResponse{
			ErrorCode: proto.StreamOpenUpgradeRequired, Upgrade: upgrade, Error: "control protocol upgrade required",
		}); err != nil {
			bs.abort()
		}
		return false
	}
	if req.Kind != proto.StreamPeerPTY {
		return true
	}
	if sessionID == "" {
		return reject("valid sessionId is required")
	}
	if strings.TrimSpace(req.ClientInstanceID) == "" {
		return reject(ptyhost.ErrClientInstanceIDRequired.Error())
	}
	switch req.AttachMode {
	case proto.PTYAttachAttach:
		return true
	case proto.PTYAttachObserve, proto.PTYAttachTakeover:
		if req.ControlLease != "" {
			return reject("controlLease is only valid for attachMode attach")
		}
		return true
	case proto.PTYAttachCreate:
		if req.ControlLease != "" {
			return reject("controlLease is invalid for attachMode create")
		}
		if err := ptyhost.ValidateLabels(req.Labels); err != nil {
			return reject(err.Error())
		}
		if req.ResumeOffset != 0 {
			return reject("resumeOffset is invalid for attachMode create")
		}
		return true
	default:
		return reject("valid attachMode is required")
	}
}

func (d *Daemon) openInboundPTY(sessionID string, caller ptyhost.Caller, req proto.StreamOpenRequest) (*ptyhost.Session, bool, error) {
	if req.AttachMode != proto.PTYAttachCreate {
		session, terminated := d.ptyManager.LookupForResume(sessionID)
		if terminated {
			return nil, false, peerStreamProtocolError{code: proto.StreamOpenSessionTerminated, message: "peer PTY session terminated"}
		}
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
		Name:              req.Name,
		Labels:            req.Labels,
		RingCapacityBytes: req.RingCapacityBytes,
	})
	var limit ptyhost.SessionLimitError
	if errors.As(err, &limit) {
		return nil, false, peerStreamProtocolError{code: proto.StreamOpenMaxSessions, message: err.Error()}
	}
	return session, resumed, err
}

func (d *Daemon) serveInboundPTYCtrl(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	openReq proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	routeKind proto.RouteKind,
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
	if !bs.validateInboundPTYOpen(openReq, "") {
		return
	}
	if err := bs.respond(proto.StreamOpenResponse{OK: true, RouteKind: routeKind}); err != nil {
		return
	}

	caller := d.resolvePTYCallerIdentity(callerPub, openReq, ticketPayload)
	stop := context.AfterFunc(ctx, bs.abort)
	defer stop()
	d.runInboundPTYCtrl(ctx, bs, caller, ticketPayload)
}

func (d *Daemon) ptyControlExpiry(ticket *proto.GrantTicketPayload, now time.Time) (proto.PeerDenial, bool) {
	if ticket == nil {
		return proto.PeerDenial{}, false
	}
	_, expiry, _ := d.ptyShareInfo(ticket)
	if expiry == nil || now.Before(*expiry) {
		if ticket.ExpiresAt <= 0 || now.Unix() < ticket.ExpiresAt {
			return proto.PeerDenial{}, false
		}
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

		if ticketPayload != nil {
			caller.ShareLabel, caller.ShareExpiresAt, _ = d.ptyShareInfo(ticketPayload)
		}
		resp, createdSess := d.ptyManager.HandleCtrlRequestWithSession(caller, ctrlReq)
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
		if createdSess != nil {
			d.trackPTYShare(createdSess, ticketPayload)
		}
		if err := frame.WriteJSONLine(bs, resp); err != nil {
			return
		}
	}
}
