package netd

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/user"
	"runtime"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/conn/sockopt"

	"sshmon/mesh/proto"
)

const (
	maxHostSSHBannerReadBytes = 4096
	maxHostSSHBannerLines     = 16
	hostSSHBannerReadTimeout  = 4 * time.Second
	hostSSHProbeDialTimeout   = 1500 * time.Millisecond
	hostSSHTunnelDialTimeout  = 5 * time.Second
)

// dialLocalHostSSH dials ONLY loopback 127.0.0.1:<port> (falling back to [::1]:<port>
// strictly on IPv4 dial error). It never resolves DNS and never dials non-loopback targets.
func dialLocalHostSSH(ctx context.Context, port int, dialTimeout time.Duration) (net.Conn, error) {
	if port <= 0 || port > 65535 {
		return nil, fmt.Errorf("invalid host SSH port %d", port)
	}
	portStr := strconv.Itoa(port)
	d4 := net.Dialer{Timeout: dialTimeout}
	conn, err4 := d4.DialContext(ctx, "tcp4", net.JoinHostPort("127.0.0.1", portStr))
	if err4 == nil {
		return conn, nil
	}
	if ctx.Err() != nil {
		return nil, err4
	}
	d6 := net.Dialer{Timeout: dialTimeout}
	conn6, err6 := d6.DialContext(ctx, "tcp6", net.JoinHostPort("::1", portStr))
	if err6 == nil {
		return conn6, nil
	}
	return nil, fmt.Errorf("local SSHD unreachable on 127.0.0.1:%d (%v) and [::1]:%d (%v)", port, err4, port, err6)
}

func sanitizeBannerString(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 255 {
		s = s[:255]
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if ch >= 0x20 && ch <= 0x7e {
			b.WriteByte(ch)
		}
	}
	return strings.TrimSpace(b.String())
}

// readAndVerifySSH2Banner reads server identification lines from conn up to 4KB / 16 lines
// before any client bytes are forwarded, requiring a valid SSH-2.0- banner line.
// It returns the sanitized banner string AND the exact raw bytes read (including any pipelined
// bytes buffered from the TCP socket) so the tunnel can replay them verbatim to the SSH client.
func readAndVerifySSH2Banner(conn net.Conn, timeout time.Duration) (string, []byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		return "", nil, err
	}
	defer func() {
		_ = conn.SetReadDeadline(time.Time{})
	}()

	br := bufio.NewReaderSize(conn, maxHostSSHBannerReadBytes)
	var raw []byte
	var matchedBanner string
	for lineIdx := 0; lineIdx < maxHostSSHBannerLines; lineIdx++ {
		var line []byte
		for {
			frag, err := br.ReadSlice('\n')
			if len(raw)+len(frag) > maxHostSSHBannerReadBytes {
				return "", nil, errors.New("local host SSH banner exceeded 4KB limit")
			}
			line = append(line, frag...)
			raw = append(raw, frag...)
			if err == nil {
				break
			}
			if errors.Is(err, bufio.ErrBufferFull) {
				continue
			}
			return "", nil, fmt.Errorf("read local SSH banner: %w", err)
		}
		trimmed := strings.TrimRight(string(line), "\r\n")
		if strings.HasPrefix(trimmed, "SSH-2.0-") {
			matchedBanner = sanitizeBannerString(trimmed)
			break
		}
		if strings.HasPrefix(trimmed, "SSH-") {
			return "", nil, fmt.Errorf("unsupported SSH protocol banner %q (SSH-2.0 required)", sanitizeBannerString(trimmed))
		}
	}
	if matchedBanner == "" {
		return "", nil, errors.New("local port did not present a valid SSH-2.0 banner")
	}
	if buffered := br.Buffered(); buffered > 0 {
		extra, _ := br.Peek(buffered)
		raw = append(raw, extra...)
	}
	return matchedBanner, raw, nil
}

// ProbeLocalHostSSH checks whether a real SSH-2.0 daemon is listening on loopback:<port>.
func ProbeLocalHostSSH(ctx context.Context, port int) proto.HostSSHProbeResponse {
	if port <= 0 || port > 65535 {
		return proto.HostSSHProbeResponse{
			Reachable: false,
			Port:      port,
			Banner:    "",
			Error:     fmt.Sprintf("hostSSHPort must be between 1 and 65535, got %d", port),
		}
	}
	if runtime.GOOS == "ios" {
		return proto.HostSSHProbeResponse{
			Reachable: false,
			Port:      port,
			Banner:    "",
			Error:     "local host SSHD is not supported on iOS",
		}
	}

	conn, err := dialLocalHostSSH(ctx, port, hostSSHProbeDialTimeout)
	if err != nil {
		return proto.HostSSHProbeResponse{
			Reachable: false,
			Port:      port,
			Banner:    "",
			Error:     err.Error(),
		}
	}
	defer conn.Close()

	banner, _, err := readAndVerifySSH2Banner(conn, 2*time.Second)
	if err != nil {
		return proto.HostSSHProbeResponse{
			Reachable: false,
			Port:      port,
			Banner:    "",
			Error:     err.Error(),
		}
	}
	return proto.HostSSHProbeResponse{
		Reachable: true,
		Port:      port,
		Banner:    banner,
		Error:     "",
	}
}

