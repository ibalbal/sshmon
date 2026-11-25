package server

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base32"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	defaultMinPasswordLength = 8
	maxPasswordBytes         = 128

	totpDigits = 6
	totpPeriod = 30

	recoveryCodeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
	recoveryCodeCount    = 8

	loginWindowDuration    = 5 * time.Minute
	maxLoginFailuresUserIP = 8
	maxLoginFailuresPerIP  = 24
	maxRegisterPerIP       = 30
	maxRedeemFailuresKey   = 10
)

// ValidatePasswordStrength enforces minimum character length and maximum byte length (preventing Argon2id DoS).
func ValidatePasswordStrength(password string, minLen int) error {
	if minLen <= 0 {
		minLen = defaultMinPasswordLength
	}
	if len(password) > maxPasswordBytes {
		return fmt.Errorf("密码长度不能超过 %d 字节", maxPasswordBytes)
	}
	if utf8.RuneCountInString(password) < minLen {
		return fmt.Errorf("密码长度至少需要 %d 位字符", minLen)
	}
	return nil
}

// DecodeNodeEd25519PublicKey validates and canonicalizes a base64-encoded 32-byte Ed25519 public key.
func DecodeNodeEd25519PublicKey(raw string) (ed25519.PublicKey, string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, "", errors.New("empty public key")
	}
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		if decoded, err := enc.DecodeString(s); err == nil && len(decoded) == ed25519.PublicKeySize {
			out := make([]byte, ed25519.PublicKeySize)
			copy(out, decoded)
			return ed25519.PublicKey(out), base64.StdEncoding.EncodeToString(out), nil
		}
	}
	return nil, "", errors.New("invalid 32-byte Ed25519 public key")
}

// ============================================================================
// RFC 6238 TOTP Two-Factor Authentication & Single-Use Recovery Codes
// ============================================================================

var totpBase32 = base32.StdEncoding.WithPadding(base32.NoPadding)

// GenerateTOTPSecret creates a 160-bit random Base32 TOTP secret (RFC 6238).
func GenerateTOTPSecret() (string, error) {
	var raw [20]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return totpBase32.EncodeToString(raw[:]), nil
}

// BuildOTPAuthURL builds a standard otpauth://totp/ URI compatible with Apple Passwords, Google Authenticator, 1Password, etc.
func BuildOTPAuthURL(issuer, username, secretBase32 string) string {
	if strings.TrimSpace(issuer) == "" {
		issuer = "SSHMon"
	}
	label := url.PathEscape(issuer + ":" + username)
	q := url.Values{}
	q.Set("secret", strings.ToUpper(strings.TrimSpace(secretBase32)))
	q.Set("issuer", issuer)
	q.Set("algorithm", "SHA1")
	q.Set("digits", "6")
	q.Set("period", "30")
	return "otpauth://totp/" + label + "?" + q.Encode()
}

// ComputeTOTPCode computes the 6-digit RFC 6238 TOTP code at timestamp t.
func ComputeTOTPCode(secretBase32 string, t time.Time) (string, error) {
	cleaned := strings.ToUpper(strings.NewReplacer(" ", "", "-", "").Replace(strings.TrimSpace(secretBase32)))
	key, err := totpBase32.DecodeString(cleaned)
	if err != nil || len(key) == 0 {
		return "", errors.New("invalid totp secret")
	}
	counter := uint64(t.Unix() / totpPeriod)
	var msg [8]byte
	binary.BigEndian.PutUint64(msg[:], counter)

	mac := hmac.New(sha1.New, key)
	_, _ = mac.Write(msg[:])
	sum := mac.Sum(nil)
	offset := sum[len(sum)-1] & 0x0f
	binCode := (uint32(sum[offset]&0x7f) << 24) |
		(uint32(sum[offset+1]) << 16) |
		(uint32(sum[offset+2]) << 8) |
		uint32(sum[offset+3])
	otp := binCode % 1_000_000
	return fmt.Sprintf("%06d", otp), nil
}

