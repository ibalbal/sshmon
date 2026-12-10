package netd

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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

func connLinkType(conn quic.Connection) proto.LinkType {
	if conn != nil && isRelayAddr(conn.RemoteAddr()) {
		return proto.LinkRelay
	}
	return proto.LinkDirect
}

func (d *Daemon) handleInboundStream(rawStream quic.Stream, callerPub ed25519.PublicKey, linkType proto.LinkType) {
	header := NewBufferedStream(rawStream)

	_ = header.SetReadDeadline(time.Now().Add(10 * time.Second))
	var req proto.StreamOpenRequest
	if err := frame.ReadJSONLine(header.br, frame.MaxHeaderLine, &req); err != nil {
		_ = header.Close()
		return
	}
	_ = header.SetReadDeadline(time.Time{})

	bs := newInboundPeerStream(header, req.Kind, linkType)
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

	ticket, grantReg, err := d.authorizeInboundStream(callerPub, req, deny)
	if err != nil {
		if errors.Is(err, errGrantVerificationKeyUnavailable) {
			bs.abort()
		} else {
			bs.rejectOpen(err, linkType)
		}
		return
	}
	if grantReg != nil {
		defer d.unregisterGrantStream(grantReg.id)
	}
	id, err := d.registerInboundPeerStream(callerPub, req, deny)
	if err != nil {
		bs.rejectOpen(err, linkType)
		return
	}
	defer d.unregisterInboundPeerStream(id)
	d.serveAuthorizedStream(streamCtx, bs, cancelStream, callerPub, req, ticket, linkType)
}

func (d *Daemon) serveAuthorizedStream(
	streamCtx context.Context, bs *inboundPeerWire, cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey, req proto.StreamOpenRequest, ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	switch req.Kind {
	case proto.StreamPingDiag:
		_ = bs.respond(proto.StreamOpenResponse{
			OK:         true,
			LinkType:   linkType,
			ServerTime: time.Now().UnixNano(),
		})
		_ = bs.Close()

	case proto.StreamPeerMetrics:
		if err := bs.respond(proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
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

	case proto.StreamPeerPTY:
		if ptyhost.SanitizeSessionID(req.SessionID) != "" {
			d.servePersistentInboundPTY(streamCtx, bs, callerPub, req, ticketPayload, linkType)
		} else {
			d.serveInboundPTY(streamCtx, bs, req, linkType)
		}

	case proto.StreamPeerPTYCtrl:
		d.serveInboundPTYCtrl(streamCtx, bs, callerPub, req, ticketPayload, linkType)

	case proto.StreamPeerSFTP:
		d.serveInboundSFTP(streamCtx, bs, callerPub, req, ticketPayload, linkType)

	case proto.StreamHostSSH:
		d.serveInboundHostSSH(streamCtx, bs, callerPub, req, ticketPayload, linkType)

	case proto.StreamSubnetTCP:
		var ticketSubnet *proto.SubnetPolicy
		if ticketPayload != nil {
			sp := ticketPayload.SubnetPolicy
			ticketSubnet = &sp
		}
		d.serveInboundSubnetTCP(streamCtx, bs, callerPub, req, ticketPayload, ticketSubnet, linkType)

	case proto.StreamLocalPort:
		d.serveInboundLocalPort(streamCtx, bs, callerPub, req, ticketPayload, linkType)

	default:
		_ = bs.respond(proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("unsupported stream kind %q", req.Kind),
			LinkType: linkType,
		})
		_ = bs.Close()
	}
}

func watchInboundPTYCancel(ctx context.Context, bs *inboundPeerWire, ptyH ptyhost.Handle, childDone <-chan struct{}) {
	select {
	case <-ctx.Done():
		bs.abort()
		ptyH.Terminate()
	case <-childDone:
	}
}

