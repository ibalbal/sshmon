package netd

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/creack/pty"
	"sshmon/mesh/proto"
)

func (d *Daemon) startControlServer(socketPath string) error {
	parentDir := filepath.Dir(socketPath)
	if err := EnsureSecureDir(parentDir); err != nil {
		return err
	}
	_ = os.Remove(socketPath)

	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		return fmt.Errorf("listen control socket %s: %w", socketPath, err)
	}
	if err := os.Chmod(socketPath, 0600); err != nil {
		_ = ln.Close()
		return fmt.Errorf("chmod 0600 %s: %w", socketPath, err)
	}

	mux := http.NewServeMux()
	d.registerControlRoutes(mux)

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	d.controlLn = ln
	d.controlSrv = srv

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		_ = srv.Serve(ln)
	}()
	return nil
}

// ControlHandler builds and returns the HTTP handler for the local control API.
func (d *Daemon) ControlHandler() http.Handler {
	mux := http.NewServeMux()
	d.registerControlRoutes(mux)
	return mux
}

func (d *Daemon) registerControlRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/v1/status", d.handleControlStatus)
	mux.HandleFunc("/v1/shutdown", d.handleControlShutdown)
	mux.HandleFunc("/v1/auth/login", d.handleControlLogin)
	mux.HandleFunc("/v1/auth/register", d.handleControlRegister)
	mux.HandleFunc("/v1/auth/logout", d.handleControlLogout)
	mux.HandleFunc("/v1/self-policy", d.handleControlSelfPolicy)
	mux.HandleFunc("/v1/shares", d.handleControlCreateShare)
	mux.HandleFunc("/v1/shares/revoke", d.handleControlRevokeShare)
	mux.HandleFunc("/v1/grants/revoke", d.handleControlRevokeGrant)
	mux.HandleFunc("/v1/shares/redeem", d.handleControlRedeemShare)
	mux.HandleFunc("/v1/peers/ping", d.handleControlPingPeer)
	mux.HandleFunc("/v1/peers/refresh", d.handleControlRefreshPeers)
	mux.HandleFunc("/v1/peers/trust-key", d.handleControlTrustPeerKey)
	mux.HandleFunc("/v1/nodes/approve", d.handleControlApproveNode)
	mux.HandleFunc("/v1/snapshots/report", d.handleControlSnapshotsReport)
	mux.HandleFunc("/v1/watch/token", d.handleControlWatchToken)

	// Multiplexed CLI stream bridge endpoints over Unix Domain Socket
	mux.HandleFunc("/v1/bridge/tcp", d.handleBridgeTCP)
	mux.HandleFunc("/v1/bridge/metrics", d.handleBridgeMetrics)
	mux.HandleFunc("/v1/bridge/pty", d.handleBridgePTY)
	mux.HandleFunc("/v1/bridge/sftp", d.handleBridgeSFTP)
}

func writeControlJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeControlError(w http.ResponseWriter, code int, err error) {
	msg := "internal error"
	if err != nil && err.Error() != "" {
		msg = err.Error()
	}
	writeControlJSON(w, code, map[string]string{"error": msg})
}

func decodeControlBody(r *http.Request, dst any) error {
	defer r.Body.Close()
	return json.NewDecoder(io.LimitReader(r.Body, 1024*1024)).Decode(dst)
}

func (d *Daemon) handleControlStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	writeControlJSON(w, http.StatusOK, d.BuildStatus())
}

func (d *Daemon) handleControlShutdown(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
	go func() {
		time.Sleep(25 * time.Millisecond)
		if p, err := os.FindProcess(os.Getpid()); err == nil {
			_ = p.Signal(syscall.SIGTERM)
		}
		_ = d.Close()
	}()
}

type controlAuthReq struct {
	ServerURL  string `json:"serverUrl"`
	Username   string `json:"username"`
	Password   string `json:"password"`
	TOTPCode   string `json:"totpCode,omitempty"`
	DeviceName string `json:"deviceName"`
}

