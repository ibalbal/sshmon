package netd

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/quic-go/quic-go"
	"sshmon/mesh/proto"
)

const controlTokenHeader = "X-SSHMon-Control-Token"

type closeWriter interface {
	CloseWrite() error
}

func generateControlToken() string {
	var b [32]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("tok-%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b[:])
}

func (d *Daemon) startControlServer(socketPath string) error {
	ln, requireToken, err := listenControl(socketPath)
	if err != nil {
		return err
	}

	d.controlRequireToken = requireToken
	if (requireToken || runtime.GOOS == "windows") && d.cfg.StateDir != "" {
		tok := generateControlToken()
		d.controlToken = tok
		if err := WriteSecureFile(filepath.Join(d.cfg.StateDir, controlTokenFile), []byte(tok+"\n")); err != nil {
			_ = ln.Close()
			return fmt.Errorf("write control token: %w", err)
		}
	}

	mux := http.NewServeMux()
	d.registerControlRoutes(mux)

	var handler http.Handler = mux
	if d.controlRequireToken && d.controlToken != "" {
		handler = d.controlTokenMiddleware(mux)
	}

	srv := &http.Server{
		Handler:           handler,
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

func (d *Daemon) controlTokenMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got := strings.TrimSpace(r.Header.Get(controlTokenHeader))
		if subtle.ConstantTimeCompare([]byte(got), []byte(d.controlToken)) != 1 {
			writeControlError(w, http.StatusUnauthorized, errors.New("missing or invalid control token"))
			return
		}
		next.ServeHTTP(w, r)
	})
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
	mux.HandleFunc("/v1/host-ssh/probe", d.handleControlHostSSHProbe)
	mux.HandleFunc("/v1/shares", d.handleControlCreateShare)
	mux.HandleFunc("/v1/shares/revoke", d.handleControlRevokeShare)
	mux.HandleFunc("/v1/grants/revoke", d.handleControlRevokeGrant)
	mux.HandleFunc("/v1/shares/redeem", d.handleControlRedeemShare)
	mux.HandleFunc("/v1/peers/ping", d.handleControlPingPeer)
	mux.HandleFunc("/v1/peers/upgrade", d.handleControlUpgradePeer)
	mux.HandleFunc("/v1/peers/refresh", d.handleControlRefreshPeers)
	mux.HandleFunc("/v1/peers/trust-key", d.handleControlTrustPeerKey)
	mux.HandleFunc("/v1/net-prefs", d.handleControlNetPrefs)
	mux.HandleFunc("/v1/network-changed", d.handleControlNetworkChanged)
	mux.HandleFunc("/v1/hibernate", d.handleControlHibernate)
	mux.HandleFunc("/v1/wake", d.handleControlWake)
	mux.HandleFunc("/v1/forwards", d.handleControlForwards)
	mux.HandleFunc("/v1/forwards/start", d.handleControlForwardStart)
	mux.HandleFunc("/v1/forwards/stop", d.handleControlForwardStop)
	mux.HandleFunc("/v1/nodes/approve", d.handleControlApproveNode)
	mux.HandleFunc("/v1/nodes/delete", d.handleControlDeleteNode)
	mux.HandleFunc("/v1/snapshots/report", d.handleControlSnapshotsReport)
	mux.HandleFunc("/v1/watch/token", d.handleControlWatchToken)

	// Multiplexed CLI stream bridge endpoints over Unix Domain Socket
	mux.HandleFunc("/v1/bridge/tcp", d.handleBridgeTCP)
	mux.HandleFunc("/v1/bridge/host-ssh", d.handleBridgeHostSSH)
	mux.HandleFunc("/v1/bridge/metrics", d.handleBridgeMetrics)
	mux.HandleFunc("/v1/bridge/pty", d.handleBridgePTY)
	mux.HandleFunc("/v1/bridge/sftp", d.handleBridgeSFTP)

	// Built-in native SSH engine endpoints & hijacked stream bridges
	d.registerNativeSSHRoutes(mux)

	// Canonical AirTTY Agent Protocol v1 broker & local PTY control endpoints
	d.registerAgentBrokerRoutes(mux)

	// M2/M3 local worktree, autopilot, and diff control endpoints
	d.registerWorkspaceControlRoutes(mux)

	// M4 cross-machine DAG orchestration, scoring, hot handoff, and read-only AIOps endpoints
	d.registerOrchestrationControlRoutes(mux)

	// M5 agent structured transports, transcript ring, and opt-in sandbox planner endpoints
	d.registerM5ControlRoutes(mux)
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

type controlStatusResponse struct {
	proto.DaemonStatus
	ActivePTYCount int `json:"activePTYCount"`
}

func (d *Daemon) activePTYCount() int {
	if d == nil || d.ptyManager == nil {
		return 0
	}
	return d.ptyManager.ActiveCount()
}

func (d *Daemon) withActivePTYCount(st proto.DaemonStatus) controlStatusResponse {
	return controlStatusResponse{
		DaemonStatus:   st,
		ActivePTYCount: d.activePTYCount(),
	}
}

func (d *Daemon) buildControlStatus() controlStatusResponse {
	return d.withActivePTYCount(d.BuildStatus())
}

func (d *Daemon) handleControlStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
}

