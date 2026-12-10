package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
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

func defaultInProcessDeviceName() string {
	if runtime.GOOS == "ios" {
		return "iPhone"
	}
	if h, err := os.Hostname(); err == nil && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	return "Mac"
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
		if err := os.Remove(sessionPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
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

	return e.restartDaemon(ctx, *bundle, nil)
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

	return e.restartDaemon(ctx, bundle, nil)
}

func (e *MeshMobileEngine) RefreshToken(ctx context.Context) (*AuthSessionBundle, error) {
	_, previous := e.daemonState()
	if previous == nil || previous.ServerURL == "" || previous.RefreshToken == "" {
		return nil, errors.New("当前没有可刷新的登录会话")
	}
	cur := *previous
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
	return e.restartDaemon(ctx, cur, previous)
}
