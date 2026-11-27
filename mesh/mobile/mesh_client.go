package mobile

import (
	"bytes"
	"context"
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
	"strings"
	"sync"
	"time"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

type AuthSessionBundle struct {
	ServerURL       string             `json:"serverUrl"`
	AccessToken     string             `json:"accessToken"`
	RefreshToken    string             `json:"refreshToken"`
	ExpiresAt       int64              `json:"expiresAt"`
	ServerPublicKey string             `json:"serverPublicKey,omitempty"`
	DeviceName      string             `json:"deviceName,omitempty"`
	User            proto.UserInfo     `json:"user"`
	Status          proto.DaemonStatus `json:"status"`
}

type persistedSessionDisk struct {
	LoggedIn        bool            `json:"loggedIn"`
	ServerURL       string          `json:"serverUrl"`
	AccessToken     string          `json:"accessToken,omitempty"`
	RefreshToken    string          `json:"refreshToken,omitempty"`
	ExpiresAt       int64           `json:"expiresAt,omitempty"`
	ServerPublicKey string          `json:"serverPublicKey,omitempty"`
	DeviceName      string          `json:"deviceName,omitempty"`
	User            *proto.UserInfo `json:"user,omitempty"`
}

// MeshMobileEngine embeds sshmon-netd in-process inside the iOS app sandbox (no subprocesses or Unix sockets required).
type MeshMobileEngine struct {
	mu         sync.Mutex
	stateDir   string
	httpClient *http.Client
	daemon     *netd.Daemon
	trustStore *HostKeyTrustStore
	bundle     *AuthSessionBundle
}

func NewMeshMobileEngine(stateDir string) (*MeshMobileEngine, error) {
	stateDir = strings.TrimSpace(stateDir)
	if stateDir == "" {
		return nil, errors.New("stateDir is required")
	}
	netd.SetInProcessSandboxMode(true)
	if err := netd.EnsureSecureDir(stateDir); err != nil {
		return nil, err
	}
	ts, err := NewHostKeyTrustStore(filepath.Join(stateDir, "known_hosts.json"))
	if err != nil {
		return nil, err
	}
	return &MeshMobileEngine{
		stateDir:   stateDir,
		httpClient: &http.Client{Timeout: 12 * time.Second},
		trustStore: ts,
	}, nil
}

func defaultInProcessDeviceName() string {
	if runtime.GOOS == "ios" {
		return "iPhone"
	}
	if h, err := os.Hostname(); err == nil && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	return "Mac"
}

func (e *MeshMobileEngine) TrustStore() *HostKeyTrustStore {
	return e.trustStore
}

func isMobileAllowedCleartextHost(host string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	return h == "localhost" || h == "127.0.0.1" || h == "::1" || strings.HasSuffix(h, ".localhost") || strings.HasSuffix(h, ".local")
}

func normalizeMeshServerURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", errors.New("请输入组网服务器地址")
	}
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("服务器地址格式无效: %s", raw)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return "", fmt.Errorf("不支持的服务器协议: %s", u.Scheme)
	}
	if scheme == "http" && !isMobileAllowedCleartextHost(u.Hostname()) {
		return "", errors.New("安全拦截：公网协调服务器必须使用 https:// 加密协议")
	}
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawQuery = ""
	u.Fragment = ""
	return u.String(), nil
}

// ServerAPIError aliases netd.ServerAPIError so structured server errors (statusCode, totpRequired)
// propagate uniformly across both direct mobile auth and embedded netd control handlers.
type ServerAPIError = netd.ServerAPIError

var passwordNewlineReplacer = strings.NewReplacer("\r", "", "\n", "")

