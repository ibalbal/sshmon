// Package openssh launches the hosted SSH fallback and implements its control
// socket helpers.
package openssh

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

type Mode uint8

const (
	Script Mode = iota
	PTY
	SFTP
	Command
	MasterOnly
)

const (
	helperTokenEnv   = "AIRTTY_HELPER_TOKEN"
	controlSocketEnv = "AIRTTY_CONTROL_SOCKET"
	serverPIDEnv     = "AIRTTY_CONTROL_PID"
	jumpHopEnv       = "AIRTTY_HELPER_JUMP_HOP"
)

type HelperEnv struct {
	Executable string
	Socket     string
	Token      string
	ServerPID  int
}

type Options struct {
	Target   conn.ConnectionTarget
	Scope    context.Context
	ScopeKey string
	// Identity pulls inline keys only after winning the startup slot.
	Identity       func(index int) (conn.EndpointCredentials, error)
	DeclarationKey string
	Helper         HelperEnv
	Mode           Mode
	Command        string
	Trust          *conn.FileTrustStore
	JumpAliases    []string
}

type Invocation struct {
	Owner              *sshcore.BusinessOwner
	Executable         string
	Args               []string
	Env                map[string]string
	ControlSocket      string
	DeclarationKey     string
	Master             *Master
	Reused             bool
	passwordRequired   bool
	jumpStderr         map[int]*os.File
	TempIdentityFiles  []string
	StagedInlineKeys   map[int]string // -1 = target, 0..n-1 = jump hop index (non-secret staged paths)
	CleanupAuth        func()
	CleanupAuthErr     func() error
	TempFilesRemaining func() []string
	Cleanup            func()
}

