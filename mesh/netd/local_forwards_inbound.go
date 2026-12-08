package netd

import (
	"context"
	"crypto/ed25519"
	"fmt"
	"io"
	"net"
	"runtime"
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

type activeLocalPortStream struct {
	id     uint64
	port   int
	cancel context.CancelFunc
}

func (d *Daemon) registerLocalPortStream(port int, cancel context.CancelFunc) uint64 {
	d.aclMu.Lock()
	defer d.aclMu.Unlock()
	d.nextStreamSeq++
	id := d.nextStreamSeq
	if d.localPortStreams == nil {
		d.localPortStreams = make(map[uint64]activeLocalPortStream)
	}
	d.localPortStreams[id] = activeLocalPortStream{id: id, port: port, cancel: cancel}
	return id
}

func (d *Daemon) unregisterLocalPortStream(id uint64) {
	d.aclMu.Lock()
	delete(d.localPortStreams, id)
	d.aclMu.Unlock()
}

func (d *Daemon) terminateLocalPortStreams(killAll bool, keepPorts []int) {
	keepSet := make(map[int]bool, len(keepPorts))
	for _, p := range keepPorts {
		keepSet[p] = true
	}
	var cancels []context.CancelFunc
	d.aclMu.Lock()
	for id, entry := range d.localPortStreams {
		if killAll || !keepSet[entry.port] {
			if entry.cancel != nil {
				cancels = append(cancels, entry.cancel)
			}
			delete(d.localPortStreams, id)
		}
	}
	d.aclMu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (d *Daemon) serveInboundLocalPort(
	ctx context.Context,
	bs *BufferedStream,
	cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	if strings.TrimSpace(req.Target) != "" {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "STREAM_LOCAL_PORT forbids custom target host; specify remotePort only",
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	if runtime.GOOS == "ios" {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "localhost port forwarding is not supported on iOS targets",
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	port := int(req.RemotePort)
	selfPolicy := d.GetSelfPolicy()
	if err := proto.CheckLocalForwardPortAllowed(selfPolicy, ticketPayload, port); err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    err.Error(),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	regID := d.registerLocalPortStream(port, cancelStream)
	defer d.unregisterLocalPortStream(regID)

	sid := sanitizePTYSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamLocalPort, callerPub)
		if lerr != nil {
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: lerr.Error(), LinkType: linkType})
			_ = bs.Close()
			return
		}
		if existing != nil {
			existing.serveAttachment(ctx, bs, req.ResumeOffset, true, linkType)
			return
		}
	}

	tcpConn, err := dialLocalLoopbackPort(ctx, port, localForwardDialTimeout)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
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

	if ctx.Err() != nil || proto.CheckLocalForwardPortAllowed(d.GetSelfPolicy(), ticketPayload, port) != nil {
		_ = tcpConn.Close()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "localhost port forwarding revoked during dial",
			LinkType: linkType,
		})
		_ = bs.Close()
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
			_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: rerr.Error(), LinkType: linkType})
			_ = bs.Close()
			return
		}
		sess.serveAttachment(ctx, bs, req.ResumeOffset, req.ResumeOffset > 0, linkType)
		return
	}
	defer tcpConn.Close()

	if err := WriteJSONLine(bs, proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		_ = bs.Close()
		return
	}

	done := make(chan struct{}, 2)
	stopWatch := make(chan struct{})
	defer close(stopWatch)

	go func() {
		select {
		case <-ctx.Done():
			_ = tcpConn.Close()
			bs.CancelRead(quicErrRevoked)
			bs.CancelWrite(quicErrRevoked)
			_ = bs.Close()
		case <-stopWatch:
		}
	}()

	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(tcpConn, bs, buf)
		if tc, ok := tcpConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()

	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(bs, tcpConn, buf)
		_ = bs.Close()
		done <- struct{}{}
	}()

	<-done
	<-done
}
