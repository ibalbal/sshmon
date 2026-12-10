package netd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

const controlTokenHeader = "X-SSHMon-Control-Token"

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
	if !d.startWorker(func() {
		_ = srv.Serve(ln)
	}) {
		_ = ln.Close()
		return d.ctx.Err()
	}
	return nil
}

// ControlHandler builds and returns the HTTP handler for the local control API.
func (d *Daemon) ControlHandler() http.Handler {
	mux := http.NewServeMux()
	d.registerControlRoutes(mux)
	return mux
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
	d.RefreshMeshNetwork()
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