func (m *MasterManager) Prepare(ctx context.Context, opts Options) (_ Invocation, err error) {
	if err := ctx.Err(); err != nil {
		return Invocation{}, err
	}
	if !filepath.IsAbs(opts.Helper.Executable) || strings.ContainsAny(opts.Helper.Executable, "\x00\r\n") ||
		opts.Helper.Socket == "" || opts.Helper.Token == "" || opts.Trust == nil ||
		opts.Trust.Path() == "" || !validConfigLiteral(opts.Trust.Path()) {
		return Invocation{}, errors.New("invalid OpenSSH helper or known_hosts configuration")
	}
	if len(opts.JumpAliases) != 0 && len(opts.JumpAliases) != len(opts.Target.JumpChain) {
		return Invocation{}, errors.New("OpenSSH jump aliases do not match the route")
	}
	opts.Target = resolveIdentityAgents(opts.Target)
	if opts.Scope == nil || opts.ScopeKey == "" {
		return Invocation{}, sshcore.ErrScopeInvalidated
	}
	key, declarationKey, err := masterKey(opts)
	if err != nil {
		return Invocation{}, err
	}
	// A preceding startup can pin a host while this invocation waits.
	// Select known_hosts files only after taking the startup slot.
	master, release, err := m.acquire(ctx, opts.Scope, key, opts.Target.ServerID, targetTrustEndpoints(opts.Target))
	if err != nil {
		return Invocation{}, err
	}
	defer func() {
		if err != nil {
			release()
		}
	}()
	socket := master.ControlSocket()
	if master.Authenticated() {
		args := append(controlArguments(socket, ""), "-o", "ProxyCommand=/usr/bin/false")
		args, err = commandArguments(args, opts)
		if err != nil {
			return Invocation{}, err
		}
		return Invocation{
			Executable: m.executable, Args: args, Env: opts.Helper.env(opts.Mode),
			ControlSocket: socket, DeclarationKey: declarationKey, Master: master, Reused: true,
			CleanupAuth: func() {}, CleanupAuthErr: func() error { return nil },
			TempFilesRemaining: func() []string { return nil },
			Cleanup:            release,
		}, nil
	}
	// A saved declaration key is a request to borrow a specific
	// transport. Never start a fresh authentication on a miss.
	if opts.DeclarationKey != "" {
		return Invocation{}, sshcore.ErrNotConnected
	}
	stage, err := os.MkdirTemp(m.dir, "stage-")
	if err != nil {
		return Invocation{}, err
	}
	removeStage := func() error {
		if err := os.RemoveAll(stage); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	jumpStderr := make(map[int]*os.File)
	closeJumpStderr := func() {
		for _, pipe := range jumpStderr {
			_ = pipe.Close()
		}
	}
	defer func() {
		if err != nil {
			closeJumpStderr()
			_ = removeStage()
		}
	}()
	args, tempFiles, stagedKeys, err := m.prepareArguments(opts, socket, stage, jumpStderr)
	if err != nil {
		return Invocation{}, err
	}
	if err := opts.Scope.Err(); err != nil {
		return Invocation{}, sshcore.ErrScopeInvalidated
	}
	cleaner := newTempFileCleaner(tempFiles, m.removeFile)
	m.trackCleaner(cleaner)
	cleanupAuthErr := func() error {
		cleanErr := cleaner.CleanWithRetries(defaultRemoveRetries, defaultRemoveDelay)
		if cleanErr == nil {
			m.untrackCleaner(cleaner)
		} else {
			slog.Error("OpenSSH temporary identity file cleanup failed after bounded retries",
				"remaining", len(cleaner.Remaining()),
				"error", conn.SanitizeErrorMessage(cleanErr.Error()))
		}
		return cleanErr
	}
	cleanupAuth := func() { _ = cleanupAuthErr() }
	// Immediately delete temporary identity/certificate files once authentication finishes (success or failure),
	// without waiting for the long-running PTY/SFTP/monitor process to exit (P2-11-interface B.6 / S5).
	// Performs bounded immediate retries and reports persistent non-NotExist errors explicitly.
	master.OnAuthDone(cleanupAuth)
	master.OnAuthDone(closeJumpStderr)
	releaseOnce := sync.OnceFunc(release)
	return Invocation{
		Executable: m.executable, Args: args, Env: opts.Helper.env(opts.Mode),
		ControlSocket: socket, DeclarationKey: declarationKey, Master: master,
		passwordRequired:   strings.EqualFold(strings.TrimSpace(opts.Target.AuthMethod), "password"),
		jumpStderr:         jumpStderr,
		TempIdentityFiles:  append([]string(nil), tempFiles...),
		StagedInlineKeys:   stagedKeys,
		CleanupAuth:        cleanupAuth,
		CleanupAuthErr:     cleanupAuthErr,
		TempFilesRemaining: cleaner.Remaining,
		Cleanup: func() {
			_ = cleanupAuthErr()
			releaseOnce()
			if err := removeStage(); err != nil {
				slog.Error("OpenSSH staging directory cleanup failed", "error", conn.SanitizeErrorMessage(err.Error()))
			}
		},
	}, nil
}

func (m *MasterManager) prepareArguments(opts Options, socket, stage string, jumpStderr map[int]*os.File) ([]string, []string, map[int]string, error) {
	config := "/dev/null"
	needsConfig := opts.Target.SSHConfigAlias != "" || slices.ContainsFunc(opts.JumpAliases, func(s string) bool { return s != "" })
	if needsConfig {
		// SetEnv is first-match-wins (no "none") and ControlMaster sends it to every
		// mux session; reserve POSIX "_" (empty) so user SetEnv is blocked without
		// colliding with PTY COLORTERM. SendEnv accumulates: clear it, allow COLORTERM.
		config = filepath.Join(stage, "config")
		const contents = "SetEnv _=\nInclude ~/.ssh/config /etc/ssh/ssh_config\nHost *\n  SendEnv -*\n  SendEnv COLORTERM\n"
		if err := os.WriteFile(config, []byte(contents), 0o600); err != nil {
			return nil, nil, nil, err
		}
	}
	stagedKeys := make(map[int]string)
	proxy, jumpTempFiles, err := m.jumpProxy(opts, config, stage, stagedKeys, jumpStderr)
	if err != nil {
		return nil, jumpTempFiles, stagedKeys, err
	}
	host, port, scope := conn.TrustName(opts.Target)
	knownHosts, trustAlias, err := endpointTrust(opts.Trust, host, port, scope)
	if err != nil {
		return nil, jumpTempFiles, stagedKeys, err
	}
	targetCreds, err := opts.pullIdentity(-1, opts.Target)
	if err != nil {
		return nil, jumpTempFiles, stagedKeys, err
	}
	defer targetCreds.Clear()
	args, targetTempFiles, err := endpointArguments(opts.Target, targetCreds, config, knownHosts, trustAlias, proxy, stage, "target")
	if targetCreds.PrivateKeyPEM != "" && len(targetTempFiles) > 0 {
		stagedKeys[-1] = targetTempFiles[0]
	}
	tempFiles := append(jumpTempFiles, targetTempFiles...)
	if err != nil {
		return nil, tempFiles, stagedKeys, err
	}
	args = append(args, "-o", "ControlMaster=auto", "-o", "ControlPersist=60",
		"-o", "ControlPath="+configLiteral(strings.ReplaceAll(socket, "%", "%%")))
	if opts.Target.SSHConfigAlias == "" && opts.Mode != PTY {
		args = append(args, "-o", "SendEnv=COLORTERM")
	}
	cmdArgs, err := commandArguments(args, opts)
	return cmdArgs, tempFiles, stagedKeys, err
}

func (h HelperEnv) env(mode Mode) map[string]string {
	pid := h.ServerPID
	if pid == 0 {
		pid = os.Getpid()
	}
	env := map[string]string{
		helperTokenEnv: h.Token, controlSocketEnv: h.Socket, serverPIDEnv: strconv.Itoa(pid),
		"SSH_ASKPASS": h.Executable, "SSH_ASKPASS_REQUIRE": "force", "LC_ALL": "C",
	}
	if mode == PTY {
		env["COLORTERM"] = "truecolor"
	}
	return env
}

func (i Invocation) Environment(term string) []string {
	var env []string
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		switch strings.ToUpper(key) {
		case "SSHMON_CONTROL_TOKEN", "AIRTTY_CONTROL_TOKEN", helperTokenEnv, controlSocketEnv,
			serverPIDEnv, jumpHopEnv, "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SSH_ASKPASS_PROMPT", "LC_ALL",
			"COLORTERM":
			continue
		case "TERM":
			if term != "" {
				continue
			}
		}
		env = append(env, entry)
	}
	for name, val := range i.Env {
		env = append(env, name+"="+val)
	}
	if term != "" {
		env = append(env, "TERM="+term)
	}
	return env
}

