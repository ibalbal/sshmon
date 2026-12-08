package netd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn/sockopt"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/proto"
)

const (
	maxControlHeaderBytes = 64 * 1024
	maxPTYFrameBytes      = 1024 * 1024

	quicErrUnauthorized quic.ApplicationErrorCode = 0x1401
	quicErrRevoked      quic.StreamErrorCode      = 0x1403
)

// PTYExitPayload is serialized as JSON in PTYFrameExit (type = 3).
type PTYExitPayload struct {
	ExitCode int `json:"exitCode"`
}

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

func WriteJSONLine(w io.Writer, v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	_, err = w.Write(raw)
	return err
}

func ReadJSONLine(br *bufio.Reader, maxBytes int, dst any) error {
	var line []byte
	for {
		frag, err := br.ReadSlice('\n')
		line = append(line, frag...)
		if len(line) > maxBytes {
			return errors.New("json header line exceeds maximum allowed size")
		}
		if err == nil {
			break
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		return err
	}
	line = bytes.TrimSpace(line)
	if len(line) == 0 {
		return errors.New("empty json header line")
	}
	return json.Unmarshal(line, dst)
}

const maxPTYFrameScratchCap = 64 * 1024

// PTYFrameWriter serializes PTY frames safely across concurrent goroutines.
type PTYFrameWriter struct {
	mu  sync.Mutex
	w   io.Writer
	buf []byte // reusable scratch buffer (capped at maxPTYFrameScratchCap+5)
}

func NewPTYFrameWriter(w io.Writer) *PTYFrameWriter {
	return &PTYFrameWriter{w: w}
}

func (pw *PTYFrameWriter) WriteFrame(frameType byte, payload []byte) error {
	if len(payload) > maxPTYFrameBytes {
		return errors.New("pty frame payload exceeds max size")
	}

	pw.mu.Lock()
	defer pw.mu.Unlock()

	// Coalesce the 5-byte frame header and payload into a single Write call so interactive
	// keystrokes and echoes never emit two separate Unix socket / QUIC STREAM / Relay WS packets.
	const smallPayloadStackLimit = 512
	total := 5 + len(payload)
	if len(payload) <= smallPayloadStackLimit {
		var stackBuf [5 + smallPayloadStackLimit]byte
		stackBuf[0] = frameType
		binary.BigEndian.PutUint32(stackBuf[1:5], uint32(len(payload)))
		copy(stackBuf[5:], payload)
		return writeAll(pw.w, stackBuf[:total])
	}

	var combined []byte
	if total <= 5+maxPTYFrameScratchCap {
		if cap(pw.buf) < total {
			pw.buf = make([]byte, total)
		}
		combined = pw.buf[:total]
	} else {
		combined = make([]byte, total)
	}
	combined[0] = frameType
	binary.BigEndian.PutUint32(combined[1:5], uint32(len(payload)))
	copy(combined[5:], payload)
	return writeAll(pw.w, combined)
}

func (pw *PTYFrameWriter) WriteData(data []byte) error {
	for len(data) > 0 {
		chunk := data
		if len(chunk) > 32*1024 {
			chunk = data[:32*1024]
		}
		if err := pw.WriteFrame(proto.PTYFrameData, chunk); err != nil {
			return err
		}
		data = data[len(chunk):]
	}
	return nil
}

func (pw *PTYFrameWriter) WriteResize(cols, rows uint16) error {
	raw, err := json.Marshal(proto.PTYResizePayload{Cols: cols, Rows: rows})
	if err != nil {
		return err
	}
	return pw.WriteFrame(proto.PTYFrameResize, raw)
}

func (pw *PTYFrameWriter) WriteExit(exitCode int) error {
	raw, err := json.Marshal(PTYExitPayload{ExitCode: exitCode})
	if err != nil {
		return err
	}
	return pw.WriteFrame(proto.PTYFrameExit, raw)
}

func (pw *PTYFrameWriter) WriteClose() error {
	return pw.WriteFrame(proto.PTYFrameClose, nil)
}

func (pw *PTYFrameWriter) WritePing() error {
	return pw.WriteFrame(proto.PTYFramePing, nil)
}

func (pw *PTYFrameWriter) WritePong() error {
	return pw.WriteFrame(proto.PTYFramePong, nil)
}

func (pw *PTYFrameWriter) WriteControl(payload proto.PTYControlPayload) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	return pw.WriteFrame(proto.PTYFrameControl, raw)
}

