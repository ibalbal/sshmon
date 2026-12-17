package netd

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sshmon/mesh/frame"
	"sshmon/mesh/ptyhost"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/conn/sockopt"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/proto"
)

// BufferedStream preserves any bytes buffered by bufio.Reader after reading newline-delimited JSON headers.
type BufferedStream struct {
	quic.Stream
	br *bufio.Reader
}

func NewBufferedStream(s quic.Stream) *BufferedStream {
	if bs, ok := s.(*BufferedStream); ok {
		return bs
	}
	return &BufferedStream{
		Stream: s,
		br:     bufio.NewReaderSize(s, 32*1024),
	}
}

func (b *BufferedStream) Read(p []byte) (int, error) {
	return b.br.Read(p)
}

// AbortRead lets ptyhost stop reading without depending on QUIC.
func (b *BufferedStream) AbortRead(code uint64) { b.CancelRead(quic.StreamErrorCode(code)) }

var _ ptyhost.AbortableStream = (*inboundPeerWire)(nil)

func connLinkType(conn quic.Connection) peerLinkType {
	if conn != nil && isRelayAddr(conn.RemoteAddr()) {
		return linkRelay
	}
	return linkDirect
}

func (d *Daemon) serveInboundConn(conn quic.Connection) {
	link := connLinkType(conn)
	addr := displayRemoteAddr(conn.RemoteAddr())
	callerPub, _ := ExtractConnPeerPublicKey(conn.ConnectionState().TLS)
	peer, known := d.findAnyKnownPeerByPubKey(callerPub)
	routeKind := classifyPeerRoute(link, peer.Endpoints, addr)
	if known {
		stopObserving := d.observeIncomingConn(peer.ID, conn, link, addr)
		defer stopObserving()
	}

	for {
		stream, err := conn.AcceptStream(d.ctx)
		if err != nil {
			return
		}
		// A stream's authorization result cannot close the shared connection.
		go d.handleInboundStream(stream, callerPub, routeKind)
	}
}

func (d *Daemon) handleInboundStream(rawStream quic.Stream, callerPub ed25519.PublicKey, routeKind proto.RouteKind) {
	header := NewBufferedStream(rawStream)

	_ = header.SetReadDeadline(time.Now().Add(10 * time.Second))
	var req proto.StreamOpenRequest
	if err := frame.ReadJSONLine(header.br, frame.MaxHeaderLine, &req); err != nil {
		_ = header.Close()
		return
	}
	_ = header.SetReadDeadline(time.Time{})

	bs := newInboundPeerStream(header, req.Kind, routeKind)
	if len(callerPub) != ed25519.PublicKeySize {
		bs.deny(proto.PeerDenial{DenyReason: proto.DenyUnidentified})
		return
	}

	streamCtx, cancelStream := context.WithCancel(d.ctx)
	defer cancelStream()
	deny := func(denial proto.PeerDenial) {
		bs.deny(denial)
		cancelStream()
	}

	// PEER_HELLO discloses PTY capabilities. Use the same policy, grant
	// checks and revocation tracking as PTY control, retaining the actual
	// stream kind for dispatch only after authorization.
	authReq := req
	if req.Kind == proto.StreamPeerHello {
		authReq.Kind = proto.StreamPeerPTYCtrl
	}
	ticket, grantReg, err := d.authorizeInboundStream(callerPub, authReq, deny)
	if err != nil {
		if errors.Is(err, errGrantVerificationKeyUnavailable) {
			bs.abort()
		} else {
			bs.rejectOpen(err, routeKind)
		}
		return
	}
	if grantReg != nil {
		defer d.unregisterGrantStream(grantReg.id)
	}
	id, err := d.registerInboundPeerStream(callerPub, authReq, deny)
	if err != nil {
		bs.rejectOpen(err, routeKind)
		return
	}
	defer d.unregisterInboundPeerStream(id)
	d.serveAuthorizedStream(streamCtx, bs, cancelStream, callerPub, req, ticket, routeKind)
}

func (d *Daemon) serveAuthorizedStream(
	streamCtx context.Context, bs *inboundPeerWire, cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey, req proto.StreamOpenRequest, ticketPayload *proto.GrantTicketPayload,
	routeKind proto.RouteKind,
) {
	switch req.Kind {
	case proto.StreamPingDiag:
		_ = bs.respond(proto.StreamOpenResponse{
			OK:         true,
			RouteKind:  routeKind,
			ServerTime: time.Now().UnixNano(),
		})
		_ = bs.Close()

	case proto.StreamPeerMetrics:
		if err := bs.respond(proto.StreamOpenResponse{OK: true, RouteKind: routeKind}); err != nil {
			_ = bs.Close()
			return
		}
		// Cancel metrics producer as soon as client closes or resets stream
		go func() {
			var discard [64]byte
			for {
				if _, err := bs.Read(discard[:]); err != nil {
					cancelStream()
					return
				}
			}
		}()
		_ = StreamMetrics(streamCtx, bs, d.metricsInterval)
		_ = bs.Close()

	case proto.StreamPeerHello:
		defer bs.Close()
		if denial, expired := d.ptyControlExpiry(ticketPayload, time.Now()); expired {
			bs.deny(denial)
			return
		}
		if streamCtx.Err() != nil || !bs.validateInboundPTYOpen(req, "") {
			return
		}
		if err := bs.respond(proto.StreamOpenResponse{OK: true}); err != nil {
			bs.abort()
			return
		}
		hello := d.Service.ControlHello()
		hello.Protocol = proto.PeerControlProtocolHandshake("netd", DaemonVersion, proto.PeerControlCapabilities()...)
		if err := frame.WriteJSONLine(bs, hello); err != nil {
			bs.abort()
		}

	case proto.StreamPeerPTY:
		d.serveInboundPTY(streamCtx, bs, callerPub, req, ticketPayload, routeKind)

	case proto.StreamPeerPTYCtrl:
		d.serveInboundPTYCtrl(streamCtx, bs, callerPub, req, ticketPayload, routeKind)

	case proto.StreamPeerSFTP:
		d.serveInboundSFTP(streamCtx, bs, callerPub, req, ticketPayload, routeKind)

	case proto.StreamHostSSH:
		d.serveInboundHostSSH(streamCtx, bs, callerPub, req, ticketPayload, routeKind)

	case proto.StreamSubnetTCP:
		var ticketSubnet *proto.SubnetPolicy
		if ticketPayload != nil {
			sp := ticketPayload.SubnetPolicy
			ticketSubnet = &sp
		}
		d.serveInboundSubnetTCP(streamCtx, bs, callerPub, req, ticketPayload, ticketSubnet, routeKind)

	case proto.StreamLocalPort:
		d.serveInboundLocalPort(streamCtx, bs, callerPub, req, ticketPayload, routeKind)

	default:
		_ = bs.respond(proto.StreamOpenResponse{
			OK:        false,
			Error:     fmt.Sprintf("unsupported stream kind %q", req.Kind),
			RouteKind: routeKind,
		})
		_ = bs.Close()
	}
}