func (d *Daemon) handleControlShutdown(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
	go func() {
		time.Sleep(25 * time.Millisecond)
		d.RequestShutdown()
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

func writeControlLoginError(w http.ResponseWriter, err error) {
	status := http.StatusBadRequest
	msg := "internal error"
	if err != nil && err.Error() != "" {
		msg = err.Error()
	}
	var apiErr *ServerAPIError
	if errors.As(err, &apiErr) && apiErr != nil {
		switch apiErr.StatusCode {
		case http.StatusUnauthorized, http.StatusForbidden, http.StatusTooManyRequests:
			status = apiErr.StatusCode
		}
		if apiErr.Message != "" {
			msg = apiErr.Message
		}
		if apiErr.TOTPRequired {
			writeControlJSON(w, status, map[string]any{
				"error":        msg,
				"totpRequired": true,
			})
			return
		}
	}
	writeControlJSON(w, status, map[string]string{"error": msg})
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
		writeControlLoginError(w, err)
		return
	}
	writeControlJSON(w, http.StatusOK, d.withActivePTYCount(st))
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
	writeControlJSON(w, http.StatusOK, d.withActivePTYCount(st))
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
	writeControlJSON(w, http.StatusOK, d.withActivePTYCount(st))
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
	if _, err := proto.ValidateHostSSHPort(policy.HostSSHPort); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	prevPolicy := d.GetSelfPolicy()
	if err := d.SetSelfPolicyLocal(policy); err != nil {
		writeControlError(w, http.StatusInternalServerError, err)
		return
	}
	effective := d.GetSelfPolicy()
	if serverURL, token, err := d.ensureFreshToken(r.Context()); err == nil {
		signedPolicy := effective
		if sp, serr := proto.SignNodeSelfPolicy(d.SelfNodeID(), effective, time.Now().Unix(), d.privKey); serr == nil {
			signedPolicy = sp
		}
		var rawUpdated map[string]json.RawMessage
		statusCode, syncErr := d.doServerJSONWithStatus(
			r.Context(),
			serverURL,
			token,
			http.MethodPut,
			"/api/v1/nodes/"+url.PathEscape(d.SelfNodeID())+"/policy",
			signedPolicy,
			&rawUpdated,
		)
		if effective.AllowHostSSH {
			if syncErr == nil {
				rawVal, hasHostSSHKey := rawUpdated["allowHostSSH"]
				if !hasHostSSHKey {
					_ = d.SetSelfPolicyLocal(prevPolicy)
					writeControlError(w, http.StatusConflict, errors.New("协调服务器版本过旧，暂不支持本机 SSH 隧道同步，请先升级部署新版 sshmon-server"))
					return
				}
				var srvAllow bool
				if err := json.Unmarshal(rawVal, &srvAllow); err == nil && !srvAllow {
					_ = d.SetSelfPolicyLocal(prevPolicy)
					writeControlError(w, http.StatusConflict, errors.New("协调服务器未启用本机 SSH 隧道策略，请检查服务端版本或节点状态"))
					return
				}
			} else if statusCode >= 400 && statusCode < 500 {
				_ = d.SetSelfPolicyLocal(prevPolicy)
				if statusCode == http.StatusForbidden {
					writeControlError(w, http.StatusConflict, fmt.Errorf("协调服务器拒绝了本机 SSH 隧道签名（通常因服务端尚未升级至新版 sshmon-server）：%w", syncErr))
					return
				}
				writeControlError(w, statusCode, syncErr)
				return
			}
		}
		if effective.AllowLocalForwards {
			if syncErr == nil {
				rawVal, hasLFKey := rawUpdated["allowLocalForwards"]
				if !hasLFKey {
					_ = d.SetSelfPolicyLocal(prevPolicy)
					writeControlError(w, http.StatusConflict, errors.New("协调服务器版本过旧，暂不支持本机端口转发策略同步，请先升级部署新版 sshmon-server"))
					return
				}
				var srvAllow bool
				if err := json.Unmarshal(rawVal, &srvAllow); err == nil && !srvAllow {
					_ = d.SetSelfPolicyLocal(prevPolicy)
					writeControlError(w, http.StatusConflict, errors.New("协调服务器未启用本机端口转发策略，请检查服务端版本或节点状态"))
					return
				}
			} else if statusCode >= 400 && statusCode < 500 {
				_ = d.SetSelfPolicyLocal(prevPolicy)
				writeControlError(w, statusCode, syncErr)
				return
			}
		}
	}
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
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
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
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
	var updated proto.NodeInfo
	status, err := d.doAuthedServerJSON(r.Context(), http.MethodPost, "/api/v1/nodes/"+url.PathEscape(strings.TrimSpace(req.NodeID))+"/approve", map[string]bool{
		"approved": req.Approved,
	}, &updated)
	if err != nil {
		if status < 400 || status >= 600 {
			status = http.StatusBadGateway
		}
		writeControlError(w, status, err)
		return
	}
	_ = d.refreshDirectoryFromServer(r.Context())
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
}

func (d *Daemon) handleControlDeleteNode(w http.ResponseWriter, r *http.Request) {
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
	nodeID := strings.TrimSpace(req.NodeID)
	if nodeID == d.SelfNodeID() {
		writeControlError(w, http.StatusBadRequest, errors.New("无法移除当前正在使用的本机节点，如需退出请使用退出登录"))
		return
	}
	hadLocal := d.hasPeerOrPin(nodeID)
	status, err := d.doAuthedServerJSON(r.Context(), http.MethodDelete, "/api/v1/nodes/"+url.PathEscape(nodeID), nil, nil)
	if err != nil {
		if status != http.StatusNotFound || !hadLocal {
			if status < 400 || status >= 600 {
				status = http.StatusBadGateway
			}
			writeControlError(w, status, err)
			return
		}
	}
	d.RemovePeerLocal(nodeID)
	_ = d.refreshDirectoryFromServer(r.Context())
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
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
		NodeID       string `json:"nodeId"`
		PreferCached bool   `json:"preferCached,omitempty"`
		MaxAgeMs     int64  `json:"maxAgeMs,omitempty"`
	}
	if err := decodeControlBody(r, &req); err != nil || strings.TrimSpace(req.NodeID) == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("nodeId is required"))
		return
	}
	peerID := strings.TrimSpace(req.NodeID)
	if peerID == d.SelfNodeID() {
		writeControlError(w, http.StatusBadRequest, errors.New(errSelfPeerTunnel))
		return
	}
	d.stateMu.RLock()
	_, known := d.peers[peerID]
	d.stateMu.RUnlock()
	if !known {
		writeControlError(w, http.StatusNotFound, fmt.Errorf("unknown peer %q", peerID))
		return
	}

	maxAge := time.Duration(req.MaxAgeMs) * time.Millisecond
	pingCtx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	st, _ := d.PingPeerWithOptions(pingCtx, peerID, req.PreferCached, maxAge)
	cancel()
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlUpgradePeer(w http.ResponseWriter, r *http.Request) {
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
	upCtx, cancel := context.WithTimeout(r.Context(), 6*time.Second)
	st, err := d.UpgradePeerToDirect(upCtx, strings.TrimSpace(req.NodeID))
	cancel()
	if err != nil {
		writeControlError(w, http.StatusNotFound, err)
		return
	}
	writeControlJSON(w, http.StatusOK, st)
}