// VerifyTOTPCode checks a 6-digit TOTP code within ±1 time step (±30s clock skew tolerance) in constant time.
func VerifyTOTPCode(secretBase32, code string, now time.Time) bool {
	cleanedCode := strings.NewReplacer(" ", "", "-", "").Replace(strings.TrimSpace(code))
	if len(cleanedCode) != totpDigits {
		return false
	}
	for i := 0; i < len(cleanedCode); i++ {
		if cleanedCode[i] < '0' || cleanedCode[i] > '9' {
			return false
		}
	}
	matched := 0
	for step := -1; step <= 1; step++ {
		candidate, err := ComputeTOTPCode(secretBase32, now.Add(time.Duration(step*totpPeriod)*time.Second))
		if err == nil && subtle.ConstantTimeCompare([]byte(candidate), []byte(cleanedCode)) == 1 {
			matched = 1
		}
	}
	return matched == 1
}

// GenerateRecoveryCodes generates 8 single-use recovery codes (XXXX-XXXX) and their SHA-256 hex hashes.
func GenerateRecoveryCodes() ([]string, string, error) {
	plain := make([]string, 0, recoveryCodeCount)
	hashes := make([]string, 0, recoveryCodeCount)
	for i := 0; i < recoveryCodeCount; i++ {
		var b [8]byte
		if _, err := rand.Read(b[:]); err != nil {
			return nil, "", err
		}
		var code [9]byte
		for j := 0; j < 4; j++ {
			code[j] = recoveryCodeAlphabet[int(b[j])%len(recoveryCodeAlphabet)]
		}
		code[4] = '-'
		for j := 0; j < 4; j++ {
			code[5+j] = recoveryCodeAlphabet[int(b[4+j])%len(recoveryCodeAlphabet)]
		}
		cStr := string(code[:])
		plain = append(plain, cStr)
		hashes = append(hashes, hashRecoveryCode(cStr))
	}
	rawJSON, err := json.Marshal(hashes)
	if err != nil {
		return nil, "", err
	}
	return plain, string(rawJSON), nil
}

func normalizeRecoveryCode(raw string) string {
	return strings.ToUpper(strings.NewReplacer(" ", "", "-", "").Replace(strings.TrimSpace(raw)))
}

func hashRecoveryCode(raw string) string {
	norm := normalizeRecoveryCode(raw)
	sum := sha256.Sum256([]byte("sshmon-recovery-v1:" + norm))
	return hex.EncodeToString(sum[:])
}

// ConsumeRecoveryCode checks if code matches an unused recovery code hash, removing it atomically from the list.
func ConsumeRecoveryCode(hashesJSON, code string) (bool, string) {
	norm := normalizeRecoveryCode(code)
	if len(norm) < 8 || strings.TrimSpace(hashesJSON) == "" {
		return false, hashesJSON
	}
	var hashes []string
	if err := json.Unmarshal([]byte(hashesJSON), &hashes); err != nil || len(hashes) == 0 {
		return false, hashesJSON
	}
	target := hashRecoveryCode(norm)
	matchedIdx := -1
	for i, h := range hashes {
		if subtle.ConstantTimeCompare([]byte(h), []byte(target)) == 1 {
			matchedIdx = i
		}
	}
	if matchedIdx < 0 {
		return false, hashesJSON
	}
	remaining := make([]string, 0, len(hashes)-1)
	for i, h := range hashes {
		if i != matchedIdx {
			remaining = append(remaining, h)
		}
	}
	out, err := json.Marshal(remaining)
	if err != nil {
		return true, "[]"
	}
	return true, string(out)
}

// ============================================================================
// Brute-Force & Abuse Sliding-Window Rate Limiter
// ============================================================================

type windowCounter struct {
	count   int
	resetAt time.Time
}

type AuthRateLimiter struct {
	mu          sync.Mutex
	loginUserIP map[string]windowCounter
	loginIP     map[string]windowCounter
	registerIP  map[string]windowCounter
	redeemKey   map[string]windowCounter
	lastPrune   time.Time
}

func newAuthRateLimiter() *AuthRateLimiter {
	return &AuthRateLimiter{
		loginUserIP: make(map[string]windowCounter),
		loginIP:     make(map[string]windowCounter),
		registerIP:  make(map[string]windowCounter),
		redeemKey:   make(map[string]windowCounter),
	}
}

func (l *AuthRateLimiter) pruneLocked(now time.Time) {
	if !l.lastPrune.IsZero() && now.Sub(l.lastPrune) < time.Minute {
		return
	}
	l.lastPrune = now
	for k, v := range l.loginUserIP {
		if !now.Before(v.resetAt) {
			delete(l.loginUserIP, k)
		}
	}
	for k, v := range l.loginIP {
		if !now.Before(v.resetAt) {
			delete(l.loginIP, k)
		}
	}
	for k, v := range l.registerIP {
		if !now.Before(v.resetAt) {
			delete(l.registerIP, k)
		}
	}
	for k, v := range l.redeemKey {
		if !now.Before(v.resetAt) {
			delete(l.redeemKey, k)
		}
	}
}

