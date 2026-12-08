package mobile

import (
	"bytes"
	"context"
	"crypto/rand"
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
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"

	"github.com/quic-go/quic-go"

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
	trustStore *conn.FileTrustStore
	bundle     *AuthSessionBundle

	upgradeSigMu sync.Mutex
	upgradeSigCh chan struct{}
}

func NewMeshMobileEngine(stateDir string) (*MeshMobileEngine, error) {
	stateDir = strings.TrimSpace(stateDir)
	if stateDir == "" {
		return nil, errors.New("stateDir is required")
	}
	bypass.SetInProcessSandboxMode(true)
	if err := netd.EnsureSecureDir(stateDir); err != nil {
		return nil, err
	}
	ts, err := conn.NewFileTrustStore(
		filepath.Join(stateDir, "known_hosts"),
		conn.WithLegacyJSONPath(filepath.Join(stateDir, "known_hosts.json")),
	)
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

func (e *MeshMobileEngine) TrustStore() *conn.FileTrustStore {
	return e.trustStore
}

func (e *MeshMobileEngine) hasDaemon() bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.daemon != nil
}

func (e *MeshMobileEngine) selfNodeID() string {
	if e == nil {
		return ""
	}
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return ""
	}
	return d.SelfNodeID()
}

func (e *MeshMobileEngine) connPreferences() conn.Preferences {
	if e == nil {
		return conn.Preferences{BypassTUNSupported: runtime.GOOS != "ios"}
	}
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return conn.Preferences{BypassTUNSupported: runtime.GOOS != "ios"}
	}
	return d.ConnPreferences()
}

func (e *MeshMobileEngine) lookupPeerRouteState(peerNodeID string) (conn.PeerRouteState, bool) {
	if e == nil {
		return conn.PeerRouteState{}, false
	}
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return conn.PeerRouteState{}, false
	}
	pid := strings.TrimSpace(peerNodeID)
	if pid == "" {
		return conn.PeerRouteState{}, false
	}
	ps := d.GetPeerStatus(pid)
	found := ps.Node.ID != "" || ps.LinkType == proto.LinkDirect || ps.LinkType == proto.LinkRelay
	if !found {
		return conn.PeerRouteState{}, false
	}
	state := conn.PeerRouteState{
		Online:              ps.Node.Online || ps.LinkType == proto.LinkDirect || ps.LinkType == proto.LinkRelay,
		SupportsPeerMetrics: ps.Node.AllowHostMetrics,
		SupportsPeerPTY:     ps.Node.AllowHostPTY,
		SupportsHostSSH:     ps.Node.AllowHostSSH,
	}
	for _, ep := range ps.Node.Endpoints {
		if strings.EqualFold(strings.TrimSpace(ep.Kind), "lan") {
			state.LAN = true
		} else if strings.TrimSpace(ep.Addr) != "" {
			state.Direct = true
		}
	}
	switch ps.LinkType {
	case proto.LinkDirect:
		if host, _, err := net.SplitHostPort(strings.TrimSpace(ps.RemoteAddr)); err == nil {
			if ip := net.ParseIP(strings.Trim(host, "[]")); conn.IsPrivateOrLANIP(ip) {
				state.LAN = true
			} else {
				state.Direct = true
			}
		} else {
			state.Direct = true
		}
	case proto.LinkRelay:
		state.Relay = true
	}
	relayVia := firstNonEmpty(ps.Node.HomeRelayID, d.GetHomeRelayID())
	if !d.GetNetPreferences().DirectOnly && relayVia != "" {
		state.Relay = true
		state.RelayVia = relayVia
	}
	return state, true
}