func (e *MeshMobileEngine) doJSON(ctx context.Context, serverURL, bearer, method, path string, reqBody any, respOut any) error {
	var body io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return err
		}
		body = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, strings.TrimRight(serverURL, "/")+path, body)
	if err != nil {
		return err
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := e.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	rawResp, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errEnv struct {
			Error        string `json:"error"`
			TOTPRequired bool   `json:"totpRequired"`
		}
		if json.Unmarshal(rawResp, &errEnv) == nil && (errEnv.Error != "" || errEnv.TOTPRequired) {
			msg := errEnv.Error
			if msg == "" {
				msg = fmt.Sprintf("HTTP %d", resp.StatusCode)
			}
			return &ServerAPIError{
				StatusCode:   resp.StatusCode,
				Message:      msg,
				TOTPRequired: errEnv.TOTPRequired,
			}
		}
		return &ServerAPIError{
			StatusCode: resp.StatusCode,
			Message:    fmt.Sprintf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(rawResp))),
		}
	}
	if respOut != nil && len(bytes.TrimSpace(rawResp)) > 0 {
		if err := json.Unmarshal(rawResp, respOut); err != nil {
			return err
		}
	}
	return nil
}

func (e *MeshMobileEngine) writeSessionFile(bundle *AuthSessionBundle) error {
	sessionPath := filepath.Join(e.stateDir, "session.json")
	if bundle == nil || bundle.AccessToken == "" {
		_ = os.Remove(sessionPath)
		return nil
	}
	u := bundle.User
	disk := persistedSessionDisk{
		LoggedIn:        true,
		ServerURL:       bundle.ServerURL,
		AccessToken:     bundle.AccessToken,
		RefreshToken:    bundle.RefreshToken,
		ExpiresAt:       bundle.ExpiresAt,
		ServerPublicKey: bundle.ServerPublicKey,
		DeviceName:      bundle.DeviceName,
		User:            &u,
	}
	raw, err := json.MarshalIndent(disk, "", "  ")
	if err != nil {
		return err
	}
	return netd.WriteSecureFile(sessionPath, raw)
}

func (e *MeshMobileEngine) startFreshDaemonLocked() (*netd.Daemon, error) {
	d, err := netd.NewDaemon(netd.Config{
		StateDir:         e.stateDir,
		ControlSocket:    "",
		SandboxInProcess: true,
	})
	if err != nil {
		return nil, err
	}
	if runtime.GOOS == "ios" {
		// Mobile client node never exposes inbound host metrics, inbound PTY, or subnet forwarding.
		_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
			AllowHostMetrics: false,
			AllowHostPTY:     false,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		})
	}
	if err := d.Start(); err != nil {
		_ = d.Close()
		return nil, err
	}
	e.daemon = d
	return d, nil
}

// EnsureDaemon lazily initializes and starts the in-process netd.Daemon without creating any Unix socket.
func (e *MeshMobileEngine) EnsureDaemon() (*netd.Daemon, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.daemon != nil {
		return e.daemon, nil
	}
	return e.startFreshDaemonLocked()
}

func (e *MeshMobileEngine) getDaemonForPeer() (*netd.Daemon, error) {
	e.mu.Lock()
	if e.daemon != nil {
		d := e.daemon
		e.mu.Unlock()
		return d, nil
	}
	// On macOS in-process mode, if a persisted session.json exists from a prior run, lazily resume daemon.
	if runtime.GOOS != "ios" {
		if _, err := os.Stat(filepath.Join(e.stateDir, "session.json")); err == nil {
			d, serr := e.startFreshDaemonLocked()
			e.mu.Unlock()
			return d, serr
		}
	}
	e.mu.Unlock()
	return nil, nil
}