func isExceededLocked(m map[string]windowCounter, key string, limit int, now time.Time) bool {
	c, ok := m[key]
	if !ok || !now.Before(c.resetAt) {
		return false
	}
	return c.count >= limit
}

func incrementLocked(m map[string]windowCounter, key string, window time.Duration, now time.Time) int {
	c, ok := m[key]
	if !ok || !now.Before(c.resetAt) {
		c = windowCounter{count: 1, resetAt: now.Add(window)}
	} else {
		c.count++
	}
	m[key] = c
	return c.count
}

func (l *AuthRateLimiter) CheckLoginAllowed(ip, username string, now time.Time) bool {
	userKey := ip + "|" + strings.ToLower(strings.TrimSpace(username))
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked(now)
	if isExceededLocked(l.loginUserIP, userKey, maxLoginFailuresUserIP, now) {
		return false
	}
	if isExceededLocked(l.loginIP, ip, maxLoginFailuresPerIP, now) {
		return false
	}
	return true
}

func (l *AuthRateLimiter) RecordLoginFailure(ip, username string, now time.Time) int {
	userKey := ip + "|" + strings.ToLower(strings.TrimSpace(username))
	l.mu.Lock()
	defer l.mu.Unlock()
	streak := incrementLocked(l.loginUserIP, userKey, loginWindowDuration, now)
	incrementLocked(l.loginIP, ip, loginWindowDuration, now)
	return streak
}

func (l *AuthRateLimiter) ClearLoginFailures(ip, username string) {
	userKey := ip + "|" + strings.ToLower(strings.TrimSpace(username))
	l.mu.Lock()
	delete(l.loginUserIP, userKey)
	l.mu.Unlock()
}

func (l *AuthRateLimiter) AllowRegister(ip string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked(now)
	if isExceededLocked(l.registerIP, ip, maxRegisterPerIP, now) {
		return false
	}
	incrementLocked(l.registerIP, ip, loginWindowDuration, now)
	return true
}

func (l *AuthRateLimiter) CheckRedeemAllowed(userID, ip string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked(now)
	if userID != "" && isExceededLocked(l.redeemKey, "u:"+userID, maxRedeemFailuresKey, now) {
		return false
	}
	if ip != "" && isExceededLocked(l.redeemKey, "ip:"+ip, maxRedeemFailuresKey*2, now) {
		return false
	}
	return true
}

func (l *AuthRateLimiter) RecordRedeemFailure(userID, ip string, now time.Time) {
	l.mu.Lock()
	if userID != "" {
		incrementLocked(l.redeemKey, "u:"+userID, loginWindowDuration, now)
	}
	if ip != "" {
		incrementLocked(l.redeemKey, "ip:"+ip, loginWindowDuration, now)
	}
	l.mu.Unlock()
}

func parseTrustedProxies(entries []string) []netip.Prefix {
	if len(entries) == 0 {
		return nil
	}
	prefixes := make([]netip.Prefix, 0, len(entries))
	for _, raw := range entries {
		for _, part := range strings.Split(raw, ",") {
			s := strings.TrimSpace(part)
			if s == "" {
				continue
			}
			if prefix, err := netip.ParsePrefix(s); err == nil {
				addr := prefix.Addr().Unmap()
				bits := prefix.Bits()
				if prefix.Addr().Is4In6() && bits >= 96 {
					bits -= 96
				}
				if normalized, perr := addr.Prefix(bits); perr == nil {
					prefixes = append(prefixes, normalized)
				} else {
					prefixes = append(prefixes, prefix.Masked())
				}
				continue
			}
			if addr, err := netip.ParseAddr(strings.Trim(s, "[]")); err == nil {
				unmapped := addr.Unmap()
				prefixes = append(prefixes, netip.PrefixFrom(unmapped, unmapped.BitLen()))
			}
		}
	}
	return prefixes
}