// SetDeviceMachineID persists a raw stable device identifier (e.g. from iOS Keychain)
// to <stateDir>/device_machine_id without hashing so netd hashes it once on startup
// and derives a deterministic RFC-4122 nodeId across app reinstalls.
func (e *MeshMobileEngine) SetDeviceMachineID(rawID string) (string, string, error) {
	if err := netd.WriteDeviceMachineIDFile(e.stateDir, rawID); err != nil {
		return "", "", err
	}
	hash := proto.HashMachineID(runtime.GOOS, rawID)
	detNodeID := proto.DeterministicNodeIDFromMachineID(hash)
	return hash, detNodeID, nil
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
		// Mobile client node never exposes inbound host metrics, inbound PTY, inbound HostSSH, or subnet forwarding.
		d.SetLazyRelayDial(true)
		_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
			AllowHostMetrics:   false,
			AllowHostPTY:       false,
			AllowHostSSH:       false,
			HostSSHPort:        proto.DefaultHostSSHPort,
			AllowLocalForwards: false,
			ActAsConnector:     false,
			SubnetPolicy:       proto.SubnetPolicy{Mode: proto.SubnetNone},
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
		if d.IsHibernated() {
			d.WakeOnDemand(context.Background())
		}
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
	// Pure-client mobile sessions dial WSS /relay strictly on-demand when SMUR UDP is unavailable.
	d.SetLazyRelayDial(true)
	if runtime.GOOS == "ios" {
		// Mobile client node never exposes inbound host metrics, inbound PTY, inbound HostSSH, or subnet forwarding.
		_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
			AllowHostMetrics:   false,
			AllowHostPTY:       false,
			AllowHostSSH:       false,
			HostSSHPort:        proto.DefaultHostSSHPort,
			AllowLocalForwards: false,
			ActAsConnector:     false,
			SubnetPolicy:       proto.SubnetPolicy{Mode: proto.SubnetNone},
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
			d.SyncPeersFromList(nodesResp.Nodes)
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

// IsHibernated reports whether the embedded Mesh daemon is currently parked in hibernation.
func (e *MeshMobileEngine) IsHibernated() bool {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	return d != nil && d.IsHibernated()
}

// Hibernate suspends background /ws/signal, WSS /relay, SMUR registration, LAN multicast, UPnP, and idle
// QUIC keepalives while keeping credentials, TOFU peer keys, and remote 12h PTY sessions intact.
func (e *MeshMobileEngine) Hibernate() proto.DaemonStatus {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return proto.DaemonStatus{Running: false, LoggedIn: false, Hibernated: true}
	}
	return d.Hibernate()
}

// WakeOnDemand exits hibernation and restores signaling, relay configuration, and LAN discovery.
func (e *MeshMobileEngine) WakeOnDemand(ctx context.Context) (proto.DaemonStatus, error) {
	e.mu.Lock()
	d := e.daemon
	b := e.bundle
	if d == nil && b != nil {
		started, err := e.restartDaemonLocked(ctx, b)
		e.mu.Unlock()
		if err != nil {
			return proto.DaemonStatus{}, err
		}
		return started.BuildStatus(), nil
	}
	e.mu.Unlock()
	if d == nil {
		return proto.DaemonStatus{Running: false, LoggedIn: false}, nil
	}
	return d.WakeOnDemand(ctx), nil
}

// NotifyNetworkChanged triggers interface & NAT re-probing when awake without waking a hibernated engine.
func (e *MeshMobileEngine) NotifyNetworkChanged(ctx context.Context) proto.DaemonStatus {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return proto.DaemonStatus{Running: false, LoggedIn: false}
	}
	if d.IsHibernated() {
		return d.BuildStatus()
	}
	d.HandleNetworkChanged(ctx)
	e.notifyUpgradeSignal()
	return d.BuildStatus()
}

func (e *MeshMobileEngine) StartLocalForward(ctx context.Context, peerID string, remotePort, localPort int) (proto.LocalForwardStatus, []proto.LocalForwardStatus, error) {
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
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return []proto.LocalForwardStatus{}, errors.New("组网引擎尚未启动")
	}
	if err := d.StopLocalForward(strings.TrimSpace(forwardID), localPort); err != nil {
		return d.ListLocalForwards(""), err
	}
	return d.ListLocalForwards(""), nil
}

func (e *MeshMobileEngine) ListLocalForwards(peerID string) []proto.LocalForwardStatus {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return []proto.LocalForwardStatus{}
	}
	return d.ListLocalForwards(strings.TrimSpace(peerID))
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
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	var nodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if err := e.doJSON(ctx, b.ServerURL, b.AccessToken, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err != nil {
		return d.BuildStatus(), err
	}
	d.SyncPeersFromList(nodesResp.Nodes)
	return d.BuildStatus(), nil
}

func (e *MeshMobileEngine) PingPeer(ctx context.Context, peerID string) (proto.PeerRuntimeStatus, error) {
	return e.PingPeerWithOptions(ctx, peerID, false, 0)
}