func (e *MeshMobileEngine) restartDaemonLocked(ctx context.Context, bundle *AuthSessionBundle) (*netd.Daemon, error) {
	if e.daemon != nil {
		_ = e.daemon.Close()
		e.daemon = nil
	}
	if err := e.writeSessionFile(bundle); err != nil {
		return nil, err
	}
	d, err := netd.NewDaemon(netd.Config{
		StateDir:         e.stateDir,
		ControlSocket:    "",
		SandboxInProcess: true,
	})
	if err != nil {
		return nil, err
	}
	if runtime.GOOS == "ios" {
		// Mobile client node never exposes inbound host metrics, inbound PTY, or subnet forwarding.
		_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
			AllowHostMetrics: false,
			AllowHostPTY:     false,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		})
	}
	if bundle != nil && bundle.ServerPublicKey != "" {
		if spk, perr := netd.DecodeEd25519PublicKey(bundle.ServerPublicKey); perr == nil {
			d.SetServerPublicKey(spk)
		}
	}
	if err := d.Start(); err != nil {
		_ = d.Close()
		return nil, err
	}
	e.daemon = d
	e.bundle = bundle

	// Pre-populate peer directory synchronously so callers immediately see all nodes without race.
	if bundle != nil && bundle.ServerURL != "" && bundle.AccessToken != "" {
		var nodesResp struct {
			Nodes []proto.NodeInfo `json:"nodes"`
		}
		if err := e.doJSON(ctx, bundle.ServerURL, bundle.AccessToken, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err == nil {
			for _, n := range nodesResp.Nodes {
				d.UpsertPeer(n)
			}
		}
	}
	return d, nil
}

func (e *MeshMobileEngine) authenticate(ctx context.Context, isRegister bool, serverURL, username, password, totpCode, deviceName string) (*AuthSessionBundle, error) {
	normURL, err := normalizeMeshServerURL(serverURL)
	if err != nil {
		return nil, err
	}
	username = strings.TrimSpace(username)
	password = passwordNewlineReplacer.Replace(password)
	if username == "" || password == "" {
		return nil, errors.New("请输入账号与密码")
	}
	if strings.TrimSpace(deviceName) == "" {
		deviceName = defaultInProcessDeviceName()
	}
	route := "/api/v1/auth/login"
	if isRegister {
		route = "/api/v1/auth/register"
	}
	var authResp proto.AuthResponse
	if err := e.doJSON(ctx, normURL, "", http.MethodPost, route, proto.AuthRequest{
		Username: username,
		Password: password,
		TOTPCode: strings.TrimSpace(totpCode),
	}, &authResp); err != nil {
		return nil, err
	}

	bundle := &AuthSessionBundle{
		ServerURL:       normURL,
		AccessToken:     authResp.AccessToken,
		RefreshToken:    authResp.RefreshToken,
		ExpiresAt:       authResp.ExpiresAt,
		ServerPublicKey: authResp.ServerPublicKey,
		DeviceName:      strings.TrimSpace(deviceName),
		User:            authResp.User,
	}

	e.mu.Lock()
	defer e.mu.Unlock()
	d, err := e.restartDaemonLocked(ctx, bundle)
	if err != nil {
		return nil, err
	}
	bundle.Status = d.BuildStatus()
	return bundle, nil
}

func (e *MeshMobileEngine) Login(ctx context.Context, serverURL, username, password, deviceName string) (*AuthSessionBundle, error) {
	return e.authenticate(ctx, false, serverURL, username, password, "", deviceName)
}

func (e *MeshMobileEngine) LoginWithTOTP(ctx context.Context, serverURL, username, password, totpCode, deviceName string) (*AuthSessionBundle, error) {
	return e.authenticate(ctx, false, serverURL, username, password, totpCode, deviceName)
}

func (e *MeshMobileEngine) Register(ctx context.Context, serverURL, username, password, deviceName string) (*AuthSessionBundle, error) {
	return e.authenticate(ctx, true, serverURL, username, password, "", deviceName)
}

func (e *MeshMobileEngine) RegisterWithTOTP(ctx context.Context, serverURL, username, password, totpCode, deviceName string) (*AuthSessionBundle, error) {
	return e.authenticate(ctx, true, serverURL, username, password, totpCode, deviceName)
}