func localSSHUsername() string {
	if runtime.GOOS == "ios" {
		return ""
	}
	if u, err := user.Current(); err == nil && u != nil {
		name := u.Username
		if idx := strings.LastIndex(name, `\`); idx >= 0 {
			name = name[idx+1:]
		}
		if clean := proto.SanitizeHostSSHUser(name); clean != "" {
			return clean
		}
	}
	return proto.SanitizeHostSSHUser(os.Getenv("USER"))
}

func (d *Daemon) handleControlHostSSHProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	if strings.TrimSpace(q.Get("host")) != "" {
		writeControlError(w, http.StatusBadRequest, errors.New("host query parameter is forbidden; probe inspects loopback only"))
		return
	}
	port := d.GetSelfPolicy().EffectiveHostSSHPort()
	if rawPort := strings.TrimSpace(q.Get("port")); rawPort != "" {
		parsed, err := strconv.Atoi(rawPort)
		if err != nil || parsed <= 0 || parsed > 65535 {
			writeControlError(w, http.StatusBadRequest, errors.New("port must be an integer between 1 and 65535"))
			return
		}
		port = parsed
	}
	probeCtx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	writeControlJSON(w, http.StatusOK, ProbeLocalHostSSH(probeCtx, port))
}

func (d *Daemon) registerHostSSHStream(cancel context.CancelFunc) uint64 {
	d.aclMu.Lock()
	defer d.aclMu.Unlock()
	d.nextStreamSeq++
	id := d.nextStreamSeq
	if d.hostSSHStreams == nil {
		d.hostSSHStreams = make(map[uint64]context.CancelFunc)
	}
	d.hostSSHStreams[id] = cancel
	return id
}

func (d *Daemon) unregisterHostSSHStream(id uint64) {
	d.aclMu.Lock()
	delete(d.hostSSHStreams, id)
	d.aclMu.Unlock()
}

func (d *Daemon) terminateAllHostSSHStreams() {
	d.aclMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(d.hostSSHStreams))
	for id, fn := range d.hostSSHStreams {
		if fn != nil {
			cancels = append(cancels, fn)
		}
		delete(d.hostSSHStreams, id)
	}
	d.aclMu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (d *Daemon) serveInboundHostSSH(
	ctx context.Context,
	bs *BufferedStream,
	cancelStream context.CancelFunc,
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	ticketPayload *proto.GrantTicketPayload,
	linkType proto.LinkType,
) {
	regID := d.registerHostSSHStream(cancelStream)
	defer d.unregisterHostSSHStream(regID)

	selfPolicy := d.GetSelfPolicy()
	if runtime.GOOS == "ios" || !selfPolicy.AllowHostSSH {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "host SSH tunnel disabled by target node self-policy",
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	sid := sanitizePTYSessionID(req.SessionID)
	if req.Resumable && sid != "" && d.resumableManager != nil {
		existing, lerr := d.resumableManager.lookupExisting(sid, proto.StreamHostSSH, callerPub)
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

	port := selfPolicy.EffectiveHostSSHPort()

	tcpConn, err := dialLocalHostSSH(ctx, port, hostSSHTunnelDialTimeout)
	if err != nil {
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("dial local host SSH on port %d: %v", port, err),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}
	if tc, ok := tcpConn.(*net.TCPConn); ok {
		sockopt.ApplyInteractiveTCP(tc)
	}

	// Protocol-level SSH-2.0 enforcement: verify the local loopback service presents a genuine
	// SSH-2.0 banner BEFORE acknowledging the stream or forwarding a single byte from the peer!
	_, initialBannerBytes, err := readAndVerifySSH2Banner(tcpConn, hostSSHBannerReadTimeout)
	if err != nil {
		_ = tcpConn.Close()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    fmt.Sprintf("local host SSH verification failed on port %d: %v", port, err),
			LinkType: linkType,
		})
		_ = bs.Close()
		return
	}

	// Re-check policy right before going live in case kill-switch raced with handshake.
	if ctx.Err() != nil || !d.GetSelfPolicy().AllowHostSSH {
		_ = tcpConn.Close()
		_ = WriteJSONLine(bs, proto.StreamOpenResponse{
			OK:       false,
			Error:    "host SSH tunnel disabled by target node self-policy",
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
		sess, rerr := d.resumableManager.registerNew(sid, proto.StreamHostSSH, port, callerPub, grantID, shareID, tcpConn, initialBannerBytes)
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
	if err := writeAll(bs, initialBannerBytes); err != nil {
		_ = bs.Close()
		return
	}

	done := make(chan struct{}, 2)
	stopWatch := make(chan struct{})
	defer close(stopWatch)

	// Force-close local TCP socket and QUIC stream immediately on grant_revoked / kill-switch / shutdown.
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

	// Peer QUIC Stream -> Local Loopback SSHD (64KB buffer)
	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(tcpConn, bs, buf)
		if tc, ok := tcpConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()

	// Local Loopback SSHD -> Peer QUIC Stream (64KB buffer)
	go func() {
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(bs, tcpConn, buf)
		_ = bs.Close()
		done <- struct{}{}
	}()

	<-done
	<-done
}