func (d *Daemon) handleControlLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req controlAuthReq
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	st, err := d.authenticate(r.Context(), false, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlRegister(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req controlAuthReq
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	st, err := d.authenticate(r.Context(), true, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	st, err := d.Logout()
	if err != nil {
		writeControlError(w, http.StatusInternalServerError, err)
		return
	}
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlSelfPolicy(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPut {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var policy proto.NodeSelfPolicy
	if err := decodeControlBody(r, &policy); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if err := d.SetSelfPolicyLocal(policy); err != nil {
		writeControlError(w, http.StatusInternalServerError, err)
		return
	}
	if serverURL, token, err := d.ensureFreshToken(r.Context()); err == nil {
		signedPolicy := policy
		if sp, serr := proto.SignNodeSelfPolicy(d.SelfNodeID(), policy, time.Now().Unix(), d.privKey); serr == nil {
			signedPolicy = sp
		}
		var updated proto.NodeInfo
		_ = d.doServerJSON(r.Context(), serverURL, token, http.MethodPut, "/api/v1/nodes/"+url.PathEscape(d.SelfNodeID())+"/policy", signedPolicy, &updated)
	}
	writeControlJSON(w, http.StatusOK, d.BuildStatus())
}

func (d *Daemon) handleControlTrustPeerKey(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		NodeID string `json:"nodeId"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.NodeID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("nodeId is required"))
		return
	}
	if err := d.TrustPeerKey(req.NodeID); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, d.BuildStatus())
}

func (d *Daemon) handleControlApproveNode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		NodeID   string `json:"nodeId"`
		Approved bool   `json:"approved"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.NodeID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("nodeId is required"))
		return
	}
	serverURL, token, err := d.ensureFreshToken(r.Context())
	if err != nil {
		writeControlError(w, http.StatusUnauthorized, err)
		return
	}
	var updated proto.NodeInfo
	if err := d.doServerJSON(r.Context(), serverURL, token, http.MethodPost, "/api/v1/nodes/"+url.PathEscape(strings.TrimSpace(req.NodeID))+"/approve", map[string]bool{
		"approved": req.Approved,
	}, &updated); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	_ = d.refreshDirectoryFromServer(r.Context())
	writeControlJSON(w, http.StatusOK, d.BuildStatus())
}

func (d *Daemon) handleControlCreateShare(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req proto.CreateShareRequest
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if req.NodeID == "" {
		req.NodeID = d.SelfNodeID()
	}
	serverURL, token, err := d.ensureFreshToken(r.Context())
	if err != nil {
		writeControlError(w, http.StatusUnauthorized, err)
		return
	}
	var created proto.ShareCodeInfo
	if err := d.doServerJSON(r.Context(), serverURL, token, http.MethodPost, "/api/v1/shares", req, &created); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	_ = d.refreshDirectoryFromServer(r.Context())
	writeControlJSON(w, http.StatusOK, created)
}

func (d *Daemon) handleControlRevokeShare(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ShareID string `json:"shareId"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.ShareID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("shareId is required"))
		return
	}
	d.RevokeGrantOrShare("", req.ShareID)

	if serverURL, token, err := d.ensureFreshToken(r.Context()); err == nil {
		if err := d.doServerJSON(r.Context(), serverURL, token, http.MethodPost, "/api/v1/shares/"+url.PathEscape(req.ShareID)+"/revoke", map[string]any{}, nil); err != nil {
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		_ = d.refreshDirectoryFromServer(r.Context())
	}
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (d *Daemon) handleControlRevokeGrant(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		GrantID string `json:"grantId"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.GrantID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("grantId is required"))
		return
	}
	d.RevokeGrantOrShare(req.GrantID, "")

	if serverURL, token, err := d.ensureFreshToken(r.Context()); err == nil {
		if err := d.doServerJSON(r.Context(), serverURL, token, http.MethodPost, "/api/v1/grants/"+url.PathEscape(req.GrantID)+"/revoke", map[string]any{}, nil); err != nil {
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		_ = d.refreshDirectoryFromServer(r.Context())
	}
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (d *Daemon) handleControlRedeemShare(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ServerURL string `json:"serverUrl"`
		Code      string `json:"code"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.Code) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("code is required"))
		return
	}
	serverURL, token, err := d.ensureFreshToken(r.Context())
	if err != nil {
		writeControlError(w, http.StatusUnauthorized, err)
		return
	}
	targetServer := serverURL
	if strings.TrimSpace(req.ServerURL) != "" {
		if norm, nerr := normalizeServerURL(req.ServerURL); nerr == nil {
			targetServer = norm
		}
	}
	var grant proto.ShareGrantInfo
	if err := d.doServerJSON(r.Context(), targetServer, token, http.MethodPost, "/api/v1/shares/redeem", proto.RedeemShareRequest{
		Code: strings.TrimSpace(req.Code),
	}, &grant); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	_ = d.refreshDirectoryFromServer(r.Context())
	writeControlJSON(w, http.StatusOK, grant)
}

func (d *Daemon) handleControlPingPeer(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		NodeID string `json:"nodeId"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.NodeID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("nodeId is required"))
		return
	}
	d.stateMu.RLock()
	_, known := d.peers[req.NodeID]
	d.stateMu.RUnlock()
	if !known {
		writeControlError(w, http.StatusNotFound, fmt.Errorf("unknown peer %q", req.NodeID))
		return
	}

	pingCtx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	st, _ := d.PingPeer(pingCtx, req.NodeID)
	cancel()
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlRefreshPeers(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if serverURL, _, err := d.ensureFreshToken(r.Context()); err == nil {
		nat, cands, subnets := d.refreshNATProbe(r.Context(), serverURL)
		_ = d.refreshDirectoryFromServer(r.Context())
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:       "hello",
			FromNodeID: d.SelfNodeID(),
			NATType:    nat,
			Endpoints:  cands,
			LANSubnets: subnets,
			Timestamp:  time.Now().Unix(),
		})
	}
	writeControlJSON(w, http.StatusOK, d.BuildStatus())
}