func (d *Daemon) handleControlNetPrefs(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		writeControlJSON(w, http.StatusOK, d.GetNetPreferences())
	case http.MethodPut, http.MethodPost:
		prefs := d.GetNetPreferences()
		if err := decodeControlBody(r, &prefs); err != nil {
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		st, err := d.UpdateNetPreferences(r.Context(), prefs)
		if err != nil {
			writeControlError(w, http.StatusBadRequest, err)
			return
		}
		writeControlJSON(w, http.StatusOK, d.withActivePTYCount(st))
	default:
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func (d *Daemon) handleControlNetworkChanged(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	go d.HandleNetworkChanged(d.ctx)
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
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
	writeControlJSON(w, http.StatusOK, d.buildControlStatus())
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
	return upgradeUnixConnWithHeaders(w, nil)
}

func upgradeUnixConnWithHeaders(w http.ResponseWriter, extraHeaders map[string]string) (*hijackedUnixConn, error) {
	rc := http.NewResponseController(w)
	conn, rw, err := rc.Hijack()
	if err != nil {
		return nil, err
	}
	var sb strings.Builder
	sb.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n")
	if len(extraHeaders) > 0 {
		keys := make([]string, 0, len(extraHeaders))
		for k := range extraHeaders {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			sb.WriteString(k)
			sb.WriteString(": ")
			sb.WriteString(extraHeaders[k])
			sb.WriteString("\r\n")
		}
	}
	sb.WriteString("\r\n")
	if _, err := io.WriteString(conn, sb.String()); err != nil {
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

	// Local CLI Unix Socket -> Remote Peer QUIC Stream (64KB buffer for high throughput)
	go func() {
		buf := make([]byte, 64*1024)
		_, err := io.CopyBuffer(qstream, uconn, buf)
		if err != nil {
			qstream.CancelRead(0)
			_ = qstream.Close()
			_ = uconn.Close()
		} else {
			_ = qstream.CloseWrite() // Sends QUIC STREAM FIN / ResumableFrameHalfClose
		}
		done <- struct{}{}
	}()

	// Remote Peer QUIC Stream -> Local CLI Unix Socket (64KB buffer)
	go func() {
		buf := make([]byte, 64*1024)
		_, err := io.CopyBuffer(uconn, qstream, buf)
		if err != nil {
			// Propagate QUIC transport/stream failure immediately instead of hanging local stdin copy.
			_ = uconn.Close()
			_ = qstream.Close()
		} else if cw, ok := uconn.Conn.(closeWriter); ok {
			_ = cw.CloseWrite()
		} else {
			_ = uconn.Close()
		}
		done <- struct{}{}
	}()

	<-done
	<-done
}

const bridgeLinkTypeHeader = "X-SSHMon-Link-Type"

func linkTypeHeaders(lt proto.LinkType) map[string]string {
	if lt == "" {
		return nil
	}
	return map[string]string{
		bridgeLinkTypeHeader: string(lt),
	}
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

	qstream, resp, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: target,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConnWithHeaders(w, linkTypeHeaders(resp.LinkType))
	if err != nil {
		_ = qstream.Close()
		return
	}
	bridgeHalfCloseBidirectional(uconn, qstream)
}

func (d *Daemon) handleBridgeHostSSH(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	peerID := strings.TrimSpace(r.URL.Query().Get("peer"))
	if peerID == "" {
		writeControlError(w, http.StatusBadRequest, errors.New("peer query parameter is required"))
		return
	}

	qstream, resp, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamHostSSH,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConnWithHeaders(w, linkTypeHeaders(resp.LinkType))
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

	qstream, resp, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConnWithHeaders(w, linkTypeHeaders(resp.LinkType))
	if err != nil {
		_ = qstream.Close()
		return
	}

	var streamMu sync.Mutex
	curStream := qstream
	defer func() {
		_ = uconn.Close()
		streamMu.Lock()
		s := curStream
		streamMu.Unlock()
		if s != nil {
			s.CancelRead(0)
			_ = s.Close()
		}
	}()

	// Watch for local CLI disconnect so the active QUIC stream is cancelled promptly
	closedLocal := make(chan struct{})
	var localClosed atomic.Bool
	go func() {
		var buf [64]byte
		for {
			if _, err := uconn.Read(buf[:]); err != nil {
				localClosed.Store(true)
				streamMu.Lock()
				s := curStream
				streamMu.Unlock()
				if s != nil {
					s.CancelRead(0)
					_ = s.Close()
				}
				close(closedLocal)
				return
			}
		}
	}()

	// If started on LinkRelay or a non-optimal direct path, transparently hot-migrate on upgrade!
	for {
		streamMu.Lock()
		s := curStream
		streamMu.Unlock()
		if s == nil {
			break
		}

		var migrated atomic.Bool
		var stopWatch chan struct{}
		var unsub func()
		if s.entry != nil && s.entry.canUpgradeToBetterDirect() {
			var upCh <-chan struct{}
			upCh, unsub = d.subscribeConnUpgrade(peerID, s.entry)
			stopWatch = make(chan struct{})
			go func(active *trackedStream, done <-chan struct{}) {
				select {
				case <-upCh:
					migrated.Store(true)
					active.CancelRead(0)
					_ = active.Close()
				case <-done:
				}
			}(s, stopWatch)
		}

		_, _ = io.Copy(uconn, s)
		if stopWatch != nil {
			close(stopWatch)
		}
		if unsub != nil {
			unsub()
		}

		if migrated.Load() && !localClosed.Load() {
			nextCtx, cancelNext := context.WithTimeout(d.ctx, 5*time.Second)
			nextStream, _, nextErr := d.OpenPeerStream(nextCtx, peerID, proto.StreamOpenRequest{
				Kind: proto.StreamPeerMetrics,
			})
			cancelNext()
			if nextErr == nil && nextStream != nil {
				streamMu.Lock()
				curStream = nextStream
				streamMu.Unlock()
				s.CancelRead(0)
				_ = s.Close()
				continue
			}
		}
		break
	}

	if cw, ok := uconn.Conn.(closeWriter); ok {
		_ = cw.CloseWrite()
	}
	select {
	case <-closedLocal:
	case <-time.After(50 * time.Millisecond):
	}
}

func parseUint64Query(raw string) uint64 {
	v, err := strconv.ParseUint(strings.TrimSpace(raw), 10, 64)
	if err != nil {
		return 0
	}
	return v
}

func sanitizePTYClientInstanceID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.') {
			return ""
		}
	}
	return s
}

