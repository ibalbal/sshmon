package mobile

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"path"
	"strings"
	"time"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

func (e *MeshMobileEngine) StartLocalForward(_ context.Context, peerID string, remotePort, localPort int) (proto.LocalForwardStatus, []proto.LocalForwardStatus, error) {
	d, err := e.getDaemonForPeer()
	if err != nil {
		return proto.LocalForwardStatus{}, nil, err
	}
	if d == nil {
		return proto.LocalForwardStatus{}, nil, errors.New("组网引擎未登录，无法启动本地端口转发")
	}
	fwd, err := d.StartLocalForward(strings.TrimSpace(peerID), remotePort, localPort)
	if err != nil {
		return proto.LocalForwardStatus{}, nil, err
	}
	return fwd, d.ListLocalForwards(""), nil
}

func (e *MeshMobileEngine) StopLocalForward(forwardID string, localPort int) ([]proto.LocalForwardStatus, error) {
	d := e.currentDaemon()
	if d == nil {
		return []proto.LocalForwardStatus{}, errors.New("组网引擎尚未启动")
	}
	if err := d.StopLocalForward(strings.TrimSpace(forwardID), localPort); err != nil {
		return d.ListLocalForwards(""), err
	}
	return d.ListLocalForwards(""), nil
}

func (e *MeshMobileEngine) ListLocalForwards(peerID string) []proto.LocalForwardStatus {
	d := e.currentDaemon()
	if d == nil {
		return []proto.LocalForwardStatus{}
	}
	return d.ListLocalForwards(strings.TrimSpace(peerID))
}

func (e *MeshMobileEngine) RefreshPeers(ctx context.Context) (proto.DaemonStatus, error) {
	d, bundle := e.daemonState()
	if d == nil || !hasMeshCredentials(bundle) {
		return proto.DaemonStatus{}, errors.New("尚未登录组网账号")
	}
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	err := e.syncPeerDirectory(ctx, d, bundle)
	return d.BuildStatus(), err
}

func hasMeshCredentials(bundle *AuthSessionBundle) bool {
	return bundle != nil && bundle.ServerURL != "" && bundle.AccessToken != ""
}

func (e *MeshMobileEngine) syncPeerDirectory(ctx context.Context, d *netd.Daemon, bundle *AuthSessionBundle) error {
	var nodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if err := e.doJSON(ctx, bundle.ServerURL, bundle.AccessToken, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err != nil {
		return err
	}
	d.SyncPeersFromList(nodesResp.Nodes)
	return nil
}

// PingPeerWithOptions queries peer RTT and LinkType. When preferCached is true and a live
// connection already has a fresh RTT sample within maxAge (default 15s), it avoids opening
// a PING_DIAG QUIC stream.
func (e *MeshMobileEngine) PingPeerWithOptions(ctx context.Context, peerID string, preferCached bool, maxAge time.Duration) (proto.PeerRuntimeStatus, error) {
	d := e.currentDaemon()
	if d == nil {
		return proto.PeerRuntimeStatus{}, errors.New("组网引擎尚未启动")
	}
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	return d.PingPeerWithOptions(ctx, strings.TrimSpace(peerID), preferCached, maxAge)
}

func (e *MeshMobileEngine) RedeemShare(ctx context.Context, serverURL, code string) (proto.ShareGrantInfo, error) {
	d, b := e.daemonState()

	if !hasMeshCredentials(b) {
		return proto.ShareGrantInfo{}, errors.New("请先登录组网账号再兑换分享码")
	}
	targetURL := b.ServerURL
	if strings.TrimSpace(serverURL) != "" {
		if norm, err := normalizeMeshServerURL(serverURL); err == nil {
			targetURL = norm
		}
	}
	var grant proto.ShareGrantInfo
	if err := e.doJSON(ctx, targetURL, b.AccessToken, http.MethodPost, "/api/v1/shares/redeem", proto.RedeemShareRequest{
		Code: strings.TrimSpace(code),
	}, &grant); err != nil {
		return proto.ShareGrantInfo{}, err
	}
	if d != nil {
		_, _ = e.RefreshPeers(ctx)
	}
	return grant, nil
}

// DispatchControlHTTP delivers a Mesh control request directly to the embedded daemon.
func (e *MeshMobileEngine) DispatchControlHTTP(ctx context.Context, method, requestPath string, body []byte) (int, []byte, error) {
	method = strings.ToUpper(strings.TrimSpace(method))
	switch method {
	case http.MethodGet, http.MethodPost, http.MethodPut, http.MethodDelete:
	default:
		return 0, nil, fmt.Errorf("unsupported meshControl HTTP method %q", method)
	}
	requestPath = strings.TrimSpace(requestPath)
	if !strings.HasPrefix(requestPath, "/v1/") {
		return 0, nil, fmt.Errorf("meshControl path must start with /v1/, got %q", requestPath)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://inprocess"+requestPath, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	if err := validateMeshControlPath(req.URL.Path); err != nil {
		return 0, nil, err
	}
	if len(body) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	d, err := e.ensureDaemon(ctx, false)
	if err != nil {
		return 0, nil, err
	}
	rec := &inMemResponseWriter{header: make(http.Header)}
	d.ControlHandler().ServeHTTP(rec, req)
	if rec.code == 0 {
		rec.code = http.StatusOK
	}
	return rec.code, rec.body.Bytes(), nil
}

func validateMeshControlPath(requestPath string) error {
	clean := path.Clean(requestPath)
	if isConnectionControlPath(requestPath) || isConnectionControlPath(clean) {
		return errors.New("use SMConn_Connect for connection service requests")
	}
	if requestPath != clean {
		return fmt.Errorf("invalid meshControl path %q", requestPath)
	}
	switch clean {
	case "/v1/status", "/v1/auth/login", "/v1/auth/register", "/v1/auth/logout",
		"/v1/self-policy", "/v1/host-ssh/probe",
		"/v1/shares", "/v1/shares/revoke", "/v1/shares/redeem", "/v1/grants/revoke",
		"/v1/peers/ping", "/v1/peers/upgrade", "/v1/peers/refresh", "/v1/peers/trust-key",
		"/v1/net-prefs", "/v1/network-changed", "/v1/hibernate", "/v1/wake",
		"/v1/forwards", "/v1/forwards/start", "/v1/forwards/stop",
		"/v1/nodes/approve", "/v1/nodes/delete", "/v1/snapshots/report", "/v1/watch/token":
		return nil
	default:
		return fmt.Errorf("unsupported meshControl path %q", requestPath)
	}
}

func isConnectionControlPath(requestPath string) bool {
	return requestPath == "/v1/conn" || strings.HasPrefix(requestPath, "/v1/conn/")
}

type inMemResponseWriter struct {
	header http.Header
	code   int
	body   bytes.Buffer
}

func (w *inMemResponseWriter) Header() http.Header { return w.header }
func (w *inMemResponseWriter) WriteHeader(statusCode int) {
	if w.code == 0 {
		w.code = statusCode
	}
}
func (w *inMemResponseWriter) Write(p []byte) (int, error) {
	if w.code == 0 {
		w.code = http.StatusOK
	}
	return w.body.Write(p)
}