func (d *Daemon) handleControlSnapshotsReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req proto.SnapshotReportRequest
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if strings.TrimSpace(req.SourceNodeID) == "" {
		req.SourceNodeID = d.SelfNodeID()
	}
	if req.Hosts == nil {
		req.Hosts = []proto.ScalarHostSnapshot{}
	}

	var resp proto.SnapshotReportResponse
	status, err := d.doAuthedServerJSON(r.Context(), http.MethodPost, "/api/v1/snapshots/report", req, &resp)
	if err != nil {
		if status < 400 || status >= 600 {
			status = http.StatusBadGateway
		}
		writeControlError(w, status, err)
		return
	}
	writeControlJSON(w, http.StatusOK, resp)
}

func (d *Daemon) handleControlWatchToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	if r.Body != nil {
		_, _ = io.Copy(io.Discard, io.LimitReader(r.Body, 4096))
		_ = r.Body.Close()
	}

	var resp proto.WatchTokenResponse
	status, err := d.doAuthedServerJSON(r.Context(), http.MethodPost, "/api/v1/watch/token", map[string]any{}, &resp)
	if err != nil {
		if status < 400 || status >= 600 {
			status = http.StatusBadGateway
		}
		writeControlError(w, status, err)
		return
	}
	writeControlJSON(w, http.StatusOK, resp)
}

// ============================================================================
// Hijacked Unix Socket Stream Bridges (Server Side)
// ============================================================================

type hijackedUnixConn struct {
	net.Conn
	br *bufio.Reader
}

func (h *hijackedUnixConn) Read(p []byte) (int, error) {
	if h.br != nil && h.br.Buffered() > 0 {
		return h.br.Read(p)
	}
	return h.Conn.Read(p)
}

func upgradeUnixConn(w http.ResponseWriter) (*hijackedUnixConn, error) {
	rc := http.NewResponseController(w)
	conn, rw, err := rc.Hijack()
	if err != nil {
		return nil, err
	}
	resp := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n\r\n"
	if _, err := io.WriteString(conn, resp); err != nil {
		_ = conn.Close()
		return nil, err
	}
	var br *bufio.Reader
	if rw != nil {
		br = rw.Reader
	}
	return &hijackedUnixConn{Conn: conn, br: br}, nil
}

func bridgeHalfCloseBidirectional(uconn *hijackedUnixConn, qstream *trackedStream) {
	defer func() {
		_ = uconn.Close()
		_ = qstream.Close()
	}()

	done := make(chan struct{}, 2)

	// Local CLI Unix Socket -> Remote Peer QUIC Stream
	go func() {
		_, _ = io.Copy(qstream, uconn)
		_ = qstream.Close() // Sends QUIC STREAM FIN (write half-close)
		done <- struct{}{}
	}()

	// Remote Peer QUIC Stream -> Local CLI Unix Socket
	go func() {
		_, _ = io.Copy(uconn, qstream)
		if uc, ok := uconn.Conn.(*net.UnixConn); ok {
			_ = uc.CloseWrite()
		} else {
			_ = uconn.Close()
		}
		done <- struct{}{}
	}()

	<-done
	<-done
}

func (d *Daemon) handleBridgeTCP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	peerID := strings.TrimSpace(r.URL.Query().Get("peer"))
	target := strings.TrimSpace(r.URL.Query().Get("target"))
	if peerID == "" || target == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("peer and target query parameters are required"))
		return
	}

	qstream, _, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: target,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		_ = qstream.Close()
		return
	}
	bridgeHalfCloseBidirectional(uconn, qstream)
}

