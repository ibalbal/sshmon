package netd

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type peerStreamOpenRejection string

func (e peerStreamOpenRejection) Error() string { return string(e) }

type peerStreamProtocolError struct {
	code    proto.StreamOpenErrorCode
	message string
}

func (e peerStreamProtocolError) Error() string {
	if e.message != "" {
		return e.message
	}
	return string(e.code)
}

func (d *Daemon) OpenPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (*trackedStream, proto.StreamOpenResponse, error) {
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	if isResumableStreamKind(req.Kind) && !req.Resumable {
		req.Resumable = true
		if ptyhost.SanitizeSessionID(req.SessionID) == "" {
			req.SessionID = newResumableSessionID()
		}
		leg, resp, err := d.openRawPeerStream(ctx, peerID, req)
		if err != nil {
			return nil, resp, err
		}
		if !resp.Resumable {
			return leg, resp, nil
		}
		cs := newResumableClientStream(d, strings.TrimSpace(peerID), req, leg, resp)
		return &trackedStream{
			resumable: cs,
			entry:     leg.entry,
		}, resp, nil
	}
	return d.openRawPeerStream(ctx, peerID, req)
}

func (d *Daemon) openRawPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (*trackedStream, proto.StreamOpenResponse, error) {
	peerID = strings.TrimSpace(peerID)
	peer, err := d.peerForStream(ctx, peerID, &req)
	if err != nil {
		return nil, proto.StreamOpenResponse{}, err
	}
	ts, err := d.dialPeerStream(ctx, peerID, peer, req)
	if err != nil {
		return nil, proto.StreamOpenResponse{}, err
	}
	ts.peerGrant = d.peerGrantForStream(peerID, req.GrantTicket)
	entry := ts.entry
	resp, err := exchangePeerStreamHeader(ctx, ts, req)
	if err != nil {
		if ctx.Err() == nil && !isPeerStreamPolicyError(err) {
			d.evictConnEntry(peerID, entry)
		}
		ts.CancelRead(0)
		_ = ts.Close()
		return nil, proto.StreamOpenResponse{}, ts.peerGrant.enrich(err)
	}

	// Always report the exact linkType of the QUIC connection carrying this stream,
	// even if activeConns concurrently upgrades from LinkRelay to LinkDirect.
	resp.LinkType = entry.linkType
	if !resp.OK {
		err := peerStreamResponseError(resp)
		d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, err.Error())
		ts.CancelRead(0)
		_ = ts.Close()
		if entry.conn.Context().Err() != nil {
			d.evictConnEntry(peerID, entry)
		}
		return nil, resp, ts.peerGrant.enrich(err)
	}

	if activeLT, activeRA := d.ActivePeerLink(peerID); activeLT == proto.LinkDirect {
		d.updatePeerLinkMeta(peerID, activeLT, activeRA, -1, "")
	} else {
		d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, "")
	}
	return ts, resp, nil
}

func (d *Daemon) peerForStream(ctx context.Context, peerID string, req *proto.StreamOpenRequest) (proto.NodeInfo, error) {
	if d.IsHibernated() {
		return proto.NodeInfo{}, errors.New("daemon is hibernated")
	}
	if peerID != "" && peerID == d.SelfNodeID() {
		return proto.NodeInfo{}, errors.New(errSelfPeerTunnel)
	}
	peer, err := d.lookupPeerForStream(peerID, "")
	if err != nil {
		return proto.NodeInfo{}, err
	}
	if peer.IsSharedWithMe && req.GrantTicket == "" {
		if d.signalConnected.Load() && (peer.GrantTicket == "" || proto.GrantTicketNeedsRefresh(peer.GrantTicket, time.Now(), proto.GrantTicketRefreshLeadTime)) {
			_, exists, rerr := d.refreshSharedPeerTicket(ctx, peerID)
			if rerr == nil {
				if !exists {
					if denial, denied := d.directoryPeerDenial(peerID, peer.GrantID); denied {
						return proto.NodeInfo{}, denial
					}
					return proto.NodeInfo{}, peerStreamOpenRejection("shared peer is absent from the refreshed directory")
				}
				peer, err = d.lookupPeerForStream(peerID, peer.GrantID)
				if err != nil {
					return proto.NodeInfo{}, err
				}
			}
		}
		if peer.IsSharedWithMe && peer.GrantTicket == "" {
			if denial, denied := d.directoryPeerDenial(peerID, peer.GrantID); denied {
				return proto.NodeInfo{}, denial
			}
			return proto.NodeInfo{}, fmt.Errorf("shared peer %q grant ticket unavailable", peerID)
		}
		req.GrantTicket = peer.GrantTicket
	}
	return peer, nil
}