// RestoreSession resumes an authenticated Mesh session using Keychain-stored tokens from Swift.
func (e *MeshMobileEngine) RestoreSession(ctx context.Context, bundle AuthSessionBundle) (*AuthSessionBundle, error) {
	normURL, err := normalizeMeshServerURL(bundle.ServerURL)
	if err != nil {
		return nil, err
	}
	bundle.ServerURL = normURL
	if strings.TrimSpace(bundle.DeviceName) == "" {
		bundle.DeviceName = defaultInProcessDeviceName()
	}

	// Refresh JWT proactively if expiring within 90s
	if bundle.RefreshToken != "" && (bundle.AccessToken == "" || (bundle.ExpiresAt > 0 && time.Now().Unix() > bundle.ExpiresAt-90)) {
		var refreshed proto.AuthResponse
		if rerr := e.doJSON(ctx, normURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
			"refreshToken": bundle.RefreshToken,
		}, &refreshed); rerr == nil && refreshed.AccessToken != "" {
			bundle.AccessToken = refreshed.AccessToken
			if refreshed.RefreshToken != "" {
				bundle.RefreshToken = refreshed.RefreshToken
			}
			if refreshed.ExpiresAt > 0 {
				bundle.ExpiresAt = refreshed.ExpiresAt
			}
			if refreshed.ServerPublicKey != "" {
				bundle.ServerPublicKey = refreshed.ServerPublicKey
			}
			if refreshed.User.ID != "" {
				bundle.User = refreshed.User
			}
		}
	}

	e.mu.Lock()
	defer e.mu.Unlock()
	cp := bundle
	d, err := e.restartDaemonLocked(ctx, &cp)
	if err != nil {
		return nil, err
	}
	cp.Status = d.BuildStatus()
	return &cp, nil
}

func (e *MeshMobileEngine) RefreshToken(ctx context.Context) (*AuthSessionBundle, error) {
	e.mu.Lock()
	var cur AuthSessionBundle
	if e.bundle != nil {
		cur = *e.bundle
	}
	e.mu.Unlock()

	if cur.ServerURL == "" || cur.RefreshToken == "" {
		return nil, errors.New("当前没有可刷新的登录会话")
	}
	var refreshed proto.AuthResponse
	if err := e.doJSON(ctx, cur.ServerURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
		"refreshToken": cur.RefreshToken,
	}, &refreshed); err != nil {
		return nil, err
	}
	cur.AccessToken = refreshed.AccessToken
	if refreshed.RefreshToken != "" {
		cur.RefreshToken = refreshed.RefreshToken
	}
	if refreshed.ExpiresAt > 0 {
		cur.ExpiresAt = refreshed.ExpiresAt
	}
	if refreshed.ServerPublicKey != "" {
		cur.ServerPublicKey = refreshed.ServerPublicKey
	}
	if refreshed.User.ID != "" {
		cur.User = refreshed.User
	}
	return e.RestoreSession(ctx, cur)
}

func (e *MeshMobileEngine) Logout() (proto.DaemonStatus, error) {
	e.mu.Lock()
	var prevServer, prevRefresh string
	if e.bundle != nil {
		prevServer = e.bundle.ServerURL
		prevRefresh = e.bundle.RefreshToken
	}
	d := e.daemon
	e.daemon = nil
	e.bundle = nil
	e.mu.Unlock()

	if prevServer != "" && prevRefresh != "" {
		logoutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = e.doJSON(logoutCtx, prevServer, "", http.MethodPost, "/api/v1/auth/logout", map[string]string{
			"refreshToken": prevRefresh,
		}, nil)
		cancel()
	}

	var st proto.DaemonStatus
	if d != nil {
		st, _ = d.Logout()
		_ = d.Close()
	}
	_ = e.writeSessionFile(nil)
	return st, nil
}

func (e *MeshMobileEngine) Status() proto.DaemonStatus {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return proto.DaemonStatus{Running: false, LoggedIn: false}
	}
	return d.BuildStatus()
}

func (e *MeshMobileEngine) RefreshPeers(ctx context.Context) (proto.DaemonStatus, error) {
	e.mu.Lock()
	d := e.daemon
	var b AuthSessionBundle
	if e.bundle != nil {
		b = *e.bundle
	}
	e.mu.Unlock()

	if d == nil || b.ServerURL == "" || b.AccessToken == "" {
		return proto.DaemonStatus{}, errors.New("尚未登录组网账号")
	}
	var nodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if err := e.doJSON(ctx, b.ServerURL, b.AccessToken, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err != nil {
		return d.BuildStatus(), err
	}
	for _, n := range nodesResp.Nodes {
		d.UpsertPeer(n)
	}
	return d.BuildStatus(), nil
}

func (e *MeshMobileEngine) PingPeer(ctx context.Context, peerID string) (proto.PeerRuntimeStatus, error) {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return proto.PeerRuntimeStatus{}, errors.New("组网引擎尚未启动")
	}
	return d.PingPeer(ctx, strings.TrimSpace(peerID))
}