// PingPeerWithOptions queries peer RTT and LinkType. When preferCached is true and a live
// connection already has a fresh RTT sample within maxAge (default 15s), it avoids opening
// a PING_DIAG QUIC stream.
func (e *MeshMobileEngine) PingPeerWithOptions(ctx context.Context, peerID string, preferCached bool, maxAge time.Duration) (proto.PeerRuntimeStatus, error) {
	e.mu.Lock()
	d := e.daemon
	e.mu.Unlock()
	if d == nil {
		return proto.PeerRuntimeStatus{}, errors.New("组网引擎尚未启动")
	}
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	return d.PingPeerWithOptions(ctx, strings.TrimSpace(peerID), preferCached, maxAge)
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
	stream, resp, err := d.OpenPeerStream(ctx, strings.TrimSpace(peerID), proto.StreamOpenRequest{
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
		linkType:   resp.LinkType,
	}, nil
}

// DialHostSSH opens a fail-closed HOST_SSH stream over P2P QUIC or Zero-Knowledge Relay
// directly to peerID's local loopback SSHD (strictly configured by peerID's self-policy).
func (e *MeshMobileEngine) DialHostSSH(ctx context.Context, peerID string) (net.Conn, error) {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return nil, derr
	}
	if d == nil {
		return nil, errors.New("组网引擎未登录，无法建立本机 SSH 隧道连接")
	}
	pid := strings.TrimSpace(peerID)
	if pid == "" {
		return nil, errors.New("peerNodeId is required for HOST_SSH")
	}
	stream, resp, err := d.OpenPeerStream(ctx, pid, proto.StreamOpenRequest{
		Kind: proto.StreamHostSSH,
	})
	if err != nil {
		return nil, err
	}
	return &streamNetConn{
		rwc:        stream,
		deadlineFn: stream.SetDeadline,
		readDlFn:   stream.SetReadDeadline,
		writeDlFn:  stream.SetWriteDeadline,
		localAddr:  meshVirtualAddr("mobile-self:0"),
		remoteAddr: meshVirtualAddr(net.JoinHostPort("mesh-host-ssh-"+strings.ToLower(pid), "22")),
		linkType:   resp.LinkType,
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
	if strings.HasPrefix(path, "/v1/peers/upgrade") || strings.HasPrefix(path, "/v1/network-changed") {
		e.notifyUpgradeSignal()
	}
	code := rec.code
	if code == 0 {
		code = http.StatusOK
	}
	return code, rec.body.Bytes(), nil
}

func (e *MeshMobileEngine) subscribeUpgradeSignal() <-chan struct{} {
	e.upgradeSigMu.Lock()
	defer e.upgradeSigMu.Unlock()
	if e.upgradeSigCh == nil {
		e.upgradeSigCh = make(chan struct{})
	}
	return e.upgradeSigCh
}

func (e *MeshMobileEngine) notifyUpgradeSignal() {
	e.upgradeSigMu.Lock()
	if e.upgradeSigCh != nil {
		close(e.upgradeSigCh)
		e.upgradeSigCh = make(chan struct{})
	}
	e.upgradeSigMu.Unlock()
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

// StreamPeerMetrics streams live SM2 frames directly from a peer node without sshd,
// seamlessly hot-migrating from LinkRelay onto LinkDirect as soon as P2P hole-punching completes.
func (e *MeshMobileEngine) StreamPeerMetrics(ctx context.Context, peerID string, onLine func(line string)) error {
	d, derr := e.getDaemonForPeer()
	if derr != nil {
		return derr
	}
	if d == nil {
		return errors.New("组网引擎未登录，无法拉取节点实时采集流")
	}
	pid := strings.TrimSpace(peerID)

	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		stream, resp, err := d.OpenPeerStream(ctx, pid, proto.StreamOpenRequest{
			Kind: proto.StreamPeerMetrics,
		})
		if err != nil {
			return err
		}

		attemptDone := make(chan struct{})
		var upgrading atomic.Bool
		upCh, unsub := d.SubscribePeerLinkUpgrade(pid, resp.LinkType, stream.RemoteAddr())

		go func() {
			defer unsub()
			var engUpCh <-chan struct{}
			if resp.LinkType == proto.LinkRelay {
				engUpCh = e.subscribeUpgradeSignal()
			}
			for {
				select {
				case <-ctx.Done():
					_ = stream.Close()
					return
				case <-attemptDone:
					return
				case <-upCh:
					upgrading.Store(true)
					_ = stream.Close()
					return
				case <-engUpCh:
					if lt, _ := d.ActivePeerLink(pid); lt == proto.LinkDirect {
						upgrading.Store(true)
						_ = stream.Close()
						return
					}
					engUpCh = e.subscribeUpgradeSignal()
				}
			}
		}()

		err = readBoundedLines(stream, 2*1024*1024, func(line string) {
			if strings.HasPrefix(line, "SM2\t") && onLine != nil {
				onLine(line)
			}
		})
		close(attemptDone)
		_ = stream.Close()

		if upgrading.Load() && ctx.Err() == nil {
			continue
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		return err
	}
}

// OpenPeerPTY opens an interactive zero-sshd PEER_PTY shell to a Mesh node.
func (e *MeshMobileEngine) OpenPeerPTY(ctx context.Context, peerID string, cols, rows int, term string) (*TerminalSession, error) {
	return e.OpenPeerPTYWithOptions(ctx, peerID, cols, rows, term, "", 0)
}

// OpenPeerPTYWithOptions opens or reattaches to a 12-hour persistent zero-sshd PEER_PTY shell.
// When callerSessionID is provided, it reattaches from callerReceivedBytes without spawning a new UUID;
// when empty, it generates a fresh cryptographic session ID.
func (e *MeshMobileEngine) OpenPeerPTYWithOptions(
	ctx context.Context,
	peerID string,
	cols, rows int,
	term string,
	callerSessionID string,
	callerReceivedBytes uint64,
) (*TerminalSession, error) {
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
	peerID = strings.TrimSpace(peerID)
	sessionID := sanitizeMobilePTYSessionID(callerSessionID)
	if sessionID == "" {
		sessionID = newInProcessPTYSessionID()
	}

	clientInstanceID := newInProcessClientInstanceID()
	stream, resp, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		Cols:             uint16(cols),
		Rows:             uint16(rows),
		Term:             term,
		SessionID:        sessionID,
		ResumeOffset:     callerReceivedBytes,
		ClientInstanceID: clientInstanceID,
	})
	if err != nil {
		return nil, err
	}

	var initialOffset uint64
	overflowed := false
	if resp.Resumed {
		initialOffset = callerReceivedBytes
		if resp.BaseOffset > initialOffset {
			initialOffset = resp.BaseOffset
			overflowed = true
		} else if resp.CurrentOffset > 0 && initialOffset > resp.CurrentOffset {
			initialOffset = resp.CurrentOffset
		}
	} else {
		initialOffset = resp.BaseOffset
	}

	coord := newInProcessPeerPTYCoordinator(
		ctx,
		e,
		peerID,
		sessionID,
		uint16(cols),
		uint16(rows),
		term,
		stream,
		resp.LinkType,
		func(openCtx context.Context, req proto.StreamOpenRequest) (peerPTYStream, proto.StreamOpenResponse, error) {
			return d.OpenPeerStream(openCtx, peerID, req)
		},
		func() proto.LinkType {
			lt, _ := d.ActivePeerLink(peerID)
			return lt
		},
	)
	coord.clientInstanceID = clientInstanceID
	coord.initialOffset = initialOffset
	coord.curRemoteAddr = stream.RemoteAddr()
	coord.subscribeUpgradeFn = func(lt proto.LinkType, ra string) (<-chan struct{}, func()) {
		return d.SubscribePeerLinkUpgrade(peerID, lt, ra)
	}
	ts := NewTerminalSession(coord.Write, coord.Resize, coord.Close)
	ts.SetDetachFunc(coord.Detach)
	ts.SetPTYSessionMetadata(sessionID, resp.Resumed, initialOffset)
	ts.SetLinkType(resp.LinkType)
	if overflowed {
		_ = ts.PushOutput([]byte(netd.PTYOverflowRecoverySequence))
	}
	coord.start(ts)
	return ts, nil
}