func isolatedArguments(config string) []string {
	return []string{"-F", config, "-o", "GSSAPIDelegateCredentials=no"}
}

func endpointArguments(target conn.ConnectionTarget, ep conn.EndpointCredentials, config, knownHosts, trustAlias, proxy, stage, filePrefix string) ([]string, []string, error) {
	host := effectiveHost(target)
	if host == "" || !validProxyHost(host) || strings.ContainsAny(target.Username+target.SSHConfigAlias, "\x00\r\n") {
		return nil, nil, fmt.Errorf("%w: unsafe OpenSSH destination", conn.ErrInvalidTarget)
	}
	if target.SSHConfigAlias == "" {
		config = "/dev/null"
	}
	args := append(isolatedArguments(config), "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
		"-o", "UserKnownHostsFile="+knownHosts,
		"-o", "GlobalKnownHostsFile=/dev/null", "-o", "CheckHostIP=no", "-o", "UpdateHostKeys=no",
		"-o", "FingerprintHash=sha256",
		"-o", "ProxyCommand="+proxy, "-o", "ProxyJump=none", "-o", "ProxyUseFdpass=no",
		"-o", "CanonicalizeHostname=no", "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes",
		"-o", "StdinNull=no",
		"-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
		"-o", "ForkAfterAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
		"-o", "ConnectTimeout="+strconv.Itoa(min(300, max(1, connectionTimeout(target.TimeoutSeconds)))),
		"-e", "none", "-p", strconv.Itoa(effectivePort(target.Port)),
	)
	if target.SSHConfigAlias != "" {
		args = append(args, "-o", "HostName="+strings.ReplaceAll(host, "%", "%%"))
	}
	if target.Username != "" {
		args = append(args, "-l", target.Username)
	}
	if trustAlias != "" {
		args = append(args, "-o", "HostKeyAlias="+configLiteral(trustAlias))
	}
	return identityArguments(args, target, ep, stage, filePrefix)
}