func (d *Daemon) handleBridgeMetrics(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	peerID := strings.TrimSpace(r.URL.Query().Get("peer"))
	if peerID == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("peer query parameter is required"))
		return
	}

	qstream, _, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		_ = qstream.Close()
		return
	}
	defer func() {
		_ = uconn.Close()
		qstream.CancelRead(0)
		_ = qstream.Close()
	}()

	// Watch for local CLI disconnect so QUIC stream is cancelled promptly
	closedLocal := make(chan struct{})
	go func() {
		var buf [64]byte
		for {
			if _, err := uconn.Read(buf[:]); err != nil {
				qstream.CancelRead(0)
				_ = qstream.Close()
				close(closedLocal)
				return
			}
		}
	}()

	_, _ = io.Copy(uconn, qstream)
	if uc, ok := uconn.Conn.(*net.UnixConn); ok {
		_ = uc.CloseWrite()
	}
	select {
	case <-closedLocal:
	case <-time.After(50 * time.Millisecond):
	}
}

func (d *Daemon) handleBridgePTY(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	q := r.URL.Query()
	peerID := strings.TrimSpace(q.Get("peer"))
	if peerID == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("peer query parameter is required"))
		return
	}
	cols := parseUint16Query(q.Get("cols"), 80)
	rows := parseUint16Query(q.Get("rows"), 24)
	term := sanitizeTerm(q.Get("term"))

	qstream, _, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY,
		Cols: cols,
		Rows: rows,
		Term: term,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		_ = qstream.Close()
		return
	}
	bridgeHalfCloseBidirectional(uconn, qstream)
}

func (d *Daemon) handleBridgeSFTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	peerID := strings.TrimSpace(r.URL.Query().Get("peer"))
	if peerID == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("peer query parameter is required"))
		return
	}

	qstream, _, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerSFTP,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConn(w)
	if err != nil {
		_ = qstream.Close()
		return
	}
	bridgeHalfCloseBidirectional(uconn, qstream)
}

// ============================================================================
// CLI Client Bridge Implementations (dial-tcp, stream-metrics, attach-pty)
// ============================================================================

type clientBridgeConn struct {
	net.Conn
	br *bufio.Reader
}

func (c *clientBridgeConn) Read(p []byte) (int, error) {
	return c.br.Read(p)
}

func (c *clientBridgeConn) CloseWrite() error {
	if uc, ok := c.Conn.(*net.UnixConn); ok {
		return uc.CloseWrite()
	}
	return nil
}

