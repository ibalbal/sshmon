package sshcore

import (
	"bufio"
	"bytes"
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
	Host            string
	Port            int
	Username        string
	AuthMethod      string
	Password        string
	PrivateKeyPath  string
	IdentityFiles   []string
	PrivateKeyPEM   string
	Passphrase      string
	CertificatePath string
	CertificatePEM  string
	IdentityAgent   string
	ExternalKeys    []ExternalKeySpec
	ExternalSign    ExternalSignFunc
}

func authSpecFromRequest(req ConnectionRequest, host string, port int, opts DialOptions) authSpec {
	user := strings.TrimSpace(req.Username)
	extSign := opts.ExternalSign
	if extSign == nil && opts.Broker != nil {
		extSign = BrokerExternalSignFunc(opts.Broker, opts.PromptSessionID, host, port, user)
	}
	return authSpec{
		Host:            host,
		Port:            port,
		Username:        user,
		AuthMethod:      req.AuthMethod,
		Password:        req.Password,
		PrivateKeyPath:  req.PrivateKeyPath,
		IdentityFiles:   req.IdentityFiles,
		PrivateKeyPEM:   req.PrivateKeyPEM,
		Passphrase:      req.Passphrase,
		CertificatePath: req.CertificatePath,
		CertificatePEM:  req.CertificatePEM,
		IdentityAgent:   req.IdentityAgent,
		ExternalKeys:    req.ExternalKeys,
		ExternalSign:    extSign,
	}
}