type peerPTYStream interface {
	io.ReadWriteCloser
	CancelRead(quic.StreamErrorCode)
	SetWriteDeadline(time.Time) error
}

func newInProcessPTYSessionID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("mpty-%d", time.Now().UnixNano())
	}
	return "mpty-" + hex.EncodeToString(b[:])
}

func newInProcessClientInstanceID() string {
	var b [12]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("mcli-%d", time.Now().UnixNano())
	}
	return "mcli-" + hex.EncodeToString(b[:])
}

func sanitizeMobilePTYSessionID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
			return ""
		}
	}
	return s
}

func isFatalInProcessPTYError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	for _, tok := range []string{
		"unauthorized",
		"forbidden",
		"revoked",
		"denied",
		"disabled",
		"not allowed",
		"different peer identity",
		"unknown peer",
		"has been closed",
		"session expired",
		"安全拦截",
		"审批",
	} {
		if strings.Contains(lower, tok) {
			return true
		}
	}
	return false
}

const (
	defaultPeerPTYReattachWait = 2 * time.Second
	defaultPeerPTYWriteTimeout = 3 * time.Second
	peerPTYControlDeniedRepeat = 2 * time.Second
)

type peerPTYTransientError struct {
	msg string
	err error
}

func (e *peerPTYTransientError) Error() string   { return e.msg }
func (e *peerPTYTransientError) Unwrap() error   { return e.err }
func (e *peerPTYTransientError) Timeout() bool   { return true }
func (e *peerPTYTransientError) Temporary() bool { return true }

// ErrPeerPTYReattachTimeout is returned by Write when an in-process PEER_PTY stream remains
// reattaching/migrating past the bounded interactive wait budget.
var ErrPeerPTYReattachTimeout error = &peerPTYTransientError{
	msg: "peer PTY is reconnecting; write timed out",
	err: context.DeadlineExceeded,
}

// deadlinePTYWriter applies a bounded write deadline strictly while PTYFrameWriter holds its
// mutex, preventing stalled QUIC stream windows from pinning outbound writers indefinitely and
// avoiding deadline-clear races during graceful Close/Detach.
type deadlinePTYWriter struct {
	stream    peerPTYStream
	timeoutNs *atomic.Int64
	closing   atomic.Bool
}

func (w *deadlinePTYWriter) markClosing() {
	w.closing.Store(true)
}

func (w *deadlinePTYWriter) Write(p []byte) (int, error) {
	timeout := defaultPeerPTYWriteTimeout
	if w.timeoutNs != nil {
		if ns := w.timeoutNs.Load(); ns > 0 {
			timeout = time.Duration(ns)
		}
	}
	isClosing := w.closing.Load()
	if isClosing {
		timeout = 250 * time.Millisecond
	}
	_ = w.stream.SetWriteDeadline(time.Now().Add(timeout))
	n, err := w.stream.Write(p)
	if err != nil {
		if n > 0 && n < len(p) {
			// A partial frame write desynchronizes length-prefixed PTY framing; abort this
			// stream leg so runStreamLoop reattaches cleanly at the exact ReceivedBytes offset.
			w.stream.CancelRead(0)
			_ = w.stream.Close()
		}
		return n, err
	}
	if !isClosing && !w.closing.Load() {
		_ = w.stream.SetWriteDeadline(time.Time{})
	}
	return n, nil
}

func formatPTYControlDeniedError(ctrl proto.PTYControlPayload) string {
	reason := strings.TrimSpace(ctrl.Reason)
	holder := strings.TrimSpace(ctrl.ControllerDeviceName)
	if holder == "" {
		holder = strings.TrimSpace(ctrl.ControllerNodeID)
	}
	if holder != "" && reason != "" {
		return fmt.Sprintf("control denied (%s): %s", holder, reason)
	}
	if holder != "" {
		return fmt.Sprintf("control denied: write control held by %s", holder)
	}
	if reason != "" {
		return fmt.Sprintf("control denied: %s", reason)
	}
	return "control denied: attachment does not hold write control"
}

type inProcessPeerPTYCoordinator struct {
	ctx                context.Context
	engine             *MeshMobileEngine
	peerID             string
	sessionID          string
	clientInstanceID   string
	attachMode         string
	term               string
	initialOffset      uint64
	openStreamFn       func(context.Context, proto.StreamOpenRequest) (peerPTYStream, proto.StreamOpenResponse, error)
	activeLinkFn       func() proto.LinkType
	subscribeUpgradeFn func(proto.LinkType, string) (<-chan struct{}, func())

	reattachWaitNs atomic.Int64
	writeTimeoutNs atomic.Int64

	mu                sync.Mutex
	curStream         peerPTYStream
	curDW             *deadlinePTYWriter
	curFW             *netd.PTYFrameWriter
	curLink           proto.LinkType
	curRemoteAddr     string
	curCols           uint16
	curRows           uint16
	gen               uint64
	reattaching       bool
	reattachDone      chan struct{}
	closed            bool
	exited            bool
	closedCh          chan struct{}
	claimedControlGen uint64
	hasLastDenied     bool
	lastDeniedGen     uint64
	lastDeniedCtrlID  uint64
	lastDeniedReason  string
	lastDeniedAt      time.Time
}

