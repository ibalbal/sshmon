package server

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"

	"sshmon/mesh/proto"
)

const (
	apnsProductionDefaultURL = "https://api.push.apple.com"
	apnsSandboxDefaultURL    = "https://api.sandbox.push.apple.com"
	apnsTokenCacheTTL        = 50 * time.Minute
)

type apnsAlertBody struct {
	Title string `json:"title"`
	Body  string `json:"body"`
}

type apnsAPS struct {
	Alert             apnsAlertBody `json:"alert"`
	Sound             string        `json:"sound"`
	InterruptionLevel string        `json:"interruption-level"`
}

// APNsPushPayload matches the exact wire contract for iOS time-sensitive alert banners & deep links.
type APNsPushPayload struct {
	APS      apnsAPS `json:"aps"`
	HostID   string  `json:"hostID"`
	HostName string  `json:"hostName"`
	Metric   string  `json:"metric"`
	Kind     string  `json:"kind"`
}

// ParseAPNsPrivateKey parses an Apple .p8 PKCS#8 (or SEC1) ECDSA P-256 private key from PEM or raw base64.
func ParseAPNsPrivateKey(raw string) (*ecdsa.PrivateKey, error) {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return nil, errors.New("empty APNs .p8 private key")
	}
	cleaned = strings.ReplaceAll(cleaned, `\n`, "\n")
	cleaned = strings.ReplaceAll(cleaned, "\r\n", "\n")

	var der []byte
	if block, _ := pem.Decode([]byte(cleaned)); block != nil {
		der = block.Bytes
	} else {
		b64 := strings.NewReplacer("\n", "", " ", "", "\t", "").Replace(cleaned)
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil {
			return nil, errors.New("invalid PEM or base64 encoding for APNs .p8 private key")
		}
		der = decoded
	}

	if parsed, err := x509.ParsePKCS8PrivateKey(der); err == nil {
		ecKey, ok := parsed.(*ecdsa.PrivateKey)
		if !ok {
			return nil, errors.New("APNs .p8 key is not an ECDSA private key")
		}
		if ecKey.Curve != elliptic.P256() {
			return nil, errors.New("APNs .p8 key must use P-256 (prime256v1) curve")
		}
		return ecKey, nil
	}

	if ecKey, err := x509.ParseECPrivateKey(der); err == nil {
		if ecKey.Curve != elliptic.P256() {
			return nil, errors.New("APNs EC key must use P-256 (prime256v1) curve")
		}
		return ecKey, nil
	}

	return nil, errors.New("failed to parse APNs .p8 private key (expected PKCS#8 P-256 key)")
}

// APNsNotifier delivers official Apple Push Notification service HTTP/2 pushes signed with ES256 .p8 keys.
type APNsNotifier struct {
	srv *Server

	mu            sync.Mutex
	httpClient    *http.Client
	prodBaseURL   string
	sandBaseURL   string
	nowFn         func() time.Time
	cachedJWT     string
	cachedAt      time.Time
	cachedTeamID  string
	cachedKeyID   string
	cachedKeyHash string
}

func NewAPNsNotifier(srv *Server) *APNsNotifier {
	tr := &http.Transport{
		ForceAttemptHTTP2: true,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
		MaxIdleConns:        16,
		MaxIdleConnsPerHost: 8,
		IdleConnTimeout:     90 * time.Second,
	}
	return &APNsNotifier{
		srv: srv,
		httpClient: &http.Client{
			Transport: tr,
			Timeout:   10 * time.Second,
		},
		prodBaseURL: apnsProductionDefaultURL,
		sandBaseURL: apnsSandboxDefaultURL,
		nowFn:       func() time.Time { return time.Now().UTC() },
	}
}

func (n *APNsNotifier) Name() string {
	return "apns"
}

// SetEndpointOverrides overrides production/sandbox APNs URLs and HTTP client (used by HTTP/2 tests).
func (n *APNsNotifier) SetEndpointOverrides(prodURL, sandboxURL string, client *http.Client) {
	n.mu.Lock()
	if strings.TrimSpace(prodURL) != "" {
		n.prodBaseURL = strings.TrimRight(strings.TrimSpace(prodURL), "/")
	}
	if strings.TrimSpace(sandboxURL) != "" {
		n.sandBaseURL = strings.TrimRight(strings.TrimSpace(sandboxURL), "/")
	}
	if client != nil {
		n.httpClient = client
	}
	n.mu.Unlock()
}

// SetClockForTest overrides the clock used for ES256 provider JWT caching tests.
func (n *APNsNotifier) SetClockForTest(fn func() time.Time) {
	n.mu.Lock()
	if fn != nil {
		n.nowFn = fn
	}
	n.mu.Unlock()
}

