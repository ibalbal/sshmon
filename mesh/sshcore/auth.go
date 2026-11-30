package sshcore

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

var knownHostsMu sync.Mutex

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

type authSpec struct {
	Host           string
	Port           int
	Username       string
	AuthMethod     string
	Password       string
	PrivateKeyPath string
	PrivateKeyPEM  string
	Passphrase     string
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

func loadPrivateKeySigner(
	ctx context.Context,
	spec authSpec,
	broker *PromptBroker,
	sessionID string,
) (ssh.Signer, error) {
	var pemBytes []byte
	keyDesc := "inline key"
	if strings.TrimSpace(spec.PrivateKeyPEM) != "" {
		pemBytes = []byte(strings.TrimSpace(spec.PrivateKeyPEM))
	} else if strings.TrimSpace(spec.PrivateKeyPath) != "" {
		expanded := ExpandPath(spec.PrivateKeyPath)
		keyDesc = expanded
		raw, err := os.ReadFile(expanded)
		if err != nil {
			return nil, fmt.Errorf("read private key %s: %w", expanded, err)
		}
		pemBytes = raw
	} else {
		return nil, errors.New("missing private key path or PEM")
	}

	if spec.Passphrase != "" {
		signer, err := ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(spec.Passphrase))
		if err == nil {
			return signer, nil
		}
		// Fall back to unencrypted parse if the key is actually unencrypted.
		if plain, perr := ssh.ParsePrivateKey(pemBytes); perr == nil {
			return plain, nil
		}
		return nil, fmt.Errorf("parse encrypted private key: %w", err)
	}

	signer, err := ssh.ParsePrivateKey(pemBytes)
	if err == nil {
		return signer, nil
	}
	var pmErr *ssh.PassphraseMissingError
	if !errors.As(err, &pmErr) {
		return nil, fmt.Errorf("parse private key: %w", err)
	}
	if broker == nil {
		return nil, ErrPassphraseRequired
	}

	resp, perr := broker.Ask(ctx, PromptItem{
		SessionID:  sessionID,
		Kind:       PromptPassphrase,
		Host:       spec.Host,
		Port:       spec.Port,
		Username:   spec.Username,
		Title:      "输入私钥口令",
		PromptText: fmt.Sprintf("Enter passphrase for key '%s':", keyDesc),
		Echo:       false,
	})
	if perr != nil {
		return nil, perr
	}
	if !resp.Accepted {
		return nil, ErrPromptCancelled
	}
	signer, err = ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(resp.Secret))
	if err != nil {
		return nil, fmt.Errorf("parse private key with passphrase: %w", err)
	}
	return signer, nil
}

func loadDefaultUserSigners() []ssh.Signer {
	if runtime.GOOS == "ios" {
		return nil
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return nil
	}
	names := []string{"id_ed25519", "id_ecdsa", "id_rsa"}
	var signers []ssh.Signer
	for _, name := range names {
		p := filepath.Join(home, ".ssh", name)
		raw, rerr := os.ReadFile(p)
		if rerr != nil {
			continue
		}
		if s, perr := ssh.ParsePrivateKey(raw); perr == nil {
			signers = append(signers, s)
		}
	}
	return signers
}