func newPTYClientInstanceID() string {
	var b [12]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("cli-%d", time.Now().UnixNano())
	}
	return "cli-" + hex.EncodeToString(b[:])
}

func shouldUseRelayPTYHotMigrationBridge(sessionID string, entry *peerConnEntry) bool {
	return sessionID != "" && entry != nil && entry.linkType == proto.LinkRelay
}

func sanitizeTerminalNoticeText(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			continue
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

func formatPTYControlDeniedNotice(ctrl proto.PTYControlPayload) string {
	reason := sanitizeTerminalNoticeText(ctrl.Reason)
	if reason == "" {
		reason = "write control is held by another attachment"
	}
	device := sanitizeTerminalNoticeText(ctrl.ControllerDeviceName)
	if device != "" {
		return fmt.Sprintf("\r\n[sshmon] read-only observer (%s; controller: %s)\r\n", reason, device)
	}
	return fmt.Sprintf("\r\n[sshmon] read-only observer (%s)\r\n", reason)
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
	sessionID := sanitizePTYSessionID(q.Get("sessionId"))
	resumeOffset := parseUint64Query(q.Get("resumeOffset"))
	clientInstanceID := sanitizePTYClientInstanceID(q.Get("clientInstanceId"))
	var attachMode string
	if rawAttachMode := strings.TrimSpace(q.Get("attachMode")); rawAttachMode != "" {
		var modeErr error
		attachMode, modeErr = normalizePTYAttachMode(rawAttachMode)
		if modeErr != nil {
			writeControlError(w, http.StatusBadRequest, modeErr)
			return
		}
	}

	qstream, resp, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		Cols:             cols,
		Rows:             rows,
		Term:             term,
		SessionID:        sessionID,
		ResumeOffset:     resumeOffset,
		AttachMode:       attachMode,
		ClientInstanceID: clientInstanceID,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	headers := map[string]string{
		"X-SSHMon-Resumed":        strconv.FormatBool(resp.Resumed),
		"X-SSHMon-Base-Offset":    strconv.FormatUint(resp.BaseOffset, 10),
		"X-SSHMon-Current-Offset": strconv.FormatUint(resp.CurrentOffset, 10),
	}
	if resp.LinkType != "" {
		headers[bridgeLinkTypeHeader] = string(resp.LinkType)
	}
	if resp.Role != "" {
		headers["X-SSHMon-Role"] = resp.Role
	}
	if resp.WriteMode != "" {
		headers["X-SSHMon-Write-Mode"] = resp.WriteMode
	}
	uconn, err := upgradeUnixConnWithHeaders(w, headers)
	if err != nil {
		_ = qstream.Close()
		return
	}
	if shouldUseRelayPTYHotMigrationBridge(sessionID, qstream.entry) {
		upCh, unsub := d.subscribeConnUpgrade(peerID, qstream.entry)
		defer unsub()
		bridgeRelayPTYWithHotMigration(uconn, qstream, upCh)
		return
	}
	bridgeHalfCloseBidirectional(uconn, qstream)
}

type ptyMigrateStream interface {
	io.ReadWriteCloser
	CancelRead(quic.StreamErrorCode)
	SetWriteDeadline(time.Time) error
}

func closeWriteIfSupported(c net.Conn) {
	if h, ok := c.(*hijackedUnixConn); ok {
		c = h.Conn
	}
	if cw, ok := c.(closeWriter); ok {
		_ = cw.CloseWrite()
	}
}

// bridgeRelayPTYWithHotMigration bridges a resumable PEER_PTY stream frame-by-frame so that
// as soon as peerID upgrades (LinkRelay -> LinkDirect or worse-tier Direct -> better-tier Direct),
// the bridge stops cleanly at a frame boundary, emits PTYFrameMigrate (telling attach-pty to
// reattach immediately at 0ms onto the better connection), flushes any in-flight client input
// frames to the old stream, and closes the old stream cleanly.
func bridgeRelayPTYWithHotMigration(uconn *hijackedUnixConn, qstream *trackedStream, upgradeCh <-chan struct{}) {
	bridgeRelayPTYStreamWithHotMigration(uconn, qstream, upgradeCh)
}

func bridgeRelayPTYStreamWithHotMigration(uconn net.Conn, qstream ptyMigrateStream, upgradeCh <-chan struct{}) {
	defer func() {
		_ = uconn.Close()
		_ = qstream.Close()
	}()

	var migrating atomic.Bool
	bridgeDone := make(chan struct{})
	defer close(bridgeDone)

	go func() {
		select {
		case <-upgradeCh:
			migrating.Store(true)
			// Cancel ONLY the read half so the outbound loop exits at a frame boundary
			// while keeping the write half open long enough to flush in-flight stdin frames.
			qstream.CancelRead(0)
		case <-bridgeDone:
		}
	}()

	// Local CLI Unix Socket -> Remote Peer QUIC Stream (buffered reader + hoisted frame writer)
	inDone := make(chan struct{})
	go func() {
		defer close(inDone)
		ubr := bufio.NewReaderSize(uconn, 32*1024)
		qfw := NewPTYFrameWriter(qstream)
		scratch := make([]byte, 0, 4096)
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, scratch, err = ReadPTYFrameInto(ubr, scratch)
			if err != nil {
				if !migrating.Load() {
					qstream.CancelRead(0)
					_ = qstream.Close()
				}
				return
			}
			if migrating.Load() && ft == proto.PTYFramePing {
				// No need to ping a stream we are actively migrating off.
				continue
			}
			if err := qfw.WriteFrame(ft, payload); err != nil {
				return
			}
		}
	}()

	// Remote Peer QUIC Stream -> Local CLI Unix Socket (frame-aligned for zero partial corruption)
	ufw := NewPTYFrameWriter(uconn)
	outScratch := make([]byte, 0, 16*1024)
	remoteExited := false
	for {
		var ft byte
		var payload []byte
		var err error
		ft, payload, outScratch, err = ReadPTYFrameInto(qstream, outScratch)
		if err != nil {
			break
		}
		if err := ufw.WriteFrame(ft, payload); err != nil {
			_ = qstream.Close()
			break
		}
		if ft == proto.PTYFrameExit {
			remoteExited = true
			break
		}
	}

	if migrating.Load() && !remoteExited {
		_ = uconn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
		_ = ufw.WriteFrame(proto.PTYFrameMigrate, nil)
		// Half-close write to CLI so it receives PTYFrameMigrate and closes its write side,
		// while giving inDone a brief grace window to drain already-buffered stdin frames to qstream.
		closeWriteIfSupported(uconn)
		_ = uconn.SetReadDeadline(time.Now().Add(250 * time.Millisecond))
		_ = qstream.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
		<-inDone
	}
	_ = uconn.Close()
	_ = qstream.Close()
	<-inDone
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

	qstream, resp, err := d.OpenPeerStream(r.Context(), peerID, proto.StreamOpenRequest{
		Kind: proto.StreamPeerSFTP,
	})
	if err != nil {
		writeControlError(w, http.StatusBadGateway, err)
		return
	}

	uconn, err := upgradeUnixConnWithHeaders(w, linkTypeHeaders(resp.LinkType))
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
	br      *bufio.Reader
	headers http.Header
}