func (e *MeshMobileEngine) RedeemShare(ctx context.Context, serverURL, code string) (proto.ShareGrantInfo, error) {
	e.mu.Lock()
	var b AuthSessionBundle
	if e.bundle != nil {
		b = *e.bundle
	}
	d := e.daemon
	e.mu.Unlock()

	if b.ServerURL == "" || b.AccessToken == "" {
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

// DialSubnetTCP opens a fail-closed SUBNET_TCP stream over P2P QUIC or Zero-Knowledge Relay.
func (e *MeshMobileEngine) DialSubnetTCP(ctx context.Context, peerID, targetAddr string) (net.Conn, error) {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return nil, derr
	}
	if d == nil {
		return nil, errors.New("组网引擎未登录，无法建立内网穿透连接")
	}
	stream, _, err := d.OpenPeerStream(ctx, strings.TrimSpace(peerID), proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: strings.TrimSpace(targetAddr),
	})
	if err != nil {
		return nil, err
	}
	return &streamNetConn{
		rwc:        stream,
		deadlineFn: stream.SetDeadline,
		readDlFn:   stream.SetReadDeadline,
		writeDlFn:  stream.SetWriteDeadline,
		localAddr:  meshVirtualAddr("mobile-self"),
		remoteAddr: meshVirtualAddr(peerID + "->" + targetAddr),
	}, nil
}

// OpenPeerSFTP opens a zero-sshd PEER_SFTP stream directly to a Mesh node.
func (e *MeshMobileEngine) OpenPeerSFTP(ctx context.Context, peerID string) (io.ReadWriteCloser, error) {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return nil, derr
	}
	if d == nil {
		return nil, errors.New("组网引擎未登录，无法建立节点直连 SFTP")
	}
	stream, _, err := d.OpenPeerStream(ctx, strings.TrimSpace(peerID), proto.StreamOpenRequest{
		Kind: proto.StreamPeerSFTP,
	})
	if err != nil {
		return nil, err
	}
	return stream, nil
}

// DispatchControlHTTP executes a local /v1/* control request directly against the embedded netd.Daemon
// in-process with zero Unix sockets and zero child processes.
func (e *MeshMobileEngine) DispatchControlHTTP(ctx context.Context, method, path string, body []byte) (int, []byte, error) {
	method = strings.ToUpper(strings.TrimSpace(method))
	switch method {
	case http.MethodGet, http.MethodPost, http.MethodPut, http.MethodDelete:
	default:
		return 0, nil, fmt.Errorf("unsupported meshControl HTTP method %q", method)
	}
	path = strings.TrimSpace(path)
	if !strings.HasPrefix(path, "/v1/") {
		return 0, nil, fmt.Errorf("meshControl path must start with /v1/, got %q", path)
	}
	if strings.HasPrefix(path, "/v1/bridge/") || strings.HasPrefix(path, "/v1/ssh/bridge/") {
		return 0, nil, errors.New("hijacked bridge endpoints are not supported via meshControl")
	}
	d, err := e.EnsureDaemon()
	if err != nil {
		return 0, nil, err
	}
	var bodyReader io.Reader
	if len(body) > 0 {
		bodyReader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://inprocess"+path, bodyReader)
	if err != nil {
		return 0, nil, err
	}
	if len(body) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := &inMemResponseWriter{header: make(http.Header)}
	d.ControlHandler().ServeHTTP(rec, req)
	code := rec.code
	if code == 0 {
		code = http.StatusOK
	}
	return code, rec.body.Bytes(), nil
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

// StreamPeerMetrics streams live SM2 frames directly from a peer node without sshd.
func (e *MeshMobileEngine) StreamPeerMetrics(ctx context.Context, peerID string, onLine func(line string)) error {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return derr
	}
	if d == nil {
		return errors.New("组网引擎未登录，无法拉取节点实时采集流")
	}
	stream, _, err := d.OpenPeerStream(ctx, strings.TrimSpace(peerID), proto.StreamOpenRequest{
		Kind: proto.StreamPeerMetrics,
	})
	if err != nil {
		return err
	}
	defer stream.Close()

	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = stream.Close()
		case <-done:
		}
	}()

	err = readBoundedLines(stream, 2*1024*1024, func(line string) {
		if strings.HasPrefix(line, "SM2\t") && onLine != nil {
			onLine(line)
		}
	})
	if errors.Is(err, io.EOF) {
		return nil
	}
	return err
}