func newInProcessPeerPTYCoordinator(
	ctx context.Context,
	engine *MeshMobileEngine,
	peerID, sessionID string,
	cols, rows uint16,
	term string,
	initialStream peerPTYStream,
	initialLink proto.LinkType,
	openStreamFn func(context.Context, proto.StreamOpenRequest) (peerPTYStream, proto.StreamOpenResponse, error),
	activeLinkFn func() proto.LinkType,
) *inProcessPeerPTYCoordinator {
	if ctx == nil {
		ctx = context.Background()
	}
	c := &inProcessPeerPTYCoordinator{
		ctx:              ctx,
		engine:           engine,
		peerID:           peerID,
		sessionID:        sessionID,
		clientInstanceID: newInProcessClientInstanceID(),
		term:             term,
		openStreamFn:     openStreamFn,
		activeLinkFn:     activeLinkFn,
		curStream:        initialStream,
		curLink:          initialLink,
		curCols:          cols,
		curRows:          rows,
		gen:              1,
		closedCh:         make(chan struct{}),
	}
	if initialStream != nil {
		c.curDW, c.curFW = c.wrapStreamWriter(initialStream)
	}
	return c
}

func (c *inProcessPeerPTYCoordinator) wrapStreamWriter(s peerPTYStream) (*deadlinePTYWriter, *netd.PTYFrameWriter) {
	dw := &deadlinePTYWriter{
		stream:    s,
		timeoutNs: &c.writeTimeoutNs,
	}
	return dw, netd.NewPTYFrameWriter(dw)
}

func (c *inProcessPeerPTYCoordinator) effectiveReattachWait() time.Duration {
	if ns := c.reattachWaitNs.Load(); ns > 0 {
		return time.Duration(ns)
	}
	return defaultPeerPTYReattachWait
}

func (c *inProcessPeerPTYCoordinator) clearReattachLocked() {
	if c.reattaching {
		c.reattaching = false
		if c.reattachDone != nil {
			close(c.reattachDone)
			c.reattachDone = nil
		}
	}
}

func (c *inProcessPeerPTYCoordinator) clearControlDeniedLocked() {
	c.claimedControlGen = 0
	c.hasLastDenied = false
	c.lastDeniedGen = 0
	c.lastDeniedCtrlID = 0
	c.lastDeniedReason = ""
	c.lastDeniedAt = time.Time{}
}

func (c *inProcessPeerPTYCoordinator) handleControlDenied(ts *TerminalSession, ctrl proto.PTYControlPayload) {
	now := time.Now()
	var (
		notify      bool
		shouldClaim bool
		claimFW     *netd.PTYFrameWriter
		cols, rows  uint16
	)
	c.mu.Lock()
	gen := c.gen
	sameAsLast := c.hasLastDenied &&
		c.lastDeniedGen == gen &&
		c.lastDeniedCtrlID == ctrl.ControllerID &&
		c.lastDeniedReason == ctrl.Reason &&
		now.Sub(c.lastDeniedAt) < peerPTYControlDeniedRepeat
	if !sameAsLast {
		c.hasLastDenied = true
		c.lastDeniedGen = gen
		c.lastDeniedCtrlID = ctrl.ControllerID
		c.lastDeniedReason = ctrl.Reason
		c.lastDeniedAt = now
		notify = true
	}
	// Only auto-claim when no other attachment actively holds write control and this
	// coordinator was not opened in read-only observe mode.
	if !c.closed && !c.exited && !c.reattaching &&
		c.attachMode != proto.PTYAttachObserve &&
		ctrl.ControllerID == 0 &&
		c.curFW != nil &&
		c.claimedControlGen != gen {
		c.claimedControlGen = gen
		shouldClaim = true
		claimFW = c.curFW
		cols = c.curCols
		rows = c.curRows
	}
	c.mu.Unlock()

	if notify && ts != nil {
		ts.NotifyControlDenied(ctrl)
	}
	if shouldClaim && claimFW != nil {
		go func() {
			_ = claimFW.WriteControl(proto.PTYControlPayload{
				Action: proto.PTYControlClaimControl,
				Cols:   cols,
				Rows:   rows,
			})
		}()
	}
}

func (c *inProcessPeerPTYCoordinator) currentAttachment() (peerPTYStream, *netd.PTYFrameWriter, proto.LinkType, string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.curStream, c.curFW, c.curLink, c.curRemoteAddr
}

func (c *inProcessPeerPTYCoordinator) dimensions() (uint16, uint16) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.curCols, c.curRows
}

func (c *inProcessPeerPTYCoordinator) isClosed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed
}

func (c *inProcessPeerPTYCoordinator) beginReattach() {
	c.mu.Lock()
	if !c.closed && !c.exited && !c.reattaching {
		c.reattaching = true
		c.reattachDone = make(chan struct{})
	}
	c.mu.Unlock()
}