func (c *clientBridgeConn) Read(p []byte) (int, error) {
	return c.br.Read(p)
}

func (c *clientBridgeConn) CloseWrite() error {
	if cw, ok := c.Conn.(closeWriter); ok {
		return cw.CloseWrite()
	}
	return nil
}

func resolveClientControlToken(controlSocket string) string {
	if tok := strings.TrimSpace(os.Getenv("SSHMON_CONTROL_TOKEN")); tok != "" {
		return tok
	}
	sockPath := ExpandPath(controlSocket)
	if sockPath != "" && !strings.HasPrefix(strings.ToLower(sockPath), "tcp://") && !strings.HasPrefix(sockPath, "127.0.0.1:") {
		if raw, err := os.ReadFile(filepath.Join(filepath.Dir(sockPath), controlTokenFile)); err == nil {
			if tok := strings.TrimSpace(string(raw)); tok != "" {
				return tok
			}
		}
	}
	return ""
}

func dialControlBridge(ctx context.Context, controlSocket string, pathAndQuery string) (*clientBridgeConn, error) {
	conn, err := dialControl(ctx, controlSocket)
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://unix"+pathAndQuery, nil)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	if tok := resolveClientControlToken(controlSocket); tok != "" {
		req.Header.Set(controlTokenHeader, tok)
	}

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
	return &clientBridgeConn{Conn: conn, br: br, headers: resp.Header}, nil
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