func (d *Daemon) lookupPeerForStream(peerID, grantID string) (proto.NodeInfo, error) {
	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	keyConflict := d.peerKeyConflict[peerID]
	d.stateMu.RUnlock()
	if !ok {
		if denial, denied := d.directoryPeerDenial(peerID, grantID); denied {
			return proto.NodeInfo{}, denial
		}
		return proto.NodeInfo{}, fmt.Errorf("unknown peer %q", peerID)
	}
	if keyConflict {
		return proto.NodeInfo{}, fmt.Errorf("安全拦截：检测到对端节点 Ed25519 公钥指纹异常变更（疑似中间人篡改），已阻断连接: %w",
			proto.PeerDenial{DenyReason: proto.DenyUnidentified})
	}
	if peer.PendingApproval {
		return proto.NodeInfo{}, fmt.Errorf("该设备正在等待机主审批放行，暂不可建立数据连接: %w",
			proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
	}
	return peer, nil
}

func peerStreamResponseError(resp proto.StreamOpenResponse) error {
	if resp.DenyReason != "" {
		return proto.PeerDenial{DenyReason: resp.DenyReason, DenyDetail: resp.DenyDetail}
	}
	if resp.ErrorCode != "" {
		return peerStreamProtocolError{code: resp.ErrorCode, message: resp.Error}
	}
	if resp.Error != "" {
		return peerStreamOpenRejection(resp.Error)
	}
	return peerStreamOpenRejection("remote peer rejected stream")
}

func (d *Daemon) dialPeerStream(ctx context.Context, peerID string, peer proto.NodeInfo, req proto.StreamOpenRequest) (*trackedStream, error) {
	hasLearned := d.magicsock != nil && d.magicsock.learnedCandidateAddr(peerID) != nil
	policy := resolveStreamDialPolicy(req, peer, d.signalConnected.Load(), hasLearned)
	var entry *peerConnEntry
	var rawStream quic.Stream
	var err error

	for attempt := 0; attempt < 2; attempt++ {
		entry, err = d.getOrDialPeer(ctx, peer, policy)
		if err != nil {
			d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
			return nil, err
		}
		openCtx, cancelOpen := context.WithTimeout(ctx, 8*time.Second)
		rawStream, err = entry.conn.OpenStreamSync(openCtx)
		cancelOpen()
		if err == nil {
			break
		}
		// Evict broken cached connection and retry once
		d.evictConnEntry(peerID, entry)
		entry.release()
		entry = nil
		if isPeerStreamPolicyError(err) {
			break
		}
	}
	if err != nil {
		d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
		return nil, fmt.Errorf("open quic stream to %s: %w", peerID, err)
	}

	return &trackedStream{
		BufferedStream: NewBufferedStream(rawStream),
		entry:          entry,
	}, nil
}

func exchangePeerStreamHeader(ctx context.Context, stream *trackedStream, req proto.StreamOpenRequest) (proto.StreamOpenResponse, error) {
	_ = stream.SetDeadline(time.Now().Add(12 * time.Second))
	stop := context.AfterFunc(ctx, func() { _ = stream.SetDeadline(time.Now()) })
	defer stop()

	if err := frame.WriteJSONLine(stream, req); err != nil {
		if ctx.Err() != nil {
			return proto.StreamOpenResponse{}, ctx.Err()
		}
		return proto.StreamOpenResponse{}, fmt.Errorf("send stream header: %w", err)
	}
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(stream.br, frame.MaxHeaderLine, &resp); err != nil {
		if ctx.Err() != nil {
			return proto.StreamOpenResponse{}, ctx.Err()
		}
		return proto.StreamOpenResponse{}, fmt.Errorf("read stream response: %w", err)
	}
	if !stop() || ctx.Err() != nil {
		return proto.StreamOpenResponse{}, ctx.Err()
	}
	_ = stream.SetDeadline(time.Time{})
	return resp, nil
}
