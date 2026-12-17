package sshcore

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/crypto/ssh"
)

func cloneIntPtr(p *int) *int {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

// ExpandPath expands leading "~" or "~/" using os.UserHomeDir.
func ExpandPath(p string) string {
	p = strings.TrimSpace(p)
	if p == "" {
		return ""
	}
	if p == "~" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return home
		}
		return p
	}
	if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

type authObserver struct {
	mu      sync.Mutex
	methods []string
	seen    map[string]bool
}

func newAuthObserver() *authObserver {
	return &authObserver{seen: make(map[string]bool)}
}

func (o *authObserver) record(method string) {
	if o == nil || method == "" {
		return
	}
	o.mu.Lock()
	if !o.seen[method] {
		o.seen[method] = true
		o.methods = append(o.methods, method)
	}
	o.mu.Unlock()
}

// recordAll records the methods the server currently allows.
func (o *authObserver) recordAll(methods []string) {
	for _, m := range methods {
		o.record(m)
	}
}

func (o *authObserver) list() []string {
	if o == nil {
		return []string{}
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if len(o.methods) == 0 {
		return []string{}
	}
	out := make([]string, len(o.methods))
	copy(out, o.methods)
	return out
}

func isOTPOrChallengePrompt(instruction, question string, echo bool) bool {
	combined := strings.ToLower(strings.TrimSpace(instruction) + " " + strings.TrimSpace(question))
	otpKeywords := []string{
		"verification code",
		"one-time",
		"one time",
		"otp",
		"totp",
		"authenticator",
		"2fa",
		"two-factor",
		"two factor",
		"duo",
		"passcode",
		"security code",
		"token",
		"mfa",
		"验证码",
		"动态口令",
		"动态码",
		"二次验证",
	}
	for _, kw := range otpKeywords {
		if strings.Contains(combined, kw) {
			return true
		}
	}
	if echo && !isPasswordPrompt(question) {
		return true
	}
	return false
}

func isPasswordPrompt(question string) bool {
	q := strings.ToLower(strings.TrimSpace(question))
	return strings.Contains(q, "password") || strings.Contains(q, "密码")
}

func isVirtualKeyURI(p string) bool {
	lower := strings.ToLower(strings.TrimSpace(p))
	return strings.HasPrefix(lower, "se://") || strings.HasPrefix(lower, "keychain://")
}

// wrapHostKeyCallback adapts the injected HostKeyCallbackFunc to ssh.HostKeyCallback,
// failing closed with ErrHostKeyUnknown when no callback is configured.
func wrapHostKeyCallback(
	ctx context.Context,
	serverID string,
	isJump bool,
	jumpHop *int,
	host string,
	port int,
	username string,
	opts DialOptions,
	onKeySeen func(algo, fingerprint string),
) ssh.HostKeyCallback {
	port = normalizePort(port)
	host = strings.TrimSpace(host)
	serverID = strings.TrimSpace(serverID)
	username = strings.TrimSpace(username)
	hopCopy := cloneIntPtr(jumpHop)
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))

	verify := opts.HostKeyCallback
	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		algo := key.Type()
		fp := ssh.FingerprintSHA256(key)
		if onKeySeen != nil {
			onKeySeen(algo, fp)
		}
		if verify == nil {
			return fmt.Errorf("%w: %s (%s %s)", ErrHostKeyUnknown, hostPort, algo, fp)
		}
		return verify(ctx, HostKeyCheckInfo{
			ServerID: serverID,
			IsJump:   isJump,
			JumpHop:  cloneIntPtr(hopCopy),
			Host:     host,
			Port:     port,
			Username: username,
			Hostname: hostname,
			Remote:   remote,
			Key:      key,
		})
	}
}
