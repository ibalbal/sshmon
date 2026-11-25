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
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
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

// PTYFrameWriter serializes PTY frames safely across concurrent goroutines.
type PTYFrameWriter struct {
	mu sync.Mutex
	w  io.Writer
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
	if len(payload) <= smallPayloadStackLimit {
		var stackBuf [5 + smallPayloadStackLimit]byte
		stackBuf[0] = frameType
		binary.BigEndian.PutUint32(stackBuf[1:5], uint32(len(payload)))
		copy(stackBuf[5:], payload)
		return writeAll(pw.w, stackBuf[:5+len(payload)])
	}

	combined := make([]byte, 5+len(payload))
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
	switch conn.RemoteAddr().(type) {
	case RelayAddr, *RelayAddr:
		return proto.LinkRelay
	default:
		return proto.LinkDirect
	}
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
			d.servePersistentInboundPTY(streamCtx, bs, callerPub, req, ticketPayload, linkType)
		} else {
			d.serveInboundPTY(streamCtx, bs, req, linkType)
		}

	case proto.StreamPeerSFTP:
		d.serveInboundSFTP(streamCtx, bs, linkType)

	case proto.StreamSubnetTCP:
		var ticketSubnet *proto.SubnetPolicy
		if ticketPayload != nil {
			sp := ticketPayload.SubnetPolicy
			ticketSubnet = &sp
		}
		d.serveInboundSubnetTCP(streamCtx, bs, req.Target, ticketSubnet, linkType)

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
	selfPolicy := d.GetSelfPolicy()

	// Step 1A: Check same-account peer verified via directory public key
	if req.GrantTicket == "" {
		if peer, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
			_ = peer
			if err := checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
				return nil, nil, err
			}
			return nil, nil, nil
		}
	}

	// Step 1B: Cross-account peer MUST present a valid GrantTicket signed by ServerPublicKey
	if req.GrantTicket == "" {
		// Even if GrantTicket wasn't supplied, double-check same-account peer fallback
		if _, ok := d.findSameAccountPeerByPubKey(callerPub); ok {
			if err := checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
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
	if err := checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
		return nil, nil, err
	}
	switch req.Kind {
	case proto.StreamPeerMetrics:
		if !payload.AllowHostMetrics {
			return nil, nil, errors.New("grantTicket does not allow host metrics")
		}
	case proto.StreamPeerPTY, proto.StreamPeerSFTP:
		if !payload.AllowHostPTY {
			return nil, nil, errors.New("grantTicket does not allow host PTY")
		}
	case proto.StreamSubnetTCP:
		if payload.SubnetPolicy.Mode == proto.SubnetNone || payload.SubnetPolicy.Mode == "" {
			return nil, nil, errors.New("grantTicket does not allow subnet access")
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

func checkSelfPolicyForStream(policy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	switch kind {
	case proto.StreamPeerMetrics:
		if !policy.AllowHostMetrics {
			return errors.New("host metrics disabled by target node self-policy")
		}
	case proto.StreamPeerPTY, proto.StreamPeerSFTP:
		if !policy.AllowHostPTY {
			return errors.New("host PTY shell disabled by target node self-policy")
		}
	case proto.StreamSubnetTCP:
		if !policy.ActAsConnector || policy.SubnetPolicy.Mode == proto.SubnetNone || policy.SubnetPolicy.Mode == "" {
			return errors.New("subnet connector disabled by target node self-policy")
		}
	case proto.StreamPingDiag:
	default:
		return fmt.Errorf("unknown stream kind %q", kind)
	}
	return nil
}

func (d *Daemon) serveInboundPTY(ctx context.Context, bs *BufferedStream, req proto.StreamOpenRequest, linkType proto.LinkType) {
	cols := req.Cols
	rows := req.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	termEnv := sanitizeTerm(req.Term)
	shellPath, shellArgs := resolveLoginShell()

	cmd := exec.Command(shellPath, shellArgs...)
	cmd.Env = buildPTYEnv(termEnv)
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		if f, err := os.Open(home); err == nil {
			_ = f.Close()
			cmd.Dir = home
		}
	}

	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: cols, Rows: rows})
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{OK: false, Error: fmt.Sprintf("start pty: %v", err), LinkType: linkType})
		_ = bs.Close()
		return
	}

	if err := WriteJSONLine(bs, proto.StreamOpenResponse{OK: true, LinkType: linkType}); err != nil {
		_ = ptmx.Close()
		terminateProcessGroup(cmd)
		_ = cmd.Wait()
		_ = bs.Close()
		return
	}

	fw := NewPTYFrameWriter(bs)
	var waitOnce sync.Once
	var exitCode int
	waitChild := func() int {
		waitOnce.Do(func() {
			err := cmd.Wait()
			if err != nil {
				if ee, ok := err.(*exec.ExitError); ok {
					exitCode = ee.ExitCode()
				} else {
					exitCode = 1
				}
			} else {
				exitCode = 0
			}
		})
		return exitCode
	}

	childDone := make(chan struct{})
	defer func() {
		_ = ptmx.Close()
		select {
		case <-childDone:
		default:
			terminateProcessGroup(cmd)
			_ = waitChild()
		}
		_ = bs.Close()
	}()

	// Watch stream cancellation (e.g. grant_revoked or daemon stop)
	go func() {
		select {
		case <-ctx.Done():
			_ = ptmx.Close()
			terminateProcessGroup(cmd)
		case <-childDone:
		}
	}()

	// Inbound client frames -> PTY master
	go func() {
		for {
			ft, payload, err := ReadPTYFrame(bs)
			if err != nil {
				if !errors.Is(err, io.EOF) {
					_ = ptmx.Close()
					terminateProcessGroup(cmd)
				}
				return
			}
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					_, _ = ptmx.Write(payload)
				}
			case proto.PTYFrameResize:
				var rz proto.PTYResizePayload
				if json.Unmarshal(payload, &rz) == nil && rz.Cols > 0 && rz.Rows > 0 {
					_ = pty.Setsize(ptmx, &pty.Winsize{Cols: rz.Cols, Rows: rz.Rows})
				}
			}
		}
	}()

	// PTY master -> Outbound client frames
	buf := make([]byte, 16*1024)
	for {
		n, rerr := ptmx.Read(buf)
		if n > 0 {
			if werr := fw.WriteData(buf[:n]); werr != nil {
				return
			}
		}
		if rerr != nil {
			// On Linux, closing slave fd returns EIO on master; treat both EOF and EIO as normal shell exit.
			if errors.Is(rerr, io.EOF) || errors.Is(rerr, syscall.EIO) || errors.Is(rerr, os.ErrClosed) {
				break
			}
			break
		}
	}

	code := waitChild()
	close(childDone)
	_ = fw.WriteExit(code)
}