func (c *inProcessPeerPTYCoordinator) completeReattach(
	next peerPTYStream,
	linkType proto.LinkType,
	remoteAddr string,
	sentCols, sentRows uint16,
) {
	c.mu.Lock()
	if c.closed || c.exited {
		c.clearReattachLocked()
		c.mu.Unlock()
		next.CancelRead(0)
		_ = next.Close()
		return
	}
	c.curStream = next
	c.curDW, c.curFW = c.wrapStreamWriter(next)
	c.curLink = linkType
	c.curRemoteAddr = remoteAddr
	c.gen++
	c.clearControlDeniedLocked()
	c.clearReattachLocked()
	cols, rows := c.curCols, c.curRows
	fw := c.curFW
	c.mu.Unlock()

	// Server-side attach() already triggers SIGWINCH via RefreshSize(sentCols, sentRows) on resume;
	// only send an additional PTYFrameResize if dimensions changed while reattach was in flight.
	if cols > 0 && rows > 0 && fw != nil && (cols != sentCols || rows != sentRows) {
		_ = fw.WriteResize(cols, rows)
	}
}

func (c *inProcessPeerPTYCoordinator) failReattach() {
	c.mu.Lock()
	c.exited = true
	c.clearReattachLocked()
	c.mu.Unlock()
}

func (c *inProcessPeerPTYCoordinator) markExited() {
	c.mu.Lock()
	c.exited = true
	c.clearReattachLocked()
	c.mu.Unlock()
}

func (c *inProcessPeerPTYCoordinator) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	deadline := time.Now().Add(c.effectiveReattachWait())
	var waitTimer *time.Timer
	defer func() {
		if waitTimer != nil {
			waitTimer.Stop()
		}
	}()

	for attempt := 0; attempt < 3; attempt++ {
		c.mu.Lock()
		for c.reattaching && !c.closed && !c.exited {
			waitCh := c.reattachDone
			c.mu.Unlock()

			rem := time.Until(deadline)
			if rem <= 0 {
				return 0, ErrPeerPTYReattachTimeout
			}
			if waitTimer == nil {
				waitTimer = time.NewTimer(rem)
			} else {
				waitTimer.Reset(rem)
			}
			timedOut := false
			select {
			case <-waitCh:
			case <-c.closedCh:
				return 0, io.ErrClosedPipe
			case <-c.ctx.Done():
				return 0, io.ErrClosedPipe
			case <-waitTimer.C:
				timedOut = true
			}
			c.mu.Lock()
			if timedOut && c.reattaching && !c.closed && !c.exited {
				c.mu.Unlock()
				return 0, ErrPeerPTYReattachTimeout
			}
		}
		if c.closed || c.exited || c.curFW == nil {
			c.mu.Unlock()
			return 0, io.ErrClosedPipe
		}
		fw := c.curFW
		gen := c.gen
		c.mu.Unlock()

		err := fw.WriteData(p)
		if err == nil {
			return len(p), nil
		}

		c.mu.Lock()
		shouldRetry := !c.closed && !c.exited && (c.reattaching || c.gen != gen)
		c.mu.Unlock()
		if !shouldRetry {
			return 0, err
		}
	}
	return 0, io.ErrClosedPipe
}

func (c *inProcessPeerPTYCoordinator) Resize(cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return errors.New("invalid terminal dimensions")
	}
	c.mu.Lock()
	c.curCols = uint16(cols)
	c.curRows = uint16(rows)
	if c.closed || c.exited {
		c.mu.Unlock()
		return io.ErrClosedPipe
	}
	if c.reattaching || c.curFW == nil {
		// Updated dimensions will be sent automatically upon reattach completion.
		c.mu.Unlock()
		return nil
	}
	fw := c.curFW
	c.mu.Unlock()

	if err := fw.WriteResize(uint16(cols), uint16(rows)); err != nil {
		c.mu.Lock()
		migrating := c.reattaching && !c.closed && !c.exited
		c.mu.Unlock()
		if migrating {
			return nil
		}
		return err
	}
	return nil
}

func (c *inProcessPeerPTYCoordinator) Close() error {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return nil
	}
	c.closed = true
	c.clearReattachLocked()
	s := c.curStream
	dw := c.curDW
	fw := c.curFW
	alreadyExited := c.exited
	close(c.closedCh)
	c.mu.Unlock()

	if s == nil {
		return nil
	}
	if dw != nil {
		dw.markClosing()
	}
	if !alreadyExited && fw != nil && c.sessionID != "" {
		_ = s.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
		_ = fw.WriteClose()
	} else {
		_ = s.SetWriteDeadline(time.Now())
	}
	s.CancelRead(0)
	return s.Close()
}

// Detach sends a best-effort explicit PTYFrameDetach(9) and closes the active QUIC stream leg
// without sending PTYFrameClose so the remote 12-hour managedPTYSession stays alive for other
// attached devices and future reattach with SessionID + ReceivedBytes. Older peers that do not
// handle frame 9 ignore it and still detach cleanly on stream close.
func (c *inProcessPeerPTYCoordinator) Detach() error {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return nil
	}
	c.closed = true
	c.clearReattachLocked()
	alreadyExited := c.exited
	s := c.curStream
	dw := c.curDW
	fw := c.curFW
	close(c.closedCh)
	c.mu.Unlock()

	if s == nil {
		return nil
	}
	if dw != nil {
		dw.markClosing()
	}
	if !alreadyExited && fw != nil && c.sessionID != "" {
		_ = s.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
		_ = fw.WriteDetach()
	} else {
		_ = s.SetWriteDeadline(time.Now())
	}
	s.CancelRead(0)
	return s.Close()
}