func isTrustedProxyAddr(ip netip.Addr, trusted []netip.Prefix) bool {
	if !ip.IsValid() || len(trusted) == 0 {
		return false
	}
	unmapped := ip.Unmap()
	for _, prefix := range trusted {
		if prefix.Contains(unmapped) {
			return true
		}
	}
	return false
}

func parseIPCandidate(raw string) (netip.Addr, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return netip.Addr{}, false
	}
	if addr, err := netip.ParseAddr(strings.Trim(s, "[]")); err == nil {
		return addr.Unmap(), true
	}
	if host, _, err := net.SplitHostPort(s); err == nil && host != "" {
		if addr, err := netip.ParseAddr(strings.Trim(host, "[]")); err == nil {
			return addr.Unmap(), true
		}
	}
	return netip.Addr{}, false
}

func extractClientIP(r *http.Request, trustedProxies []netip.Prefix) string {
	if r == nil {
		return "unknown"
	}
	remoteRaw := strings.TrimSpace(r.RemoteAddr)
	if remoteRaw == "" {
		return "unknown"
	}
	remoteHost := remoteRaw
	if host, _, err := net.SplitHostPort(remoteRaw); err == nil && host != "" {
		remoteHost = host
	}
	remoteIP, remoteValid := parseIPCandidate(remoteHost)
	fallback := remoteHost
	if remoteValid {
		fallback = remoteIP.String()
	}

	// Only honor forwarded headers when RemoteAddr belongs to an explicitly trusted proxy CIDR.
	if !remoteValid || !isTrustedProxyAddr(remoteIP, trustedProxies) {
		return fallback
	}

	xffValues := r.Header.Values("X-Forwarded-For")
	if len(xffValues) > 0 {
		hops := make([]string, 0, len(xffValues)*2)
		for _, hdr := range xffValues {
			for _, part := range strings.Split(hdr, ",") {
				if trimmed := strings.TrimSpace(part); trimmed != "" {
					hops = append(hops, trimmed)
				}
			}
		}
		for i := len(hops) - 1; i >= 0; i-- {
			ip, ok := parseIPCandidate(hops[i])
			if !ok {
				break
			}
			if isTrustedProxyAddr(ip, trustedProxies) {
				continue
			}
			return ip.String()
		}
	}

	if realIPRaw := strings.TrimSpace(r.Header.Get("X-Real-IP")); realIPRaw != "" {
		if realIP, ok := parseIPCandidate(realIPRaw); ok {
			return realIP.String()
		}
	}

	return fallback
}

// ============================================================================
// Origin Validation & HTTP Security Headers
// ============================================================================

func isLoopbackHostname(host string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	return h == "localhost" || h == "127.0.0.1" || h == "::1" || strings.HasSuffix(h, ".localhost")
}

// IsAllowedBrowserOrigin allows native non-browser clients (empty Origin), same-host origins,
// local dev servers (localhost / 127.0.0.1), the configured PublicServerURL origin, and any
// explicitly configured allowedOrigins (e.g. https://sshmon.com calling https://api.sshmon.com).
func IsAllowedBrowserOrigin(r *http.Request, publicServerURL string, allowedOrigins ...string) bool {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		return true
	}
	ou, err := url.Parse(origin)
	if err != nil || ou.Host == "" {
		return false
	}
	scheme := strings.ToLower(ou.Scheme)
	if scheme != "https" && scheme != "http" {
		return false
	}
	if strings.EqualFold(ou.Host, r.Host) {
		return true
	}
	if isLoopbackHostname(ou.Hostname()) {
		return true
	}
	if strings.TrimSpace(publicServerURL) != "" {
		if pu, perr := url.Parse(strings.TrimSpace(publicServerURL)); perr == nil && pu.Host != "" {
			if strings.EqualFold(ou.Host, pu.Host) && strings.EqualFold(ou.Scheme, pu.Scheme) {
				return true
			}
		}
	}
	for _, raw := range allowedOrigins {
		for _, part := range strings.Split(raw, ",") {
			entry := strings.TrimRight(strings.TrimSpace(part), "/")
			if entry == "" || entry == "*" {
				continue
			}
			if strings.Contains(entry, "://") {
				if au, aerr := url.Parse(entry); aerr == nil && au.Host != "" {
					if strings.EqualFold(ou.Host, au.Host) && strings.EqualFold(ou.Scheme, au.Scheme) {
						return true
					}
				}
			} else if strings.EqualFold(ou.Host, entry) {
				return true
			}
		}
	}
	return false
}
