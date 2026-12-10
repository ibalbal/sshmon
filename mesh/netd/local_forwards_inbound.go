package netd

import (
	"context"
	"crypto/ed25519"
	"fmt"
	"net"
	"runtime"
	"sshmon/mesh/ptyhost"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/conn/sockopt"

	"sshmon/mesh/proto"
)

const localForwardDialTimeout = 5 * time.Second

// dialLocalLoopbackPort dials ONLY 127.0.0.1:<port> (falling back to [::1]:<port>).
// It NEVER resolves DNS and NEVER dials non-loopback interfaces, keeping STREAM_LOCAL_PORT
// strictly isolated from SUBNET_TCP's LAN/WAN routing surface.
func dialLocalLoopbackPort(ctx context.Context, port int, timeout time.Duration) (net.Conn, error) {
	if port <= 0 || port > 65535 {
		return nil, fmt.Errorf("invalid localhost port %d", port)
	}
	portStr := strconv.Itoa(port)
	d4 := net.Dialer{Timeout: timeout}
	c4, err4 := d4.DialContext(ctx, "tcp4", net.JoinHostPort("127.0.0.1", portStr))
	if err4 == nil {
		return c4, nil
	}
	if ctx.Err() != nil {
		return nil, err4
	}
	d6 := net.Dialer{Timeout: timeout}
	c6, err6 := d6.DialContext(ctx, "tcp6", net.JoinHostPort("::1", portStr))
	if err6 == nil {
		return c6, nil
	}
	return nil, fmt.Errorf("local service unreachable on 127.0.0.1:%d (%v) and [::1]:%d (%v)", port, err4, port, err6)
}

func (d *Daemon) serveInboundLocalPort(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	if strings.TrimSpace(req.Target) != "" || runtime.GOOS == "ios" {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		return
	}
	port := int(req.RemotePort)
	if err := proto.CheckLocalForwardPortAllowed(d.GetSelfPolicy(), ticketPayload, port); err != nil {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		return
	}

	sid := ptyhost.SanitizeSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamLocalPort, callerPub)
		if lerr != nil {
			bs.rejectOpen(lerr, linkType)
			return
		}
		if existing != nil {
			existing.serveAttachment(ctx, bs, req.ResumeOffset, true, linkType)
			return
		}
	}

	tcpConn, err := dialLocalLoopbackPort(ctx, port, localForwardDialTimeout)
	if err != nil {
		_ = bs.respond(proto.StreamOpenResponse{
			OK:       false,
			Error:    err.Error(),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	if tc, ok := tcpConn.(*net.TCPConn); ok {
		sockopt.ApplyInteractiveTCP(tc)
	}

	if ctx.Err() != nil {
		_ = tcpConn.Close()
		_ = bs.Close()
		return
	}
	if proto.CheckLocalForwardPortAllowed(d.GetSelfPolicy(), ticketPayload, port) != nil {
		_ = tcpConn.Close()
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyNotPermitted})
		return
	}

	if req.Resumable && sid != "" && d.resumableManager != nil {
		var grantID, shareID string
		if ticketPayload != nil {
			grantID = ticketPayload.GrantID
			shareID = ticketPayload.ShareCodeID
		}
		sess, rerr := d.resumableManager.registerNew(sid, proto.StreamLocalPort, port, callerPub, grantID, shareID, tcpConn, nil)
		if rerr != nil {
			bs.rejectOpen(rerr, linkType)
			return
		}
		sess.serveAttachment(ctx, bs, req.ResumeOffset, req.ResumeOffset > 0, linkType)
		return
	}
	defer tcpConn.Close()

	if err := bs.respond(proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		_ = bs.Close()
		return
	}

	bridgeInboundTCP(ctx, bs, tcpConn)
}