// RunDialHostSSH implements `sshmon-netd dial-host-ssh --control-socket <sock> --peer <nodeID>`.
// Opens a Mesh HOST_SSH stream directly to the peer's configured loopback SSHD and bridges stdin/stdout.
func RunDialHostSSH(ctx context.Context, controlSocket, peerID string, stdin io.Reader, stdout io.Writer) error {
	if strings.TrimSpace(peerID) == "" {
		return errors.New("--peer is required")
	}
	q := url.Values{}
	q.Set("peer", strings.TrimSpace(peerID))

	bc, err := dialControlBridge(ctx, controlSocket, "/v1/bridge/host-ssh?"+q.Encode())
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
	return RunAttachPTYWithSession(ctx, controlSocket, peerID, "", stdin, stdout)
}

func isFatalPTYAttachError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	fatalTokens := []string{
		"unauthorized",
		"revoked",
		"disabled by target node",
		"does not allow host pty",
		"different peer identity",
		"unknown peer",
		"has been closed",
		"session expired",
		"安全拦截",
		"审批",
		"--peer is required",
		"--control-socket is required",
	}
	for _, tok := range fatalTokens {
		if strings.Contains(lower, tok) {
			return true
		}
	}
	return false
}

// RunAttachPTYWithSession attaches to a remote PEER_PTY stream. When sessionID is non-empty,
// the remote daemon maintains a persistent PTY with a replay ring buffer so transient
// QUIC / Wi-Fi / relay interruptions transparently reattach without killing the remote shell.
func RunAttachPTYWithSession(ctx context.Context, controlSocket, peerID, sessionID string, stdin *os.File, stdout io.Writer) (int, error) {
	return runAttachPTYWithDialer(ctx, peerID, sessionID, stdin, stdout, func(dialCtx context.Context, pathAndQuery string) (*clientBridgeConn, error) {
		return dialControlBridge(dialCtx, controlSocket, pathAndQuery)
	})
}