func (d *Daemon) serveInboundSubnetTCP(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	ticketSubnet *proto.SubnetPolicy,
	routeKind proto.RouteKind,
) {
	sid := ptyhost.SanitizeSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamSubnetTCP, callerPub)
		if lerr != nil {
			bs.rejectOpen(lerr, routeKind)
			return
		}
		if existing != nil {
			existing.serveAttachment(ctx, bs, req.ResumeOffset, true, routeKind)
			return
		}
	}

	selfPolicy := d.GetSelfPolicy()
	lanSubnets := d.GetSelfLANSubnets()

	resolveCtx, cancelResolve := context.WithTimeout(ctx, 5*time.Second)
	validatedAddr, err := resolveAndValidateSubnetTarget(resolveCtx, req.Target, selfPolicy.SubnetPolicy, ticketSubnet, lanSubnets)
	cancelResolve()
	if err != nil {
		bs.rejectOpen(err, routeKind)
		return
	}

	// SUBNET_TCP can carry SSH to any port on the permitted target.
	dialer := net.Dialer{Timeout: 10 * time.Second, Control: sockopt.SSHTransportTCPControl}
	tcpConn, err := dialer.DialContext(ctx, "tcp", validatedAddr.String())
	if err != nil {
		_ = bs.respond(proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("dial target %s: %v", validatedAddr, err), RouteKind: routeKind})
		_ = bs.Close()
		return
	}

	if req.Resumable && sid != "" && d.resumableManager != nil {
		var grantID, shareID string
		if ticketPayload != nil {
			grantID = ticketPayload.GrantID
			shareID = ticketPayload.ShareCodeID
		}
		sess, rerr := d.resumableManager.registerNew(sid, proto.StreamSubnetTCP, 0, callerPub, grantID, shareID, tcpConn, nil)
		if rerr != nil {
			bs.rejectOpen(rerr, routeKind)
			return
		}
		sess.serveAttachment(ctx, bs, req.ResumeOffset, req.ResumeOffset > 0, routeKind)
		return
	}
	defer tcpConn.Close()

	if err := bs.respond(proto.StreamOpenResponse{OK: true, RouteKind: routeKind}); err != nil {
		_ = bs.Close()
		return
	}

	bridgeInboundTCP(ctx, bs, tcpConn)
}

func resolveAndValidateSubnetTarget(
	ctx context.Context,
	target string,
	selfSubnet proto.SubnetPolicy,
	ticketSubnet *proto.SubnetPolicy,
	lanSubnets []string,
) (netip.AddrPort, error) {
	target = strings.TrimSpace(target)
	host, portStr, err := net.SplitHostPort(target)
	if err != nil {
		return netip.AddrPort{}, fmt.Errorf("invalid target %q: %w", target, err)
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum <= 0 || portNum > 65535 {
		return netip.AddrPort{}, fmt.Errorf("invalid port %q", portStr)
	}
	port := uint16(portNum)
	host = strings.Trim(host, "[]")
	if host == "" {
		return netip.AddrPort{}, errors.New("empty target host")
	}

	var candidateIPs []netip.Addr
	if ip, err := netip.ParseAddr(host); err == nil {
		candidateIPs = []netip.Addr{ip.Unmap()}
	} else {
		ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		if err != nil || len(ips) == 0 {
			return netip.AddrPort{}, fmt.Errorf("resolve host %q: %w", host, err)
		}
		// Reject immediately if ANY resolved IP is forbidden (prevents localhost/metadata DNS rebinding)
		for _, ip := range ips {
			unmapped := ip.Unmap()
			if proto.IsForbiddenTarget(unmapped) {
				return netip.AddrPort{}, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
			}
			candidateIPs = append(candidateIPs, unmapped)
		}
	}

	for _, ip := range candidateIPs {
		if proto.IsForbiddenTarget(ip) {
			return netip.AddrPort{}, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
		if err := selfSubnet.AllowsAddrPort(ip, port, lanSubnets); err != nil {
			continue
		}
		if ticketSubnet != nil {
			if err := ticketSubnet.AllowsAddrPort(ip, port, lanSubnets); err != nil {
				continue
			}
		}
		return netip.AddrPortFrom(ip, port), nil
	}
	return netip.AddrPort{}, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
}