func terminateProcessGroup(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	if pid > 0 {
		_ = syscall.Kill(-pid, syscall.SIGHUP)
		_ = syscall.Kill(-pid, syscall.SIGTERM)
	}
	_ = cmd.Process.Kill()
}

func resolveLoginShell() (string, []string) {
	candidates := []string{
		strings.TrimSpace(os.Getenv("SHELL")),
		"/bin/zsh",
		"/bin/bash",
		"/bin/sh",
	}
	for _, c := range candidates {
		if c == "" {
			continue
		}
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, []string{"-l"}
		}
	}
	return "/bin/sh", []string{"-l"}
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

var (
	localUTF8LocaleOnce sync.Once
	cachedLocalUTF8     string
)

func resolveLocalUTF8Locale() string {
	localUTF8LocaleOnce.Do(func() {
		candidates := []string{"en_US.UTF-8", "C.UTF-8", "C.utf8", "en_US.utf8", "zh_CN.UTF-8", "zh_CN.utf8", "UTF-8"}
		for _, loc := range candidates {
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			cmd := exec.CommandContext(ctx, "locale", "charmap")
			cmd.Env = []string{"PATH=/usr/bin:/bin", "LANG=" + loc, "LC_ALL=" + loc}
			out, err := cmd.Output()
			cancel()
			if err == nil && strings.EqualFold(strings.TrimSpace(string(out)), "UTF-8") {
				cachedLocalUTF8 = loc
				return
			}
		}
	})
	return cachedLocalUTF8
}

func buildPTYEnv(term string) []string {
	base := os.Environ()
	out := make([]string, 0, len(base)+3)
	hasUTF8Lang := false
	hasColorTerm := false
	for _, kv := range base {
		if strings.HasPrefix(kv, "TERM=") || strings.HasPrefix(kv, "LC_") {
			// Strip TERM and all LC_* (especially LC_ALL=C inherited from daemon supervisor,
			// which otherwise overrides LANG and forces 7-bit ASCII '?' output in ls/shells).
			continue
		}
		if strings.HasPrefix(kv, "LANG=") {
			val := strings.ToUpper(strings.TrimPrefix(kv, "LANG="))
			if strings.Contains(val, "UTF-8") || strings.Contains(val, "UTF8") {
				hasUTF8Lang = true
				out = append(out, kv)
			}
			continue
		}
		if strings.HasPrefix(kv, "COLORTERM=") {
			hasColorTerm = true
		}
		out = append(out, kv)
	}
	if !hasUTF8Lang {
		if verified := resolveLocalUTF8Locale(); verified != "" {
			out = append(out, "LANG="+verified)
		}
	}
	if !hasColorTerm {
		out = append(out, "COLORTERM=truecolor")
	}
	out = append(out, "TERM="+term)
	return out
}

func (d *Daemon) serveInboundSubnetTCP(
	ctx context.Context,
	bs *BufferedStream,
	target string,
	ticketSubnet *proto.SubnetPolicy,
	linkType proto.LinkType,
) {
	selfPolicy := d.GetSelfPolicy()
	lanSubnets := d.GetSelfLANSubnets()

	resolveCtx, cancelResolve := context.WithTimeout(ctx, 5*time.Second)
	validatedAddr, err := resolveAndValidateSubnetTarget(resolveCtx, target, selfPolicy.SubnetPolicy, ticketSubnet, lanSubnets)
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
	defer tcpConn.Close()
	if tc, ok := tcpConn.(*net.TCPConn); ok {
		applyInteractiveTCPSocketOptions(tc)
	}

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