func (pw *PTYFrameWriter) WriteDetach() error {
	return pw.WriteFrame(proto.PTYFrameDetach, nil)
}

func ReadPTYFrame(r io.Reader) (byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	frameType := hdr[0]
	length := binary.BigEndian.Uint32(hdr[1:5])
	if length > maxPTYFrameBytes {
		return 0, nil, fmt.Errorf("pty frame length %d exceeds limit", length)
	}
	if length == 0 {
		return frameType, nil, nil
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, err
	}
	return frameType, payload, nil
}

// ReadPTYFrameInto reads one PTY frame reusing scratch when large enough, eliminating per-frame
// heap allocations on interactive hot paths. payload aliases scratch until the next call.
func ReadPTYFrameInto(r io.Reader, scratch []byte) (byte, []byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, scratch, err
	}
	frameType := hdr[0]
	length := binary.BigEndian.Uint32(hdr[1:5])
	if length > maxPTYFrameBytes {
		return 0, nil, scratch, fmt.Errorf("pty frame length %d exceeds limit", length)
	}
	if length == 0 {
		return frameType, nil, scratch, nil
	}
	var payload []byte
	if int(length) <= cap(scratch) {
		payload = scratch[:length]
	} else if int(length) <= maxPTYFrameScratchCap {
		scratch = make([]byte, length)
		payload = scratch
	} else {
		payload = make([]byte, length)
	}
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, scratch, err
	}
	return frameType, payload, scratch, nil
}

func writeAll(w io.Writer, b []byte) error {
	for len(b) > 0 {
		n, err := w.Write(b)
		if n > 0 {
			b = b[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

type activeGrantStream struct {
	id      uint64
	grantID string
	shareID string
	cancel  context.CancelFunc
	stream  quic.Stream
}

func connLinkType(conn quic.Connection) proto.LinkType {
	if conn != nil && isRelayAddr(conn.RemoteAddr()) {
		return proto.LinkRelay
	}
	return proto.LinkDirect
}

func (d *Daemon) handleInboundStream(conn quic.Connection, rawStream quic.Stream) {
	bs := NewBufferedStream(rawStream)
	linkType := connLinkType(conn)

	_ = bs.SetReadDeadline(time.Now().Add(10 * time.Second))
	var req proto.StreamOpenRequest
	if err := ReadJSONLine(bs.br, maxControlHeaderBytes, &req); err != nil {
		_ = bs.Close()
		return
	}
	_ = bs.SetReadDeadline(time.Time{})

	callerPub, err := ExtractConnPeerPublicKey(conn.ConnectionState().TLS)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: "missing caller identity", LinkType: linkType})
		_ = bs.Close()
		_ = conn.CloseWithError(quicErrUnauthorized, "missing caller identity")
		return
	}

	streamCtx, cancelStream := context.WithCancel(d.ctx)
	defer cancelStream()

	ticketPayload, grantReg, authErr := d.authorizeInboundStream(callerPub, req, bs, cancelStream)
	if authErr != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: authErr.Error(), LinkType: linkType})
		_ = bs.Close()
		// If caller is not a recognized approved peer and failed GrantTicket authentication, close the QUIC connection immediately.
		if _, known := d.findAnyKnownPeerByPubKey(callerPub); !known {
			_ = conn.CloseWithError(quicErrUnauthorized, "unauthorized caller")
		}
		return
	}
	if grantReg != nil {
		defer d.unregisterGrantStream(grantReg.id)
	}

	switch req.Kind {
	case proto.StreamPingDiag:
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:         true,
			LinkType:   linkType,
			ServerTime: time.Now().UnixNano(),
		})
		_ = bs.Close()

	case proto.StreamPeerMetrics:
		if err := WriteJSONLine(bs, proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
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
		if sanitizePTYSessionID(req.SessionID) != "" {
			d.servePersistentInboundPTY(streamCtx, bs, cancelStream, callerPub, req, ticketPayload, linkType)
		} else {
			d.serveInboundPTY(streamCtx, bs, cancelStream, req, linkType)
		}

	case proto.StreamPeerPTYCtrl:
		d.serveInboundPTYCtrl(streamCtx, bs, cancelStream, callerPub, req, ticketPayload, linkType)

	case proto.StreamPeerSFTP:
		d.serveInboundSFTP(streamCtx, bs, cancelStream, callerPub, req, ticketPayload, linkType)

	case proto.StreamHostSSH:
		d.serveInboundHostSSH(streamCtx, bs, cancelStream, callerPub, req, ticketPayload, linkType)

	case proto.StreamSubnetTCP:
		var ticketSubnet *proto.SubnetPolicy
		if ticketPayload != nil {
			sp := ticketPayload.SubnetPolicy
			ticketSubnet = &sp
		}
		d.serveInboundSubnetTCP(streamCtx, bs, callerPub, req, ticketPayload, ticketSubnet, linkType)

	case proto.StreamLocalPort:
		d.serveInboundLocalPort(streamCtx, bs, cancelStream, callerPub, req, ticketPayload, linkType)

	default:
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("unsupported stream kind %q", req.Kind),
			LinkType: linkType,
		})
		_ = bs.Close()
	}
}