func buildAuthMethods(
	ctx context.Context,
	spec authSpec,
	broker *PromptBroker,
	sessionID string,
	obs *authObserver,
	probeOnlyFallbacks bool,
) ([]ssh.AuthMethod, func(), error) {
	method := normalizeAuthMethod(spec.AuthMethod)
	var methods []ssh.AuthMethod
	var cleanups []func()
	cleanup := func() {
		for _, fn := range cleanups {
			if fn != nil {
				fn()
			}
		}
	}

	var kbdMu sync.Mutex
	usedStaticPass := false
	usedPromptedPass := false

	makeKeyboardInteractive := func(allowStaticPassword bool, allowPasswordPrompt bool) ssh.AuthMethod {
		return ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
			obs.record("keyboard-interactive")
			if len(questions) == 0 {
				return nil, nil
			}
			answers := make([]string, len(questions))
			for i, q := range questions {
				echo := i < len(echos) && echos[i]
				isOTP := isOTPOrChallengePrompt(instruction, q, echo)
				isPwd := isPasswordPrompt(q) && !isOTP

				kbdMu.Lock()
				canUseStatic := allowStaticPassword && !usedStaticPass && spec.Password != "" && isPwd
				if canUseStatic {
					usedStaticPass = true
				}
				kbdMu.Unlock()

				if canUseStatic {
					answers[i] = spec.Password
					continue
				}

				if broker != nil {
					kind := PromptOneTimeCode
					title := "二次验证 (2FA / OTP)"
					if isPwd {
						if !allowPasswordPrompt {
							return nil, ErrAuthFailed
						}
						kind = PromptPassword
						title = "输入 SSH 密码"
					}
					resp, err := broker.Ask(ctx, PromptItem{
						SessionID:   sessionID,
						Kind:        kind,
						Host:        spec.Host,
						Port:        spec.Port,
						Username:    spec.Username,
						Title:       title,
						Instruction: strings.TrimSpace(instruction),
						PromptText:  strings.TrimSpace(q),
						Echo:        echo,
					})
					if err != nil {
						return nil, err
					}
					if !resp.Accepted {
						return nil, ErrPromptCancelled
					}
					answers[i] = resp.Secret
					continue
				}

				// Non-interactive fallback: allow static password for generic non-OTP prompts once.
				kbdMu.Lock()
				canFallbackStatic := allowStaticPassword && !usedStaticPass && spec.Password != "" && !isOTP
				if canFallbackStatic {
					usedStaticPass = true
				}
				kbdMu.Unlock()
				if canFallbackStatic {
					answers[i] = spec.Password
					continue
				}
				return nil, ErrAuthFailed
			}
			return answers, nil
		})
	}

	makePasswordCallback := func() ssh.AuthMethod {
		return ssh.PasswordCallback(func() (string, error) {
			obs.record("password")
			if spec.Password != "" {
				return spec.Password, nil
			}
			if broker == nil {
				return "", ErrAuthFailed
			}
			kbdMu.Lock()
			alreadyPrompted := usedPromptedPass
			if !alreadyPrompted {
				usedPromptedPass = true
			}
			kbdMu.Unlock()
			if alreadyPrompted {
				return "", ErrAuthFailed
			}
			resp, err := broker.Ask(ctx, PromptItem{
				SessionID:  sessionID,
				Kind:       PromptPassword,
				Host:       spec.Host,
				Port:       spec.Port,
				Username:   spec.Username,
				Title:      "输入 SSH 密码",
				PromptText: fmt.Sprintf("%s@%s's password:", spec.Username, spec.Host),
				Echo:       false,
			})
			if err != nil {
				return "", err
			}
			if !resp.Accepted {
				return "", ErrPromptCancelled
			}
			return resp.Secret, nil
		})
	}

	hasPublicKey := false
	hasPassword := false
	hasKbdInt := false

	switch method {
	case "privateKey":
		signer, err := loadPrivateKeySigner(ctx, spec, broker, sessionID)
		if err != nil {
			cleanup()
			return nil, nil, err
		}
		methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			obs.record("publickey")
			return []ssh.Signer{signer}, nil
		}))
		hasPublicKey = true
		if broker != nil {
			// Support publickey + keyboard-interactive (2FA/TOTP) chained auth!
			methods = append(methods, makeKeyboardInteractive(false, false))
			hasKbdInt = true
		}

	case "agent":
		defaultSigners := loadDefaultUserSigners()
		agSigners, agClose, hasAgent := collectAgentSigners()
		if hasAgent && agClose != nil {
			cleanups = append(cleanups, agClose)
		}
		var combined []ssh.Signer
		combined = append(combined, agSigners...)
		combined = append(combined, defaultSigners...)
		if spec.PrivateKeyPEM != "" || spec.PrivateKeyPath != "" {
			if signer, err := loadPrivateKeySigner(ctx, spec, broker, sessionID); err == nil {
				combined = append(combined, signer)
			}
		}
		if len(combined) > 0 {
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				obs.record("publickey")
				return combined, nil
			}))
			hasPublicKey = true
		}
		if broker != nil {
			methods = append(methods, makeKeyboardInteractive(spec.Password != "", true))
			hasKbdInt = true
		}
		if !hasPublicKey && spec.Password != "" {
			methods = append(methods, makePasswordCallback())
			hasPassword = true
		}

	case "password":
		if spec.Password == "" && broker == nil {
			cleanup()
			return nil, nil, fmt.Errorf("%w: missing SSH password", ErrAuthFailed)
		}
		methods = append(methods, makePasswordCallback())
		hasPassword = true
		methods = append(methods, makeKeyboardInteractive(true, true))
		hasKbdInt = true

	default: // "automatic"
		if strings.TrimSpace(spec.PrivateKeyPEM) != "" || strings.TrimSpace(spec.PrivateKeyPath) != "" {
			signer, err := loadPrivateKeySigner(ctx, spec, broker, sessionID)
			if err != nil {
				cleanup()
				return nil, nil, err
			}
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				obs.record("publickey")
				return []ssh.Signer{signer}, nil
			}))
			hasPublicKey = true
		} else {
			defaultSigners := loadDefaultUserSigners()
			if agSigners, closeFn, ok := collectAgentSigners(); ok {
				if closeFn != nil {
					cleanups = append(cleanups, closeFn)
				}
				all := append(agSigners, defaultSigners...)
				if len(all) > 0 {
					methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
						obs.record("publickey")
						return all, nil
					}))
					hasPublicKey = true
				}
			} else if len(defaultSigners) > 0 {
				methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
					obs.record("publickey")
					return defaultSigners, nil
				}))
				hasPublicKey = true
			}
		}
		if spec.Password != "" || broker != nil {
			methods = append(methods, makePasswordCallback())
			hasPassword = true
			methods = append(methods, makeKeyboardInteractive(true, true))
			hasKbdInt = true
		}
	}

	if probeOnlyFallbacks && obs != nil {
		// Append zero-network-traffic probe observers so failed auth still discovers which
		// methods the server advertised in SSH_MSG_USERAUTH_FAILURE.
		if !hasPublicKey {
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				obs.record("publickey")
				return nil, nil
			}))
		}
		if !hasPassword {
			methods = append(methods, ssh.PasswordCallback(func() (string, error) {
				obs.record("password")
				return "", ErrAuthFailed
			}))
		}
		if !hasKbdInt {
			methods = append(methods, ssh.KeyboardInteractive(func(_, _ string, _ []string, _ []bool) ([]string, error) {
				obs.record("keyboard-interactive")
				return nil, ErrAuthFailed
			}))
		}
	}

	if len(methods) == 0 {
		cleanup()
		return nil, nil, fmt.Errorf("%w: no authentication method configured", ErrAuthFailed)
	}
	return methods, cleanup, nil
}