// InvalidateTokenCache clears the cached ES256 provider token when APNs credentials change.
func (n *APNsNotifier) InvalidateTokenCache() {
	n.mu.Lock()
	n.cachedJWT = ""
	n.cachedAt = time.Time{}
	n.cachedTeamID = ""
	n.cachedKeyID = ""
	n.cachedKeyHash = ""
	n.mu.Unlock()
}

func (n *APNsNotifier) providerToken(teamID, keyID, privateKeyPEM string) (string, error) {
	sum := sha256.Sum256([]byte(privateKeyPEM))
	keyHash := hex.EncodeToString(sum[:])

	n.mu.Lock()
	defer n.mu.Unlock()

	now := n.nowFn()
	if n.cachedJWT != "" &&
		n.cachedTeamID == teamID &&
		n.cachedKeyID == keyID &&
		n.cachedKeyHash == keyHash &&
		!n.cachedAt.IsZero() &&
		now.Sub(n.cachedAt) >= 0 &&
		now.Sub(n.cachedAt) < apnsTokenCacheTTL {
		return n.cachedJWT, nil
	}

	privKey, err := ParseAPNsPrivateKey(privateKeyPEM)
	if err != nil {
		return "", err
	}

	tok := jwt.NewWithClaims(jwt.SigningMethodES256, jwt.MapClaims{
		"iss": teamID,
		"iat": now.Unix(),
	})
	tok.Header["kid"] = keyID

	signed, err := tok.SignedString(privKey)
	if err != nil {
		return "", fmt.Errorf("sign APNs ES256 JWT: %w", err)
	}

	n.cachedJWT = signed
	n.cachedAt = now
	n.cachedTeamID = teamID
	n.cachedKeyID = keyID
	n.cachedKeyHash = keyHash
	return signed, nil
}

func (n *APNsNotifier) Notify(ctx context.Context, userID string, ev AlertNotification) error {
	if n.srv == nil || n.srv.db == nil || userID == "" {
		return nil
	}

	st := n.srv.getSettings()
	teamID := strings.TrimSpace(st.APNsTeamID)
	keyID := strings.TrimSpace(st.APNsKeyID)
	privPEM := strings.TrimSpace(st.APNsPrivateKeyPEM)
	if !st.APNsEnabled || teamID == "" || keyID == "" || privPEM == "" {
		return nil
	}

	var devices []PushDeviceTokenModel
	if err := n.srv.db.Where("user_id = ?", userID).Find(&devices).Error; err != nil || len(devices) == 0 {
		return err
	}

	jwtToken, err := n.providerToken(teamID, keyID, privPEM)
	if err != nil {
		return err
	}

	payload := APNsPushPayload{
		APS: apnsAPS{
			Alert: apnsAlertBody{
				Title: ev.Title,
				Body:  ev.Body,
			},
			Sound:             "default",
			InterruptionLevel: "time-sensitive",
		},
		HostID:   ev.HostID,
		HostName: ev.HostName,
		Metric:   ev.Metric,
		Kind:     ev.Kind,
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	n.mu.Lock()
	client := n.httpClient
	prodBase := n.prodBaseURL
	sandBase := n.sandBaseURL
	n.mu.Unlock()

	defaultBundle := strings.TrimSpace(st.APNsBundleID)
	if defaultBundle == "" {
		defaultBundle = proto.DefaultIOSBundleID
	}
	defaultEnv := strings.ToLower(strings.TrimSpace(st.APNsEnvironment))

	var firstErr error
	for i := range devices {
		dev := &devices[i]
		env := strings.ToLower(strings.TrimSpace(dev.Environment))
		if env == "" {
			env = defaultEnv
		}
		baseURL := prodBase
		if env == "sandbox" {
			baseURL = sandBase
		}

		topic := strings.TrimSpace(dev.BundleID)
		if topic == "" {
			topic = defaultBundle
		}

		reqURL := baseURL + "/3/device/" + dev.DeviceToken
		req, rerr := http.NewRequestWithContext(ctx, http.MethodPost, reqURL, bytes.NewReader(bodyBytes))
		if rerr != nil {
			if firstErr == nil {
				firstErr = rerr
			}
			continue
		}
		req.Header.Set("authorization", "bearer "+jwtToken)
		req.Header.Set("apns-push-type", "alert")
		req.Header.Set("apns-priority", "10")
		req.Header.Set("apns-topic", topic)
		req.Header.Set("content-type", "application/json")

		resp, derr := client.Do(req)
		if derr != nil {
			if firstErr == nil {
				firstErr = derr
			}
			continue
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 8192))
		_ = resp.Body.Close()

		if resp.StatusCode == http.StatusGone {
			// Auto-clean 410 Unregistered device tokens immediately.
			_ = n.srv.db.Delete(&PushDeviceTokenModel{}, "id = ?", dev.ID).Error
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			if firstErr == nil {
				firstErr = fmt.Errorf("apns HTTP %d for device %s", resp.StatusCode, dev.ID)
			}
		}
	}

	return firstErr
}