// OpenPeerPTY opens an interactive zero-sshd PEER_PTY shell to a Mesh node.
func (e *MeshMobileEngine) OpenPeerPTY(ctx context.Context, peerID string, cols, rows int, term string) (*TerminalSession, error) {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return nil, derr
	}
	if d == nil {
		return nil, errors.New("组网引擎未登录，无法建立节点直连终端")
	}
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}
	term = sanitizeTermName(term)

	stream, _, err := d.OpenPeerStream(ctx, strings.TrimSpace(peerID), proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY,
		Cols: uint16(cols),
		Rows: uint16(rows),
		Term: term,
	})
	if err != nil {
		return nil, err
	}

	fw := netd.NewPTYFrameWriter(stream)
	ts := NewTerminalSession(
		func(p []byte) (int, error) {
			if err := fw.WriteData(p); err != nil {
				return 0, err
			}
			return len(p), nil
		},
		func(c, r int) error {
			return fw.WriteResize(uint16(c), uint16(r))
		},
		func() error {
			return stream.Close()
		},
	)

	go func() {
		<-ctx.Done()
		_ = ts.Close()
	}()

	go func() {
		defer stream.Close()
		for {
			ft, payload, rerr := netd.ReadPTYFrame(stream)
			if rerr != nil {
				ts.Finish(0, rerr)
				return
			}
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					if perr := ts.PushOutput(payload); perr != nil {
						return
					}
				}
			case proto.PTYFrameExit:
				var exitEnv netd.PTYExitPayload
				_ = json.Unmarshal(payload, &exitEnv)
				ts.Finish(exitEnv.ExitCode, nil)
				return
			}
		}
	}()

	return ts, nil
}

func (e *MeshMobileEngine) Close() error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.daemon != nil {
		err := e.daemon.Close()
		e.daemon = nil
		return err
	}
	return nil
}

type meshVirtualAddr string

func (a meshVirtualAddr) Network() string { return "mesh-quic" }
func (a meshVirtualAddr) String() string  { return string(a) }

type streamNetConn struct {
	rwc        io.ReadWriteCloser
	deadlineFn func(time.Time) error
	readDlFn   func(time.Time) error
	writeDlFn  func(time.Time) error
	localAddr  net.Addr
	remoteAddr net.Addr
}

func (c *streamNetConn) Read(b []byte) (int, error)  { return c.rwc.Read(b) }
func (c *streamNetConn) Write(b []byte) (int, error) { return c.rwc.Write(b) }
func (c *streamNetConn) Close() error                { return c.rwc.Close() }
func (c *streamNetConn) LocalAddr() net.Addr         { return c.localAddr }
func (c *streamNetConn) RemoteAddr() net.Addr        { return c.remoteAddr }
func (c *streamNetConn) SetDeadline(t time.Time) error {
	if c.deadlineFn != nil {
		return c.deadlineFn(t)
	}
	return nil
}
func (c *streamNetConn) SetReadDeadline(t time.Time) error {
	if c.readDlFn != nil {
		return c.readDlFn(t)
	}
	return nil
}
func (c *streamNetConn) SetWriteDeadline(t time.Time) error {
	if c.writeDlFn != nil {
		return c.writeDlFn(t)
	}
	return nil
}