func (d *Daemon) authorizeInboundStream(
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	stream quic.Stream,
	cancel context.CancelFunc,
) (*proto.GrantTicketPayload, *activeGrantStream, error) {
	if req.Kind == proto.StreamHostSSH && strings.TrimSpace(req.Target) != "" {
		return nil, nil, errors.New("HOST_SSH does not accept custom target")
	}

	selfPolicy := d.GetSelfPolicy()

	// Step 1A: Check same-account peer verified via directory public key
	if req.GrantTicket == "" {
		if peer, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
			_ = peer
			if err := d.checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
				return nil, nil, err
			}
			return nil, nil, nil
		}
	}

	// Step 1B: Cross-account peer MUST present a valid GrantTicket signed by ServerPublicKey
	if req.GrantTicket == "" {
		// Even if GrantTicket wasn't supplied, double-check same-account peer fallback
		if _, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
			if err := d.checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
				return nil, nil, err
			}
			return nil, nil, nil
		}
		return nil, nil, errors.New("unauthorized caller: cross-account access requires signed grantTicket")
	}

	serverPub := d.GetServerPublicKey()
	if len(serverPub) != ed25519.PublicKeySize {
		return nil, nil, errors.New("server public key unavailable to verify grantTicket")
	}
	payload, err := proto.VerifyGrantTicket(req.GrantTicket, serverPub, time.Now())
	if err != nil {
		return nil, nil, fmt.Errorf("invalid grantTicket: %w", err)
	}
	if payload.TargetNodeID != d.SelfNodeID() {
		return nil, nil, errors.New("grantTicket targetNodeId mismatch")
	}

	// Verify caller's mTLS Ed25519 public key is listed in ticket.AllowedPubKeys
	pubMatched := false
	for _, allowedB64 := range payload.AllowedPubKeys {
		allowedPub, err := DecodeEd25519PublicKey(allowedB64)
		if err == nil && subtle.ConstantTimeCompare(callerPub, allowedPub) == 1 {
			pubMatched = true
			break
		}
	}
	if !pubMatched {
		return nil, nil, errors.New("caller public key is not authorized in grantTicket")
	}

	// Enforce BOTH SelfPolicy AND GrantTicket permissions (Dual-ACL)
	if err := d.checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
		return nil, nil, err
	}
	switch req.Kind {
	case proto.StreamPeerMetrics:
		if !payload.AllowHostMetrics {
			return nil, nil, errors.New("grantTicket does not allow host metrics")
		}
	case proto.StreamPeerPTY, proto.StreamPeerPTYCtrl, proto.StreamPeerSFTP:
		if !payload.AllowHostPTY {
			return nil, nil, errors.New("grantTicket does not allow host PTY")
		}
	case proto.StreamHostSSH:
		if !payload.AllowHostSSH {
			return nil, nil, errors.New("grantTicket does not allow host SSH")
		}
		if payload.HostSSHPort > 0 && payload.HostSSHPort != selfPolicy.EffectiveHostSSHPort() {
			return nil, nil, errors.New("grantTicket hostSSHPort does not match target node configuration")
		}
	case proto.StreamSubnetTCP:
		if payload.SubnetPolicy.Mode == proto.SubnetNone || payload.SubnetPolicy.Mode == "" {
			return nil, nil, errors.New("grantTicket does not allow subnet access")
		}
	case proto.StreamLocalPort:
		if !payload.AllowLocalForwards || len(payload.LocalForwardPorts) == 0 {
			return nil, nil, errors.New("grantTicket does not allow localhost port forwards")
		}
	case proto.StreamPingDiag:
	default:
		return nil, nil, fmt.Errorf("unknown stream kind %q", req.Kind)
	}

	// Atomically verify non-revocation, enforce MaxSessions, and register active stream for live revocation
	reg, err := d.registerGrantStream(payload, stream, cancel)
	if err != nil {
		return nil, nil, err
	}
	return payload, reg, nil
}