// buildHostKeyCallback returns a strict fail-closed ssh.HostKeyCallback.
// On desktop platforms, it verifies against OpenSSH known_hosts files (checking primaryPath and ~/.ssh/known_hosts),
// surfaces hostKeyUnknown / hostKeyChanged through PromptBroker, and persists accepted keys to primaryPath.
func buildHostKeyCallback(
	ctx context.Context,
	isJump bool,
	host string,
	port int,
	username string,
	knownHostsPath string,
	opts DialOptions,
	onKeySeen func(algo, fingerprint string),
) ssh.HostKeyCallback {
	port = normalizePort(port)
	hostPort := net.JoinHostPort(strings.TrimSpace(host), strconv.Itoa(port))

	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		algo := key.Type()
		fp := ssh.FingerprintSHA256(key)
		if onKeySeen != nil {
			onKeySeen(algo, fp)
		}

		if opts.CustomHostKeyCallback != nil {
			return opts.CustomHostKeyCallback(isJump, host, port, hostname, remote, key)
		}

		primaryPath := ExpandPath(knownHostsPath)
		var files []string
		if primaryPath != "" {
			if st, err := os.Stat(primaryPath); err == nil && !st.IsDir() {
				files = append(files, primaryPath)
			}
		}
		if runtime.GOOS != "ios" {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				defaultKH := filepath.Join(home, ".ssh", "known_hosts")
				if primaryPath == "" {
					primaryPath = defaultKH
				}
				if defaultKH != primaryPath {
					if st, serr := os.Stat(defaultKH); serr == nil && !st.IsDir() {
						files = append(files, defaultKH)
					}
				} else if len(files) == 0 {
					if st, serr := os.Stat(defaultKH); serr == nil && !st.IsDir() {
						files = append(files, defaultKH)
					}
				}
			}
		}

		isChanged := false
		if len(files) > 0 {
			knownHostsMu.Lock()
			cb, cbErr := knownhosts.New(files...)
			knownHostsMu.Unlock()
			if cbErr == nil {
				checkRemote := remote
				if checkRemote == nil {
					checkRemote = knownHostAddr(hostPort)
				} else if _, _, serr := net.SplitHostPort(checkRemote.String()); serr != nil {
					checkRemote = knownHostAddr(hostPort)
				}
				checkErr := cb(hostPort, checkRemote, key)
				if checkErr == nil {
					return nil
				}
				var keyErr *knownhosts.KeyError
				if errors.As(checkErr, &keyErr) && len(keyErr.Want) > 0 {
					isChanged = true
				}
			}
		}

		if opts.Broker == nil {
			if isChanged {
				return fmt.Errorf("%w: %s (%s %s)", ErrHostKeyChanged, hostPort, algo, fp)
			}
			return fmt.Errorf("%w: %s (%s %s)", ErrHostKeyUnknown, hostPort, algo, fp)
		}

		kind := PromptHostKeyUnknown
		title := "验证服务器主机指纹"
		promptText := fmt.Sprintf("The authenticity of host '%s' can't be established.\n%s key fingerprint is %s.\nAre you sure you want to continue connecting?", hostPort, algo, fp)
		if isChanged {
			kind = PromptHostKeyChanged
			title = "警告：服务器主机密钥已变更"
			promptText = fmt.Sprintf("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED for '%s'!\nPresented %s key fingerprint: %s.\nAccept new host key?", hostPort, algo, fp)
		}

		resp, err := opts.Broker.Ask(ctx, PromptItem{
			SessionID:   opts.PromptSessionID,
			Kind:        kind,
			Host:        host,
			Port:        port,
			Username:    username,
			Algorithm:   algo,
			Fingerprint: fp,
			Title:       title,
			PromptText:  promptText,
			Echo:        true,
		})
		if err != nil {
			return err
		}
		if !resp.Accepted {
			if isChanged {
				return fmt.Errorf("%w: %s", ErrHostKeyChanged, hostPort)
			}
			return fmt.Errorf("%w: %s", ErrHostTrustRejected, hostPort)
		}

		if primaryPath != "" {
			if err := upsertKnownHostLine(primaryPath, hostPort, key, isChanged); err != nil {
				return fmt.Errorf("persist known_hosts %s: %w", primaryPath, err)
			}
		}
		return nil
	}
}

func upsertKnownHostLine(filePath, hostPort string, key ssh.PublicKey, replaceExisting bool) error {
	knownHostsMu.Lock()
	defer knownHostsMu.Unlock()

	dir := filepath.Dir(filePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}

	normalized := knownhosts.Normalize(hostPort)
	newLine := knownhosts.Line([]string{normalized}, key)

	var kept []string
	if raw, err := os.ReadFile(filePath); err == nil {
		sc := bufio.NewScanner(strings.NewReader(string(raw)))
		sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
		for sc.Scan() {
			line := sc.Text()
			trimmed := strings.TrimSpace(line)
			if replaceExisting && trimmed != "" && !strings.HasPrefix(trimmed, "#") {
				fields := strings.Fields(trimmed)
				if len(fields) >= 3 && knownHostEntryMatches(fields[0], normalized) {
					continue
				}
			}
			kept = append(kept, line)
		}
	}
	kept = append(kept, newLine)
	content := strings.Join(kept, "\n") + "\n"

	tmp := filePath + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o600); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o600); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, filePath); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func knownHostEntryMatches(hostsField, normalized string) bool {
	for _, token := range strings.Split(hostsField, ",") {
		if strings.TrimSpace(token) == normalized {
			return true
		}
	}
	return false
}