func runAttachPTYWithDialer(
	ctx context.Context,
	peerID, sessionID string,
	stdin *os.File,
	stdout io.Writer,
	dialFn func(context.Context, string) (*clientBridgeConn, error),
) (int, error) {
	if strings.TrimSpace(peerID) == "" {
		return 1, errors.New("--peer is required")
	}
	sessionID = sanitizePTYSessionID(sessionID)

	currentWinSize := func() (uint16, uint16) {
		cols, rows := uint16(80), uint16(24)
		if stdin != nil {
			if c, r, ok := getTerminalSize(stdin); ok {
				if c > 0 {
					cols = c
				}
				if r > 0 {
					rows = r
				}
			}
		}
		return cols, rows
	}

	var restoreRaw func()
	if stdin != nil {
		if _, _, ok := getTerminalSize(stdin); ok {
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

	// Single persistent stdin reader & terminal resize watcher shared across seamless reconnections.
	stdinCh := make(chan []byte, 64)
	stdinEOF := make(chan struct{})
	if stdin != nil {
		go func() {
			defer close(stdinEOF)
			buf := make([]byte, 16*1024)
			for {
				n, rerr := stdin.Read(buf)
				if n > 0 {
					chunk := make([]byte, n)
					copy(chunk, buf[:n])
					select {
					case stdinCh <- chunk:
					case <-ctx.Done():
						return
					}
				}
				if rerr != nil {
					return
				}
			}
		}()
	}

	winResizeCh, stopResizeWatch := watchTerminalResize(ctx, stdin)
	defer stopResizeWatch()

	const (
		ptyKeepaliveInterval    = 20 * time.Second
		maxMissedPTYPongs       = 3
		maxReconnectWindow      = 10 * time.Minute
		controlDeniedNoticeRate = 2 * time.Second
	)

	var clientInstanceID string
	if sessionID != "" {
		clientInstanceID = newPTYClientInstanceID()
	}

	var receivedBytes uint64
	var pendingStdin []byte
	hasConnectedOnce := false
	wasController := false
	backoff := 400 * time.Millisecond
	var disconnectSince time.Time
	var lastDeniedNotice string
	var lastDeniedAt time.Time

	for {
		cols, rows := currentWinSize()
		q := url.Values{}
		q.Set("peer", peerID)
		q.Set("cols", strconv.Itoa(int(cols)))
		q.Set("rows", strconv.Itoa(int(rows)))
		q.Set("term", term)
		if sessionID != "" {
			q.Set("sessionId", sessionID)
			q.Set("clientInstanceId", clientInstanceID)
			q.Set("attachMode", proto.PTYAttachAttach)
			if hasConnectedOnce {
				q.Set("resumeOffset", strconv.FormatUint(receivedBytes, 10))
			}
		}

		bc, err := dialFn(ctx, "/v1/bridge/pty?"+q.Encode())
		if err != nil {
			if ctx.Err() != nil {
				return 0, nil
			}
			if !hasConnectedOnce || sessionID == "" || isFatalPTYAttachError(err) {
				return 1, err
			}
			if disconnectSince.IsZero() {
				disconnectSince = time.Now()
			}
			if time.Since(disconnectSince) > maxReconnectWindow {
				return 1, fmt.Errorf("reconnect remote PTY timed out: %w", err)
			}
			timer := time.NewTimer(backoff)
			select {
			case <-ctx.Done():
				timer.Stop()
				return 0, nil
			case <-timer.C:
			}
			if backoff < 5*time.Second {
				backoff *= 2
				if backoff > 5*time.Second {
					backoff = 5 * time.Second
				}
			}
			continue
		}

		resumedHeader := strings.EqualFold(strings.TrimSpace(bc.headers.Get("X-SSHMon-Resumed")), "true")
		baseOffset := parseUint64Query(bc.headers.Get("X-SSHMon-Base-Offset"))
		currentOffset := parseUint64Query(bc.headers.Get("X-SSHMon-Current-Offset"))
		roleHeader := strings.TrimSpace(bc.headers.Get("X-SSHMon-Role"))
		if !hasConnectedOnce {
			receivedBytes = baseOffset
			if roleHeader == proto.PTYRoleController || (roleHeader == "" && !resumedHeader) {
				wasController = true
			}
		} else {
			if !resumedHeader {
				// Remote daemon either restarted or is an older version without resumable sessions;
				// abort cleanly instead of dropping the user into a surprise fresh shell.
				_ = NewPTYFrameWriter(bc).WriteClose()
				_ = bc.Close()
				return 1, errors.New("remote PTY session expired or remote daemon does not support resume")
			}
			if baseOffset > receivedBytes {
				receivedBytes = baseOffset
				// Detached ring-buffer overflow: reset partial VT state, exit DEC 2026 sync
				// output, restore cursor visibility, and reset SGR without skewing receivedBytes.
				if err := writeAll(stdout, []byte(PTYOverflowRecoverySequence)); err != nil {
					_ = bc.Close()
					return 1, err
				}
			} else if currentOffset > 0 && receivedBytes > currentOffset {
				receivedBytes = currentOffset
			}
			if roleHeader == proto.PTYRoleController {
				wasController = true
			}
		}

		hasConnectedOnce = true
		disconnectSince = time.Time{}
		backoff = 400 * time.Millisecond

		fw := NewPTYFrameWriter(bc)
		if curCols, curRows := currentWinSize(); curCols != cols || curRows != rows {
			cols, rows = curCols, curRows
			_ = fw.WriteResize(cols, rows)
		}

		attemptDone := make(chan struct{})
		var lastRecvNs atomic.Int64
		lastRecvNs.Store(time.Now().UnixNano())
		var closeOnce sync.Once
		sendExplicitClose := func() {
			closeOnce.Do(func() {
				if sessionID != "" {
					_ = bc.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
					_ = fw.WriteClose()
				}
				_ = bc.Close()
			})
		}

		// Close transport cleanly on context cancellation (user closed terminal / SIGTERM)
		go func() {
			select {
			case <-ctx.Done():
				sendExplicitClose()
			case <-attemptDone:
			}
		}()

		// Forward stdin, SIGWINCH, control recovery, and periodic keepalive pings over this active bridge attempt.
		claimCh := make(chan struct{}, 1)
		fwdDone := make(chan struct{})
		go func(startCols, startRows uint16) {
			defer close(fwdDone)
			if len(pendingStdin) > 0 {
				if err := fw.WriteData(pendingStdin); err != nil {
					_ = bc.Close()
					return
				}
				pendingStdin = nil
			}
			ticker := time.NewTicker(ptyKeepaliveInterval)
			defer ticker.Stop()
			var lastPingSentNs int64
			missedPongs := 0
			lastCols, lastRows := startCols, startRows
			eofCh := stdinEOF
			for {
				select {
				case <-attemptDone:
					return
				case <-ctx.Done():
					return
				case <-claimCh:
					c, r := currentWinSize()
					lastCols, lastRows = c, r
					if err := fw.WriteControl(proto.PTYControlPayload{
						Action: proto.PTYControlClaimControl,
						Cols:   c,
						Rows:   r,
					}); err != nil {
						_ = bc.Close()
						return
					}
				case data := <-stdinCh:
					if len(data) > 0 {
						if err := fw.WriteData(data); err != nil {
							pendingStdin = data
							_ = bc.Close()
							return
						}
					}
				case <-eofCh:
					// In legacy mode with piped stdin, signal half-close write so tests complete cleanly.
					if sessionID == "" {
						_ = bc.CloseWrite()
						return
					}
					eofCh = nil
				case <-winResizeCh:
					c, r := currentWinSize()
					if c != lastCols || r != lastRows {
						lastCols, lastRows = c, r
						_ = fw.WriteResize(c, r)
					}
				case <-ticker.C:
					if sessionID != "" {
						if lastPingSentNs > 0 {
							if lastRecvNs.Load() >= lastPingSentNs {
								missedPongs = 0
							} else {
								missedPongs++
								if missedPongs >= maxMissedPTYPongs {
									_ = bc.Close()
									return
								}
							}
						}
						lastPingSentNs = time.Now().UnixNano()
						if err := fw.WritePing(); err != nil {
							_ = bc.Close()
							return
						}
					}
				}
			}
		}(cols, rows)

		// Read PTY frames -> stdout
		var readErr error
		var exited bool
		var migrated bool
		var exitCode int
		var pendingRecoverySkip int
		claimedControlThisAttempt := false
		readScratch := make([]byte, 0, 16*1024)
		for {
			var ft byte
			var payload []byte
			var err error
			ft, payload, readScratch, err = ReadPTYFrameInto(bc, readScratch)
			if err != nil {
				readErr = err
				break
			}
			lastRecvNs.Store(time.Now().UnixNano())
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					if err := writeAll(stdout, payload); err != nil {
						close(attemptDone)
						sendExplicitClose()
						<-fwdDone
						return 1, err
					}
					counted := len(payload)
					if pendingRecoverySkip > 0 {
						if counted <= pendingRecoverySkip {
							pendingRecoverySkip -= counted
							counted = 0
						} else {
							counted -= pendingRecoverySkip
							pendingRecoverySkip = 0
						}
					}
					receivedBytes += uint64(counted)
				}
			case proto.PTYFrameControl:
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil {
					switch ctrl.Action {
					case proto.PTYControlOverflowReset:
						if ctrl.BaseOffset > receivedBytes {
							receivedBytes = ctrl.BaseOffset
						}
						if ctrl.RecoveryBytes > 0 {
							pendingRecoverySkip = ctrl.RecoveryBytes
						}
					case proto.PTYControlPresenceUpdate:
						if ctrl.YourRole == proto.PTYRoleController {
							wasController = true
						} else if ctrl.YourRole == proto.PTYRoleObserver && ctrl.ControllerID != 0 {
							wasController = false
						}
					case proto.PTYControlDenied:
						if ctrl.ControllerID == 0 && wasController && !claimedControlThisAttempt {
							// Recover once when this client previously held controller role and an
							// early reconnect race left the session uncontrolled (controllerID == 0).
							claimedControlThisAttempt = true
							select {
							case claimCh <- struct{}{}:
							default:
							}
						} else {
							if ctrl.ControllerID != 0 {
								wasController = false
							}
							notice := formatPTYControlDeniedNotice(ctrl)
							now := time.Now()
							if notice != lastDeniedNotice || now.Sub(lastDeniedAt) >= controlDeniedNoticeRate {
								lastDeniedNotice = notice
								lastDeniedAt = now
								if err := writeAll(stdout, []byte(notice)); err != nil {
									close(attemptDone)
									sendExplicitClose()
									<-fwdDone
									return 1, err
								}
							}
						}
					}
				}
			case proto.PTYFramePong:
				// keepalive ack recorded via lastRecvNs
			case proto.PTYFrameMigrate:
				// Peer upgraded from LinkRelay -> LinkDirect; reattach immediately (0ms) onto Direct!
				migrated = true
			case proto.PTYFrameExit:
				var exitPayload PTYExitPayload
				if err := json.Unmarshal(payload, &exitPayload); err == nil {
					exitCode = exitPayload.ExitCode
				}
				exited = true
			}
			if exited || migrated {
				break
			}
		}

		close(attemptDone)
		_ = bc.Close()
		<-fwdDone

		if exited {
			return exitCode, nil
		}
		if ctx.Err() != nil {
			return 0, nil
		}
		if migrated && sessionID != "" {
			// Seamless 0ms immediate reattach onto newly established LinkDirect QUIC connection!
			continue
		}
		if sessionID == "" {
			if errors.Is(readErr, io.EOF) {
				return 1, errors.New("remote PTY closed without exit status")
			}
			return 1, readErr
		}

		// Seamless reattach on transient QUIC / network / relay drop!
		disconnectSince = time.Now()
		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return 0, nil
		case <-timer.C:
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