func authSpecFromJump(hop JumpConfig, host string, port int, opts DialOptions) authSpec {
	user := strings.TrimSpace(hop.Username)
	extSign := opts.ExternalSign
	if extSign == nil && opts.Broker != nil {
		extSign = BrokerExternalSignFunc(opts.Broker, opts.PromptSessionID, host, port, user)
	}
	return authSpec{
		Host:            host,
		Port:            port,
		Username:        user,
		AuthMethod:      hop.AuthMethod,
		Password:        hop.Password,
		PrivateKeyPath:  hop.PrivateKeyPath,
		IdentityFiles:   hop.IdentityFiles,
		PrivateKeyPEM:   hop.PrivateKeyPEM,
		Passphrase:      hop.Passphrase,
		CertificatePath: hop.CertificatePath,
		CertificatePEM:  hop.CertificatePEM,
		IdentityAgent:   hop.IdentityAgent,
		ExternalKeys:    hop.ExternalKeys,
		ExternalSign:    extSign,
	}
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

func isVirtualKeyURI(p string) bool {
	lower := strings.ToLower(strings.TrimSpace(p))
	return strings.HasPrefix(lower, "se://") || strings.HasPrefix(lower, "keychain://")
}

func parsePrivateKeyBytes(
	ctx context.Context,
	pemBytes []byte,
	keyDesc string,
	spec authSpec,
	broker *PromptBroker,
	sessionID string,
) (ssh.Signer, error) {
	if spec.Passphrase != "" {
		signer, err := ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(spec.Passphrase))
		if err == nil {
			return signer, nil
		}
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

func wrapCompanionCertIfPresent(privateKeyPath string, baseSigner ssh.Signer) []ssh.Signer {
	if baseSigner == nil {
		return nil
	}
	if cert := discoverCompanionUserCert(privateKeyPath, baseSigner.PublicKey()); cert != nil {
		if cs, err := ssh.NewCertSigner(cert, baseSigner); err == nil {
			return []ssh.Signer{cs, baseSigner}
		}
	}
	return []ssh.Signer{baseSigner}
}

func deduplicateSigners(signers []ssh.Signer) []ssh.Signer {
	if len(signers) <= 1 {
		return signers
	}
	out := make([]ssh.Signer, 0, len(signers))
	var seen [][]byte
	for _, s := range signers {
		if s == nil || s.PublicKey() == nil {
			continue
		}
		blob := s.PublicKey().Marshal()
		dup := false
		for _, prev := range seen {
			if bytes.Equal(prev, blob) {
				dup = true
				break
			}
		}
		if !dup {
			seen = append(seen, blob)
			out = append(out, s)
		}
	}
	return out
}

func hasExplicitKeyMaterial(spec authSpec) bool {
	if len(spec.ExternalKeys) > 0 ||
		strings.TrimSpace(spec.PrivateKeyPEM) != "" ||
		strings.TrimSpace(spec.PrivateKeyPath) != "" ||
		strings.TrimSpace(spec.CertificatePEM) != "" ||
		strings.TrimSpace(spec.CertificatePath) != "" {
		return true
	}
	for _, f := range spec.IdentityFiles {
		if strings.TrimSpace(f) != "" {
			return true
		}
	}
	return false
}

func loadConfiguredKeySigners(
	ctx context.Context,
	spec authSpec,
	broker *PromptBroker,
	sessionID string,
	lazyAgent func() []ssh.Signer,
) ([]ssh.Signer, error) {
	var signers []ssh.Signer

	// 1. Hardware-bound external keys (Apple Secure Enclave P-256 / FIDO2 sk-*).
	if len(spec.ExternalKeys) > 0 {
		if spec.ExternalSign == nil {
			return nil, fmt.Errorf("%w: hardware external key %q requires an active ExternalSign bridge", ErrAuthFailed, spec.ExternalKeys[0].KeyRef)
		}
		extSigners, err := buildExternalKeySigners(ctx, spec.ExternalKeys, spec.ExternalSign)
		if err != nil {
			return nil, err
		}
		signers = append(signers, extSigners...)
	}

	resolvePEMOrSK := func(pemBytes []byte, keyPath string, keyDesc string) ([]ssh.Signer, error) {
		if skPub, ok := extractFIDO2SKPublicKeyFromPrivateKeyStub(pemBytes, keyPath); ok {
			skBlob := skPub.Marshal()
			for _, ag := range lazyAgent() {
				if ag != nil && ag.PublicKey() != nil && bytes.Equal(ag.PublicKey().Marshal(), skBlob) {
					return wrapCompanionCertIfPresent(keyPath, ag), nil
				}
			}
			if spec.ExternalSign != nil {
				ref := strings.TrimSpace(keyPath)
				if ref == "" {
					ref = "fido2:" + ssh.FingerprintSHA256(skPub)
				}
				return wrapCompanionCertIfPresent(keyPath, NewExternalSSHSigner(ctx, skPub, ref, spec.ExternalSign)), nil
			}
			return nil, fmt.Errorf("%w: FIDO2 security key (%s) requires SSH agent (SSH_AUTH_SOCK / IdentityAgent) or hardware signer", ErrAuthFailed, skPub.Type())
		}
		baseSigner, err := parsePrivateKeyBytes(ctx, pemBytes, keyDesc, spec, broker, sessionID)
		if err != nil {
			return nil, err
		}
		return wrapCompanionCertIfPresent(keyPath, baseSigner), nil
	}

	// 2. Inline PrivateKeyPEM (Keychain / security-scoped bookmark / iOS Keychain).
	if strings.TrimSpace(spec.PrivateKeyPEM) != "" {
		desc := "inline key"
		if strings.TrimSpace(spec.PrivateKeyPath) != "" {
			desc = ExpandPath(spec.PrivateKeyPath)
		}
		loaded, err := resolvePEMOrSK([]byte(strings.TrimSpace(spec.PrivateKeyPEM)), spec.PrivateKeyPath, desc)
		if err != nil {
			return nil, err
		}
		signers = append(signers, loaded...)
	}

	// 3. File-based PrivateKeyPath + multi-key IdentityFiles.
	var fileCandidates []string
	seenPaths := make(map[string]struct{})
	addCandidate := func(raw string) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || isVirtualKeyURI(trimmed) {
			return
		}
		expanded := ExpandPath(trimmed)
		if _, dup := seenPaths[expanded]; dup {
			return
		}
		seenPaths[expanded] = struct{}{}
		fileCandidates = append(fileCandidates, expanded)
	}
	if strings.TrimSpace(spec.PrivateKeyPEM) == "" {
		addCandidate(spec.PrivateKeyPath)
	}
	for _, f := range spec.IdentityFiles {
		addCandidate(f)
	}

	var firstFileErr error
	for _, candidate := range fileCandidates {
		raw, rerr := os.ReadFile(candidate)
		if rerr != nil {
			if firstFileErr == nil {
				firstFileErr = fmt.Errorf("read private key %s: %w", candidate, rerr)
			}
			// When multiple IdentityFiles are configured (e.g. ~/.ssh/config), tolerate non-existent fallback paths.
			if len(fileCandidates) > 1 && errors.Is(rerr, os.ErrNotExist) {
				continue
			}
			if len(signers) == 0 && len(fileCandidates) == 1 {
				return nil, firstFileErr
			}
			continue
		}
		loaded, perr := resolvePEMOrSK(raw, candidate, candidate)
		if perr != nil {
			if errors.Is(perr, ErrPassphraseRequired) || errors.Is(perr, ErrPromptCancelled) || errors.Is(perr, ErrPromptTimedOut) {
				return nil, perr
			}
			if firstFileErr == nil {
				firstFileErr = perr
			}
			if len(fileCandidates) == 1 && len(signers) == 0 {
				return nil, perr
			}
			continue
		}
		signers = append(signers, loaded...)
	}

	// 4. Explicit SSH User Certificate (CertificatePEM / CertificatePath).
	explicitCert, certErr := resolveExplicitCertificate(spec.CertificatePEM, spec.CertificatePath)
	if certErr != nil {
		return nil, certErr
	}
	if explicitCert != nil {
		// Allow binding an explicit user certificate against an IdentityAgent-held key (e.g. 1Password / Secretive / YubiKey)
		// when no file/PEM signer matched yet.
		withCert, bindErr := attachExplicitCertificateToSigners(signers, explicitCert)
		if bindErr != nil {
			agSigners := lazyAgent()
			if len(agSigners) > 0 {
				combined := append(append([]ssh.Signer(nil), signers...), agSigners...)
				withCert, bindErr = attachExplicitCertificateToSigners(combined, explicitCert)
			}
			if bindErr != nil {
				return nil, bindErr
			}
		}
		signers = withCert
	}

	if len(signers) == 0 {
		// Check if an explicit IdentityAgent was configured alongside privateKey mode.
		if strings.TrimSpace(spec.IdentityAgent) != "" && !strings.EqualFold(strings.TrimSpace(spec.IdentityAgent), "none") {
			if ag := lazyAgent(); len(ag) > 0 {
				return deduplicateSigners(ag), nil
			}
		}
		if firstFileErr != nil {
			return nil, firstFileErr
		}
		if isVirtualKeyURI(spec.PrivateKeyPath) {
			return nil, fmt.Errorf("%w: hardware/keychain key %q was not resolved before handshake", ErrAuthFailed, spec.PrivateKeyPath)
		}
		return nil, errors.New("missing private key path or PEM")
	}

	return deduplicateSigners(signers), nil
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
			signers = append(signers, wrapCompanionCertIfPresent(p, s)...)
		}
	}
	return deduplicateSigners(signers)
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

	var agentOnce sync.Once
	var cachedAgentSigners []ssh.Signer
	var hasAgentConn bool
	getAgentSigners := func() []ssh.Signer {
		agentOnce.Do(func() {
			agSigners, agClose, ok := collectAgentSignersWithConfig(spec.IdentityAgent)
			if ok {
				hasAgentConn = true
				cachedAgentSigners = agSigners
				if agClose != nil {
					cleanups = append(cleanups, agClose)
				}
			}
		})
		return cachedAgentSigners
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
		signers, err := loadConfiguredKeySigners(ctx, spec, broker, sessionID, getAgentSigners)
		if err != nil {
			cleanup()
			return nil, nil, err
		}
		methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			obs.record("publickey")
			return signers, nil
		}))
		hasPublicKey = true
		if broker != nil {
			// Support publickey + keyboard-interactive (2FA/TOTP) chained auth!
			methods = append(methods, makeKeyboardInteractive(false, false))
			hasKbdInt = true
		}

	case "agent":
		agSigners := getAgentSigners()
		var combined []ssh.Signer
		if hasExplicitKeyMaterial(spec) {
			if configured, err := loadConfiguredKeySigners(ctx, spec, broker, sessionID, getAgentSigners); err == nil {
				combined = append(combined, configured...)
			} else if strings.TrimSpace(spec.CertificatePEM) != "" || strings.TrimSpace(spec.CertificatePath) != "" {
				cleanup()
				return nil, nil, err
			}
		}
		combined = append(combined, agSigners...)
		if !strings.EqualFold(strings.TrimSpace(spec.IdentityAgent), "none") {
			combined = append(combined, loadDefaultUserSigners()...)
		}
		combined = deduplicateSigners(combined)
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
		var combined []ssh.Signer
		if hasExplicitKeyMaterial(spec) {
			configured, err := loadConfiguredKeySigners(ctx, spec, broker, sessionID, getAgentSigners)
			if err != nil {
				cleanup()
				return nil, nil, err
			}
			combined = append(combined, configured...)
			// When multi-IdentityFile or custom IdentityAgent is also configured in automatic mode, append agent keys after explicit keys.
			if strings.TrimSpace(spec.IdentityAgent) != "" && !strings.EqualFold(strings.TrimSpace(spec.IdentityAgent), "none") {
				combined = append(combined, getAgentSigners()...)
			}
		} else {
			agSigners := getAgentSigners()
			defaultSigners := loadDefaultUserSigners()
			if hasAgentConn {
				combined = append(combined, agSigners...)
			}
			combined = append(combined, defaultSigners...)
		}
		combined = deduplicateSigners(combined)
		if len(combined) > 0 {
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				obs.record("publickey")
				return combined, nil
			}))
			hasPublicKey = true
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