func (c *inProcessPeerPTYCoordinator) start(ts *TerminalSession) {
	go func() {
		select {
		case <-c.ctx.Done():
			_ = ts.Close()
		case <-c.closedCh:
		}
	}()

	go c.runStreamLoop(ts)
}

func (c *inProcessPeerPTYCoordinator) runStreamLoop(ts *TerminalSession) {
	const (
		ptyKeepaliveInterval = 20 * time.Second
		maxMissedPTYPongs    = 3
		relayUpgradePollTick = 80 * time.Millisecond
		maxReconnectWindow   = 2 * time.Minute
	)

	receivedBytes := c.initialOffset
	ts.SetReceivedBytes(receivedBytes)
	readScratch := make([]byte, 0, 16*1024)

	for {
		stream, fw, linkType, remoteAddr := c.currentAttachment()
		if stream == nil || c.isClosed() {
			ts.Finish(0, io.EOF)
			return
		}

		attemptDone := make(chan struct{})
		var migrated atomic.Bool
		var lastRecvNs atomic.Int64
		lastRecvNs.Store(time.Now().UnixNano())

		// Periodic PTY keepalive ping + missed-pong liveness detection while attached.
		go func(activeStream peerPTYStream, activeFW *netd.PTYFrameWriter, done <-chan struct{}) {
			ticker := time.NewTicker(ptyKeepaliveInterval)
			defer ticker.Stop()
			var lastPingSentNs int64
			missedPongs := 0
			for {
				select {
				case <-done:
					return
				case <-c.closedCh:
					return
				case <-c.ctx.Done():
					return
				case <-ticker.C:
					if lastPingSentNs > 0 {
						if lastRecvNs.Load() >= lastPingSentNs {
							missedPongs = 0
						} else {
							missedPongs++
							if missedPongs >= maxMissedPTYPongs {
								activeStream.CancelRead(0)
								_ = activeStream.Close()
								return
							}
						}
					}
					lastPingSentNs = time.Now().UnixNano()
					if err := activeFW.WritePing(); err != nil {
						activeStream.CancelRead(0)
						_ = activeStream.Close()
						return
					}
				}
			}
		}(stream, fw, attemptDone)

		// Watch for LinkRelay -> LinkDirect or worse-tier LinkDirect -> better-tier LinkDirect upgrades
		// and trigger 0ms seamless migration.
		if c.subscribeUpgradeFn != nil {
			upCh, unsub := c.subscribeUpgradeFn(linkType, remoteAddr)
			go func(activeStream peerPTYStream, done <-chan struct{}) {
				defer unsub()
				select {
				case <-done:
					return
				case <-c.closedCh:
					return
				case <-c.ctx.Done():
					return
				case <-upCh:
					migrated.Store(true)
					c.beginReattach()
					activeStream.CancelRead(0)
					_ = activeStream.Close()
				}
			}(stream, attemptDone)
		} else if linkType == proto.LinkRelay && c.activeLinkFn != nil {
			go func(activeStream peerPTYStream, done <-chan struct{}) {
				triggerMigrationIfDirect := func() bool {
					if c.activeLinkFn() != proto.LinkDirect {
						return false
					}
					migrated.Store(true)
					c.beginReattach()
					activeStream.CancelRead(0)
					_ = activeStream.Close()
					return true
				}
				if triggerMigrationIfDirect() {
					return
				}

				ticker := time.NewTicker(relayUpgradePollTick)
				defer ticker.Stop()
				for {
					var upSig <-chan struct{}
					if c.engine != nil {
						upSig = c.engine.subscribeUpgradeSignal()
					}
					select {
					case <-done:
						return
					case <-c.closedCh:
						return
					case <-c.ctx.Done():
						return
					case <-upSig:
						if triggerMigrationIfDirect() {
							return
						}
					case <-ticker.C:
						if triggerMigrationIfDirect() {
							return
						}
					}
				}
			}(stream, attemptDone)
		}

		var readErr error
		var exited bool
		var exitCode int
		var pendingRecoverySkip int

		for {
			var ft byte
			var payload []byte
			var rerr error
			ft, payload, readScratch, rerr = netd.ReadPTYFrameInto(stream, readScratch)
			if rerr != nil {
				readErr = rerr
				break
			}
			lastRecvNs.Store(time.Now().UnixNano())
			switch ft {
			case proto.PTYFrameData:
				if len(payload) > 0 {
					if perr := ts.PushOutput(payload); perr != nil {
						close(attemptDone)
						_ = c.Close()
						return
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
					ts.SetReceivedBytes(receivedBytes)
				}
			case proto.PTYFrameControl:
				var ctrl proto.PTYControlPayload
				if json.Unmarshal(payload, &ctrl) == nil {
					switch ctrl.Action {
					case proto.PTYControlOverflowReset:
						if ctrl.BaseOffset > receivedBytes {
							receivedBytes = ctrl.BaseOffset
							ts.SetReceivedBytes(receivedBytes)
						}
						if ctrl.RecoveryBytes > 0 {
							pendingRecoverySkip = ctrl.RecoveryBytes
						}
					case proto.PTYControlDenied:
						c.handleControlDenied(ts, ctrl)
					case proto.PTYControlPresenceUpdate:
						if ctrl.YourRole == proto.PTYRoleController || ctrl.WriteMode == proto.PTYWriteModeShared {
							c.mu.Lock()
							c.clearControlDeniedLocked()
							c.mu.Unlock()
							ts.ClearControlDenied()
						}
					}
				}
			case proto.PTYFramePong:
				// keepalive ack recorded via lastRecvNs
			case proto.PTYFrameMigrate:
				migrated.Store(true)
				c.beginReattach()
			case proto.PTYFrameExit:
				var exitEnv netd.PTYExitPayload
				_ = json.Unmarshal(payload, &exitEnv)
				exitCode = exitEnv.ExitCode
				exited = true
			}
			if exited || migrated.Load() {
				break
			}
		}

		close(attemptDone)
		_ = stream.Close()

		if exited {
			c.markExited()
			ts.Finish(exitCode, nil)
			return
		}
		if c.isClosed() || c.ctx.Err() != nil {
			ts.Finish(0, io.EOF)
			return
		}
		if isFatalInProcessPTYError(readErr) && !migrated.Load() {
			c.failReattach()
			ts.Finish(0, readErr)
			return
		}

		c.beginReattach()
		reattached := false
		backoff := 150 * time.Millisecond
		disconnectStart := time.Now()
		immediateFirstAttempt := migrated.Load()
		if !immediateFirstAttempt && c.activeLinkFn != nil && c.activeLinkFn() == proto.LinkDirect {
			immediateFirstAttempt = true
		}

		var lastReattachErr error
		for !c.isClosed() && c.ctx.Err() == nil && c.openStreamFn != nil {
			if !immediateFirstAttempt {
				if time.Since(disconnectStart) > maxReconnectWindow {
					break
				}
				timer := time.NewTimer(backoff)
				select {
				case <-c.closedCh:
					timer.Stop()
					c.failReattach()
					ts.Finish(0, io.EOF)
					return
				case <-c.ctx.Done():
					timer.Stop()
					c.failReattach()
					ts.Finish(0, io.EOF)
					return
				case <-timer.C:
				}
				if backoff < 2*time.Second {
					backoff *= 2
					if backoff > 2*time.Second {
						backoff = 2 * time.Second
					}
				}
			}
			immediateFirstAttempt = false

			sentCols, sentRows := c.dimensions()
			reattachCtx, cancelReattach := context.WithTimeout(c.ctx, 8*time.Second)
			nextStream, nextResp, nextErr := c.openStreamFn(reattachCtx, proto.StreamOpenRequest{
				Kind:             proto.StreamPeerPTY,
				Cols:             sentCols,
				Rows:             sentRows,
				Term:             c.term,
				SessionID:        c.sessionID,
				ResumeOffset:     receivedBytes,
				ClientInstanceID: c.clientInstanceID,
			})
			cancelReattach()

			if nextErr != nil {
				lastReattachErr = nextErr
				if isFatalInProcessPTYError(nextErr) {
					break
				}
				continue
			}

			if !nextResp.Resumed {
				// Remote peer restarted or does not support persistent PTY sessions; abort cleanly.
				_ = nextStream.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
				_ = netd.NewPTYFrameWriter(nextStream).WriteClose()
				nextStream.CancelRead(0)
				_ = nextStream.Close()
				lastReattachErr = errors.New("remote PTY session expired or does not support seamless resume")
				break
			}

			if nextResp.BaseOffset > receivedBytes {
				receivedBytes = nextResp.BaseOffset
				ts.SetReceivedBytes(receivedBytes)
				// Detached ring-buffer overflow: emit local VT mode recovery sequence before
				// streaming the aligned ring tail without advancing receivedBytes.
				if perr := ts.PushOutput([]byte(netd.PTYOverflowRecoverySequence)); perr != nil {
					_ = nextStream.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
					_ = netd.NewPTYFrameWriter(nextStream).WriteClose()
					nextStream.CancelRead(0)
					_ = nextStream.Close()
					c.failReattach()
					return
				}
			}
			var nextRemoteAddr string
			if ra, ok := nextStream.(interface{ RemoteAddr() string }); ok {
				nextRemoteAddr = ra.RemoteAddr()
			}
			c.completeReattach(nextStream, nextResp.LinkType, nextRemoteAddr, sentCols, sentRows)
			ts.ClearControlDenied()
			ts.SetLinkType(nextResp.LinkType)
			reattached = true
			break
		}

		if !reattached {
			if lastReattachErr == nil {
				lastReattachErr = readErr
			}
			c.failReattach()
			ts.Finish(0, lastReattachErr)
			return
		}
	}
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
	linkType   proto.LinkType
}

func (c *streamNetConn) Read(b []byte) (int, error)  { return c.rwc.Read(b) }
func (c *streamNetConn) Write(b []byte) (int, error) { return c.rwc.Write(b) }
func (c *streamNetConn) Close() error                { return c.rwc.Close() }
func (c *streamNetConn) LocalAddr() net.Addr         { return c.localAddr }
func (c *streamNetConn) RemoteAddr() net.Addr        { return c.remoteAddr }
func (c *streamNetConn) LinkType() proto.LinkType    { return c.linkType }
func (c *streamNetConn) MeshLinkType() string        { return string(c.linkType) }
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