func (d *Daemon) checkSelfPolicyForStream(policy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	if d.cfg.SandboxInProcess && (kind == proto.StreamPeerPTY || kind == proto.StreamPeerPTYCtrl || kind == proto.StreamPeerSFTP) {
		return errors.New("host PTY shell disabled in App Sandbox mode")
	}
	return checkSelfPolicyForStream(policy, kind)
}

func checkSelfPolicyForStream(policy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	switch kind {
	case proto.StreamPeerMetrics:
		if !policy.AllowHostMetrics {
			return errors.New("host metrics disabled by target node self-policy")
		}
	case proto.StreamPeerPTY, proto.StreamPeerPTYCtrl, proto.StreamPeerSFTP:
		if !policy.AllowHostPTY {
			return errors.New("host PTY shell disabled by target node self-policy")
		}
	case proto.StreamHostSSH:
		if runtime.GOOS == "ios" || !policy.AllowHostSSH {
			return errors.New("host SSH tunnel disabled by target node self-policy")
		}
	case proto.StreamSubnetTCP:
		if !policy.ActAsConnector || policy.SubnetPolicy.Mode == proto.SubnetNone || policy.SubnetPolicy.Mode == "" {
			return errors.New("subnet connector disabled by target node self-policy")
		}
	case proto.StreamLocalPort:
		if runtime.GOOS == "ios" || !policy.AllowLocalForwards || len(policy.LocalForwardPorts) == 0 {
			return errors.New("localhost port forwarding disabled by target node self-policy")
		}
	case proto.StreamPingDiag:
	default:
		return fmt.Errorf("unknown stream kind %q", kind)
	}
	return nil
}

func watchInboundPTYCancel(ctx context.Context, bs *BufferedStream, ptyH ptyHandle, childDone <-chan struct{}) {
	select {
	case <-ctx.Done():
		bs.CancelRead(quicErrRevoked)
		bs.CancelWrite(quicErrRevoked)
		ptyH.Terminate()
		_ = bs.Close()
	case <-childDone:
	}
}