func commandArguments(args []string, opts Options) ([]string, error) {
	destination := sshDestination(opts.Target)
	if opts.Mode != SFTP && opts.Mode != MasterOnly {
		args = append(args, "-o", "SessionType=default")
	}
	switch opts.Mode {
	case PTY:
		args = append(args, "-tt", "-o", "SendEnv=COLORTERM", "--", destination)
		if cmd := sshcore.BuildInteractiveShellCommand(sshcore.RemoteLocalePlan{Lang: opts.Target.PreferredLocale},
			true, opts.Target.PersistentSessionMode, opts.Target.PersistentSessionName); cmd != "" {
			args = append(args, cmd)
		}
		return args, nil
	case Script:
		return append(args, "-T", "--", destination, "LC_ALL=C sh -s"), nil
	case SFTP:
		return append(args, "-T", "-s", "--", destination, "sftp"), nil
	case Command:
		return append(args, "-T", "--", destination, opts.Command), nil
	case MasterOnly:
		return append(args, "-fN", "--", destination), nil
	default:
		return nil, errors.New("invalid OpenSSH invocation mode")
	}
}

func (m *MasterManager) jumpProxy(opts Options, config, stage string, stagedKeys map[int]string, jumpStderr map[int]*os.File) (string, []string, error) {
	proxy := proxyWord(opts.Helper.Executable) + " direct-dial %h %p"
	var tempFiles []string
	for index, hop := range opts.Target.JumpChain {
		target := targetForHop(opts, index, hop)
		host, port, scope := conn.TrustNameForHop(opts.Target, index)
		knownHosts, trustAlias, err := endpointTrust(opts.Trust, host, port, scope)
		if err != nil {
			return "", tempFiles, err
		}
		hopCreds, err := opts.pullIdentity(index, target)
		if err != nil {
			return "", tempFiles, err
		}
		file := fmt.Sprintf("hop-%d", index)
		args, hopTempFiles, err := endpointArguments(target, hopCreds, config, knownHosts, trustAlias, proxy, stage, file)
		if hopCreds.PrivateKeyPEM != "" && len(hopTempFiles) > 0 && stagedKeys != nil {
			stagedKeys[index] = hopTempFiles[0]
		}
		hopCreds.Clear()
		tempFiles = append(tempFiles, hopTempFiles...)
		if err != nil {
			return "", tempFiles, err
		}
		// Nested ProxyCommands inherit stderr. Give each password ssh its
		// own diagnostic stream so another endpoint cannot prove this hop.
		if strings.EqualFold(strings.TrimSpace(target.AuthMethod), "password") {
			pipe, err := openJumpStderr(filepath.Join(stage, file+".stderr"))
			if err != nil {
				return "", tempFiles, err
			}
			jumpStderr[index] = pipe
			args = append(args, "-E", pipe.Name())
		}
		next := opts.Target
		if index+1 < len(opts.Target.JumpChain) {
			next = targetForHop(opts, index+1, opts.Target.JumpChain[index+1])
		}
		forward := net.JoinHostPort(effectiveHost(next), strconv.Itoa(effectivePort(next.Port)))
		args = append(args, "-T", "-o", "ControlMaster=no", "-o", "ControlPath=none", "-W", forward, "--", sshDestination(target))
		path := filepath.Join(stage, file+".sh")
		if err := writeJumpScript(path, m.executable, index, args); err != nil {
			return "", tempFiles, err
		}
		proxy = "/bin/sh " + proxyWord(path)
	}
	return proxy, tempFiles, nil
}