func dialControlBridge(ctx context.Context, controlSocket string, pathAndQuery string) (*clientBridgeConn, error) {
	sockPath := ExpandPath(controlSocket)
	if sockPath == "" {
		return nil, errors.New("--control-socket is required")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("connect control socket %s: %w", sockPath, err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://unix"+pathAndQuery, nil)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")

	if err := req.Write(conn); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("write bridge request: %w", err)
	}

	br := bufio.NewReaderSize(conn, 32*1024)
	resp, err := http.ReadResponse(br, req)
	if err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("read bridge response: %w", err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
		_ = resp.Body.Close()
		_ = conn.Close()
		var errObj struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(body, &errObj) == nil && errObj.Error != "" {
			return nil, errors.New(errObj.Error)
		}
		return nil, fmt.Errorf("bridge failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return &clientBridgeConn{Conn: conn, br: br}, nil
}

// RunDialTCP implements `sshmon-netd dial-tcp --control-socket <sock> --peer <nodeID> --target <host:port>`.
func RunDialTCP(ctx context.Context, controlSocket, peerID, target string, stdin io.Reader, stdout io.Writer) error {
	if strings.TrimSpace(peerID) == "" {
		return errors.New("--peer is required")
	}
	if strings.TrimSpace(target) == "" {
		return errors.New("--target is required")
	}
	q := url.Values{}
	q.Set("peer", peerID)
	q.Set("target", target)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/bridge/tcp?"+q.Encode())
	if err != nil {
		return err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	go func() {
		_, _ = io.Copy(bc, stdin)
		_ = bc.CloseWrite()
	}()

	_, err = io.Copy(stdout, bc)
	return err
}

// RunStreamMetrics implements `sshmon-netd stream-metrics --control-socket <sock> --peer <nodeID>`.
func RunStreamMetrics(ctx context.Context, controlSocket, peerID string, stdout io.Writer) error {
	if strings.TrimSpace(peerID) == "" {
		return errors.New("--peer is required")
	}
	q := url.Values{}
	q.Set("peer", peerID)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/bridge/metrics?"+q.Encode())
	if err != nil {
		return err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	_, err = io.Copy(stdout, bc)
	if errors.Is(err, net.ErrClosed) || ctx.Err() != nil {
		return nil
	}
	return err
}

// RunAttachPTY implements `sshmon-netd attach-pty --control-socket <sock> --peer <nodeID>`.
// Inspects stdin TTY window size via TIOCGWINSZ (fallback 80x24), listens for SIGWINCH to send PTYFrameResize,
// streams stdin/stdout via PTYFrameData, and returns the remote shell's exit code.
func RunAttachPTY(ctx context.Context, controlSocket, peerID string, stdin *os.File, stdout io.Writer) (int, error) {
	if strings.TrimSpace(peerID) == "" {
		return 1, errors.New("--peer is required")
	}

	cols := uint16(80)
	rows := uint16(24)
	var restoreRaw func()
	if stdin != nil {
		if ws, err := pty.GetsizeFull(stdin); err == nil {
			if ws.Cols > 0 {
				cols = ws.Cols
			}
			if ws.Rows > 0 {
				rows = ws.Rows
			}
			if restore, rerr := makeTerminalRaw(stdin); rerr == nil {
				restoreRaw = restore
			}
		}
	}
	if restoreRaw != nil {
		defer restoreRaw()
	}

	term := os.Getenv("TERM")
	if term == "" {
		term = "xterm-256color"
	}

	q := url.Values{}
	q.Set("peer", peerID)
	q.Set("cols", strconv.Itoa(int(cols)))
	q.Set("rows", strconv.Itoa(int(rows)))
	q.Set("term", term)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/bridge/pty?"+q.Encode())
	if err != nil {
		return 1, err
	}
	defer bc.Close()

	fw := NewPTYFrameWriter(bc)

	done := make(chan struct{})
	defer close(done)

	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-done:
		}
	}()

	// Watch SIGWINCH for live terminal resize events
	sigWinch := make(chan os.Signal, 2)
	signal.Notify(sigWinch, syscall.SIGWINCH)
	defer signal.Stop(sigWinch)

	go func() {
		for {
			select {
			case <-done:
				return
			case <-sigWinch:
				if stdin != nil {
					if ws, err := pty.GetsizeFull(stdin); err == nil && ws.Cols > 0 && ws.Rows > 0 {
						_ = fw.WriteResize(ws.Cols, ws.Rows)
					}
				}
			}
		}
	}()

	// Copy stdin -> PTYFrameData
	if stdin != nil {
		go func() {
			buf := make([]byte, 16*1024)
			for {
				n, rerr := stdin.Read(buf)
				if n > 0 {
					if werr := fw.WriteData(buf[:n]); werr != nil {
						return
					}
				}
				if rerr != nil {
					_ = bc.CloseWrite()
					return
				}
			}
		}()
	}

	// Read PTYFrameData / PTYFrameExit -> stdout
	for {
		ft, payload, err := ReadPTYFrame(bc)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return 1, errors.New("remote PTY closed without exit status")
			}
			return 1, err
		}
		switch ft {
		case proto.PTYFrameData:
			if len(payload) > 0 {
				if err := writeAll(stdout, payload); err != nil {
					return 1, err
				}
			}
		case proto.PTYFrameExit:
			var exitPayload PTYExitPayload
			if err := json.Unmarshal(payload, &exitPayload); err == nil {
				return exitPayload.ExitCode, nil
			}
			return 0, nil
		}
	}
}

// RunAttachSFTP implements `sshmon-netd attach-sftp --control-socket <sock> --peer <nodeID>`.
// Bridges raw SFTP v3 binary packets over stdin/stdout without TTY line discipline.
func RunAttachSFTP(ctx context.Context, controlSocket, peerID string, stdin io.Reader, stdout io.Writer) error {
	if strings.TrimSpace(peerID) == "" {
		return errors.New("--peer is required")
	}
	q := url.Values{}
	q.Set("peer", peerID)

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/bridge/sftp?"+q.Encode())
	if err != nil {
		return err
	}
	defer bc.Close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			_ = bc.Close()
		case <-stopWatch:
		}
	}()

	go func() {
		if stdin != nil {
			_, _ = io.Copy(bc, stdin)
		}
		_ = bc.CloseWrite()
	}()

	_, err = io.Copy(stdout, bc)
	if errors.Is(err, net.ErrClosed) || ctx.Err() != nil {
		return nil
	}
	return err
}