func (d *Daemon) serveInboundPTY(ctx context.Context, bs *BufferedStream, cancelStream context.CancelFunc, req proto.StreamOpenRequest, linkType proto.LinkType) {
	regID := d.registerHostPTYStream(cancelStream)
	defer d.unregisterHostPTYStream(regID)

	cols := req.Cols
	rows := req.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	termEnv := sanitizeTerm(req.Term)

	ptyH, err := startPTYWithSpec(cols, rows, ptyLaunchSpec{
		Cwd:     req.Cwd,
		Command: req.Command,
		Args:    req.Args,
		Env:     req.Env,
		Term:    termEnv,
	})
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("start pty: %v", err), LinkType: linkType})
		_ = bs.Close()
		return
	}
	if ctx.Err() != nil || d.cfg.SandboxInProcess || !d.GetSelfPolicy().AllowHostPTY {
		ptyH.Terminate()
		_ = ptyH.Close()
		_ = ptyH.Wait()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: "host PTY shell disabled by target node self-policy", LinkType: linkType})
		_ = bs.Close()
		return
	}

	if err := WriteJSONLine(bs, proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		ptyH.Terminate()
		_ = ptyH.Close()
		_ = ptyH.Wait()
		_ = bs.Close()
		return
	}

	fw := NewPTYFrameWriter(bs)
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

	// Inbound client frames -> PTY master
	go func() {
		scratch := make([]byte, 0, 4096)
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, scratch, err = ReadPTYFrameInto(bs, scratch)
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
	}()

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

func sanitizeTerm(t string) string {
	t = strings.TrimSpace(t)
	if t == "" || len(t) > 64 {
		return "xterm-256color"
	}
	for i := 0; i < len(t); i++ {
		ch := t[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.') {
			return "xterm-256color"
		}
	}
	return t
}

func (d *Daemon) serveInboundSubnetTCP(
	ctx context.Context,
	bs *BufferedStream,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	ticketSubnet *proto.SubnetPolicy,
	linkType proto.LinkType,
) {
	sid := sanitizePTYSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamSubnetTCP, callerPub)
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

	selfPolicy := d.GetSelfPolicy()
	lanSubnets := d.GetSelfLANSubnets()

	resolveCtx, cancelResolve := context.WithTimeout(ctx, 5*time.Second)
	validatedAddr, err := resolveAndValidateSubnetTarget(resolveCtx, req.Target, selfPolicy.SubnetPolicy, ticketSubnet, lanSubnets)
	cancelResolve()
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: err.Error(), LinkType: linkType})
		_ = bs.Close()
		return
	}

	dialer := net.Dialer{Timeout: 10 * time.Second}
	tcpConn, err := dialer.DialContext(ctx, "tcp", validatedAddr.String())
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("dial target %s: %v", validatedAddr, err), LinkType: linkType})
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

	// Force-close TCP socket and QUIC stream immediately if ctx is cancelled (e.g. grant_revoked)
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

	// QUIC -> Target TCP (64KB buffer for high SFTP/SSH throughput)
	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(tcpConn, bs, buf)
		if tc, ok := tcpConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()

	// Target TCP -> QUIC (64KB buffer)
	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(bs, tcpConn, buf)
		_ = bs.Close() // Sends QUIC STREAM FIN (half-close write)
		done <- struct{}{}
	}()

	<-done
	<-done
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
				return netip.AddrPort{}, errors.New("target resolves to forbidden loopback or link-local address")
			}
			candidateIPs = append(candidateIPs, unmapped)
		}
	}

	var lastErr error
	for _, ip := range candidateIPs {
		if proto.IsForbiddenTarget(ip) {
			return netip.AddrPort{}, errors.New("target address is loopback or link-local forbidden")
		}
		if err := selfSubnet.AllowsAddrPort(ip, port, lanSubnets); err != nil {
			lastErr = err
			continue
		}
		if ticketSubnet != nil {
			if err := ticketSubnet.AllowsAddrPort(ip, port, lanSubnets); err != nil {
				lastErr = err
				continue
			}
		}
		return netip.AddrPortFrom(ip, port), nil
	}
	if lastErr != nil {
		return netip.AddrPort{}, lastErr
	}
	return netip.AddrPort{}, errors.New("target is not permitted by subnet policy")
}