func targetForHop(opts Options, index int, hop conn.ConnectionHop) conn.ConnectionTarget {
	target := conn.ConnectionTarget{
		Host: hop.Host, Port: hop.Port, Username: hop.Username, AuthMethod: hop.AuthMethod,
		PrivateKeyPath: hop.PrivateKeyPath, IdentityFiles: hop.IdentityFiles,
		CertificatePath: hop.CertificatePath, IdentityAgent: hop.IdentityAgent,
		ExternalKeys: hop.ExternalKeys, InlineIdentity: hop.InlineIdentity,
		TimeoutSeconds: opts.Target.TimeoutSeconds,
	}
	if len(opts.JumpAliases) > 0 {
		target.SSHConfigAlias = opts.JumpAliases[index]
	}
	if index == 0 && hop.Host == "" {
		target.PeerNodeID, target.PeerService = opts.Target.PeerNodeID, opts.Target.PeerService
	}
	return target
}

func writeJumpScript(path, executable string, index int, args []string) error {
	var script strings.Builder
	fmt.Fprintf(&script, "trap '' HUP\nexport %s=%d\nexec %s", jumpHopEnv, index, shellWord(executable))
	for _, arg := range args {
		script.WriteByte(' ')
		script.WriteString(shellWord(arg))
	}
	script.WriteByte('\n')
	return os.WriteFile(path, []byte(script.String()), 0o600)
}

func effectiveHost(t conn.ConnectionTarget) string {
	host := t.Host
	if host == "" {
		host, _, _ = conn.TrustName(t)
	}
	return strings.TrimSuffix(strings.TrimPrefix(host, "["), "]")
}

func sshDestination(t conn.ConnectionTarget) string {
	if t.SSHConfigAlias != "" {
		return t.SSHConfigAlias
	}
	return effectiveHost(t)
}

func effectivePort(port int) int {
	if port <= 0 || port > 65535 {
		return 22
	}
	return port
}

func connectionTimeout(seconds int) int {
	if seconds <= 0 {
		return 15
	}
	return seconds
}

func validProxyHost(s string) bool {
	// %h is interpolated into a shell command by OpenSSH. Accept DNS names,
	// literal addresses and IPv6 zone IDs without shell metacharacters.
	for _, c := range s {
		if !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:%", c) {
			return false
		}
	}
	return true
}

func validConfigLiteral(s string) bool {
	return !strings.ContainsAny(s, "\x00\r\n") && !strings.Contains(s, "$"+"{")
}

func configLiteral(s string) string {
	return "\"" + strings.NewReplacer("\\", "\\\\", "\"", "\\\"").Replace(s) + "\""
}

func shellWord(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }
func proxyWord(s string) string { return shellWord(strings.ReplaceAll(s, "%", "%%")) }

func controlExitArguments(path string) []string {
	return append(controlArguments(path, "exit"), "--", "localhost")
}

func controlArguments(path, action string) []string {
	args := append(isolatedArguments("/dev/null"), "-o", "BatchMode=yes", "-S", strings.ReplaceAll(path, "%", "%%"))
	if action != "" {
		return append(args, "-O", action)
	}
	return args
}

func controlEnvironment() []string {
	return []string{"PATH=/usr/bin:/bin", "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never"}
}

func (opts Options) pullIdentity(index int, target conn.ConnectionTarget) (conn.EndpointCredentials, error) {
	if id := target.InlineIdentity; id == nil || !id.HasPrivateKey() && !id.HasCertificate {
		return conn.EndpointCredentials{}, nil
	}
	if opts.Identity == nil {
		return conn.EndpointCredentials{}, conn.ErrInvalidTarget
	}
	return opts.Identity(index)
}