func (d *Daemon) serveInboundPTY(ctx context.Context, bs *inboundPeerWire, req proto.StreamOpenRequest, linkType proto.LinkType) {
	cols := req.Cols
	rows := req.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	termEnv := ptyhost.SanitizeTerm(req.Term)

	ptyH, err := ptyhost.StartWithSpec(cols, rows, ptyhost.LaunchSpec{
		Cwd:     req.Cwd,
		Command: req.Command,
		Args:    req.Args,
		Env:     req.Env,
		Term:    termEnv,
	})
	if err != nil {
		_ = bs.respond(proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("start pty: %v", err), LinkType: linkType})
		_ = bs.Close()
		return
	}
	if ctx.Err() != nil {
		stopInboundPTY(ptyH)
		_ = bs.Close()
		return
	}

	if err := bs.respond(proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		stopInboundPTY(ptyH)
		_ = bs.Close()
		return
	}

	fw := frame.NewWriter(bs)
	childDone := make(chan struct{})
	defer func() {
		_ = ptyH.Close()
		select {
		case <-childDone:
		default:
			ptyH.Terminate()
			_ = ptyH.Wait()
		}
		_ = bs.Close()
	}()

	// Watch stream cancellation (e.g. grant_revoked, AllowHostPTY kill-switch, or daemon stop)
	go watchInboundPTYCancel(ctx, bs, ptyH, childDone)

	go readInboundPTYFrames(bs, ptyH)

	// PTY master -> Outbound client frames
	buf := make([]byte, 16*1024)
	for {
		n, rerr := ptyH.Read(buf)
		if n > 0 {
			if werr := fw.WriteData(buf[:n]); werr != nil {
				return
			}
		}
		if rerr != nil {
			break
		}
	}

	code := ptyH.Wait()
	close(childDone)
	_ = fw.WriteExit(code)
}

func stopInboundPTY(ptyH ptyhost.Handle) {
	ptyH.Terminate()
	_ = ptyH.Close()
	_ = ptyH.Wait()
}

func readInboundPTYFrames(bs *inboundPeerWire, ptyH ptyhost.Handle) {
	scratch := make([]byte, 0, 4096)
	for {
		var ft byte
		var payload []byte
		var err error
		ft, payload, scratch, err = frame.ReadInto(bs, scratch)
		if err != nil {
			if !errors.Is(err, io.EOF) {
				ptyH.Terminate()
			}
			return
		}
		switch ft {
		case proto.PTYFrameData:
			if len(payload) > 0 {
				_, _ = ptyH.Write(payload)
			}
		case proto.PTYFrameResize:
			var rz proto.PTYResizePayload
			if json.Unmarshal(payload, &rz) == nil && rz.Cols > 0 && rz.Rows > 0 {
				_ = ptyH.Resize(rz.Cols, rz.Rows)
			}
		}
	}
}

func (d *Daemon) serveInboundSubnetTCP(
	ctx context.Context,
	bs *inboundPeerWire,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	ticketSubnet *proto.SubnetPolicy,
	linkType proto.LinkType,
) {
	sid := ptyhost.SanitizeSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamSubnetTCP, callerPub)
		if lerr != nil {
			bs.rejectOpen(lerr, linkType)
			return
		}
		if existing != nil {
			existing.serveAttachment(ctx, bs, req.ResumeOffset, true, linkType)
			return
		}
	}

	selfPolicy := d.GetSelfPolicy()
	lanSubnets := d.GetSelfLANSubnets()

	resolveCtx, cancelResolve := context.WithTimeout(ctx, 5*time.Second)
	validatedAddr, err := resolveAndValidateSubnetTarget(resolveCtx, req.Target, selfPolicy.SubnetPolicy, ticketSubnet, lanSubnets)
	cancelResolve()
	if err != nil {
		bs.rejectOpen(err, linkType)
		return
	}

	dialer := net.Dialer{Timeout: 10 * time.Second}
	tcpConn, err := dialer.DialContext(ctx, "tcp", validatedAddr.String())
	if err != nil {
		_ = bs.respond(proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("dial target %s: %v", validatedAddr, err), LinkType: linkType})
		_ = bs.Close()
		return
	}
	if tc, ok := tcpConn.(*net.TCPConn); ok {
		sockopt.ApplyInteractiveTCP(tc)
	}

	if req.Resumable && sid != "" && d.resumableManager != nil {
		var grantID, shareID string
		if ticketPayload != nil {
			grantID = ticketPayload.GrantID
			shareID = ticketPayload.ShareCodeID
		}
		sess, rerr := d.resumableManager.registerNew(sid, proto.StreamSubnetTCP, 0, callerPub, grantID, shareID, tcpConn, nil)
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
