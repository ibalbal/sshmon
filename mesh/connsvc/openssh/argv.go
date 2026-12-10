// Package openssh launches the hosted SSH fallback and implements its control
// socket helpers.
package openssh

import (
	"context"
	"errors"
	"fmt"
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
	Target      conn.Target
	Helper      HelperEnv
	Mode        Mode
	Command     string
	Trust       *conn.FileTrustStore
	JumpAliases []string
}

type Invocation struct {
	Executable    string
	Args          []string
	Env           map[string]string
	ControlSocket string
	Master        *Master
	Reused        bool
	Cleanup       func()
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
	socket := m.controlPath(opts)
	// A preceding startup can pin a host while this invocation waits.
	// Select known_hosts files only after taking the startup slot.
	master, release, err := m.acquire(ctx, socket, opts.Target.ServerID, targetTrustEndpoints(opts.Target))
	if err != nil {
		return Invocation{}, err
	}
	defer func() {
		if err != nil {
			release()
		}
	}()
	if master.Authenticated() {
		args := append(controlArguments(socket, ""), "-o", "ProxyCommand=/usr/bin/false")
		args, err = commandArguments(args, opts)
		if err != nil {
			return Invocation{}, err
		}
		return Invocation{Executable: m.executable, Args: args, Env: opts.Helper.env(), ControlSocket: socket,
			Master: master, Reused: true, Cleanup: release}, nil
	}
	stage, err := os.MkdirTemp(m.dir, "stage-")
	if err != nil {
		return Invocation{}, err
	}
	cleanup := func() { _ = os.RemoveAll(stage) }
	defer func() {
		if err != nil {
			cleanup()
		}
	}()
	args, err := m.prepareArguments(opts, socket, stage)
	if err != nil {
		return Invocation{}, err
	}
	return Invocation{Executable: m.executable, Args: args, Env: opts.Helper.env(), ControlSocket: socket, Master: master,
		Cleanup: sync.OnceFunc(func() {
			release()
			cleanup()
		}),
	}, nil
}

func (m *MasterManager) prepareArguments(opts Options, socket, stage string) ([]string, error) {
	config := "/dev/null"
	needsConfig := opts.Target.SSHConfigAlias != "" || slices.ContainsFunc(opts.JumpAliases, func(s string) bool { return s != "" })
	if needsConfig {
		// Include the original alias settings (GSSAPI, FIDO, PKCS#11, etc.)
		// but do not let a SendEnv glob send helper credentials to the SSH server.
		config = filepath.Join(stage, "config")
		contents := "Include ~/.ssh/config /etc/ssh/ssh_config\nHost *\n  SendEnv -*\n  SendEnv COLORTERM\n"
		if err := os.WriteFile(config, []byte(contents), 0o600); err != nil {
			return nil, err
		}
	}
	proxy, err := m.jumpProxy(opts, config, stage)
	if err != nil {
		return nil, err
	}
	host, port, scope := conn.TrustName(opts.Target)
	knownHosts, trustAlias, err := endpointTrust(opts.Trust, host, port, scope)
	if err != nil {
		return nil, err
	}
	args, err := endpointArguments(opts.Target, config, knownHosts, trustAlias, proxy, stage, "target")
	if err != nil {
		return nil, err
	}
	args = append(args, "-o", "ControlMaster=auto", "-o", "ControlPersist=600",
		"-o", "ControlPath="+configLiteral(strings.ReplaceAll(socket, "%", "%%")))
	return commandArguments(args, opts)
}

func (h HelperEnv) env() map[string]string {
	pid := h.ServerPID
	if pid == 0 {
		pid = os.Getpid()
	}
	return map[string]string{
		helperTokenEnv:        h.Token,
		controlSocketEnv:      h.Socket,
		serverPIDEnv:          strconv.Itoa(pid),
		"SSH_ASKPASS":         h.Executable,
		"SSH_ASKPASS_REQUIRE": "force",
		"LC_ALL":              "C",
	}
}

func (i Invocation) Environment(term string) []string {
	var env []string
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		switch strings.ToUpper(key) {
		case "SSHMON_CONTROL_TOKEN", "AIRTTY_CONTROL_TOKEN", helperTokenEnv, controlSocketEnv,
			serverPIDEnv, jumpHopEnv, "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SSH_ASKPASS_PROMPT", "LC_ALL":
			continue
		case "TERM", "COLORTERM":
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
		env = append(env, "TERM="+term, "COLORTERM=truecolor")
	}
	return env
}

func endpointArguments(target conn.Target, config, knownHosts, trustAlias, proxy, stage, filePrefix string) ([]string, error) {
	host := effectiveHost(target)
	if host == "" || !validProxyHost(host) || strings.ContainsAny(target.Username+target.SSHConfigAlias, "\x00\r\n") {
		return nil, fmt.Errorf("%w: unsafe OpenSSH destination", conn.ErrInvalidTarget)
	}
	if target.SSHConfigAlias == "" {
		config = "/dev/null"
	}
	args := []string{"-F", config, "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
		"-o", "UserKnownHostsFile=" + knownHosts,
		"-o", "GlobalKnownHostsFile=/dev/null", "-o", "CheckHostIP=no", "-o", "UpdateHostKeys=no",
		"-o", "FingerprintHash=sha256",
		"-o", "ProxyCommand=" + proxy, "-o", "ProxyJump=none", "-o", "ProxyUseFdpass=no",
		"-o", "CanonicalizeHostname=no", "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes",
		"-o", "StdinNull=no",
		"-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
		"-o", "ForkAfterAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
		"-o", "ConnectTimeout=" + strconv.Itoa(min(300, max(1, connectionTimeout(target.TimeoutSeconds)))),
		"-e", "none", "-p", strconv.Itoa(effectivePort(target.Port)),
	}
	if target.SSHConfigAlias != "" {
		args = append(args, "-o", "HostName="+strings.ReplaceAll(host, "%", "%%"))
	}
	if target.Username != "" {
		args = append(args, "-l", target.Username)
	}
	if trustAlias != "" {
		args = append(args, "-o", "HostKeyAlias="+configLiteral(trustAlias))
	}
	return identityArguments(args, target, stage, filePrefix)
}

func commandArguments(args []string, opts Options) ([]string, error) {
	destination := sshDestination(opts.Target)
	if opts.Mode != SFTP && opts.Mode != MasterOnly {
		args = append(args, "-o", "SessionType=default")
	}
	switch opts.Mode {
	case PTY:
		args = append(args, "-tt", "-o", "SetEnv=COLORTERM=truecolor", "--", destination)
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

func (m *MasterManager) jumpProxy(opts Options, config, stage string) (string, error) {
	proxy := proxyWord(opts.Helper.Executable) + " direct-dial %h %p"
	for index, hop := range opts.Target.JumpChain {
		target := targetForHop(opts, index, hop)
		host, port, scope := conn.TrustNameForHop(opts.Target, index)
		knownHosts, trustAlias, err := endpointTrust(opts.Trust, host, port, scope)
		if err != nil {
			return "", err
		}
		file := fmt.Sprintf("hop-%d", index)
		args, err := endpointArguments(target, config, knownHosts, trustAlias, proxy, stage, file)
		if err != nil {
			return "", err
		}
		next := opts.Target
		if index+1 < len(opts.Target.JumpChain) {
			next = targetForHop(opts, index+1, opts.Target.JumpChain[index+1])
		}
		forward := net.JoinHostPort(effectiveHost(next), strconv.Itoa(effectivePort(next.Port)))
		args = append(args, "-T", "-o", "ControlMaster=no", "-o", "ControlPath=none", "-W", forward, "--", sshDestination(target))
		path := filepath.Join(stage, file+".sh")
		if err := writeJumpScript(path, m.executable, index, args); err != nil {
			return "", err
		}
		proxy = "/bin/sh " + proxyWord(path)
	}
	return proxy, nil
}

func targetForHop(opts Options, index int, hop sshcore.JumpConfig) conn.Target {
	target := conn.Target{
		Host: hop.Host, Port: hop.Port, Username: hop.Username, AuthMethod: hop.AuthMethod,
		PrivateKeyPEM: hop.PrivateKeyPEM, PrivateKeyPath: hop.PrivateKeyPath, IdentityFiles: hop.IdentityFiles,
		CertificatePEM: hop.CertificatePEM, CertificatePath: hop.CertificatePath, IdentityAgent: hop.IdentityAgent,
		ExternalKeys: hop.ExternalKeys, TimeoutSeconds: opts.Target.TimeoutSeconds,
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

func effectiveHost(t conn.Target) string {
	host := t.Host
	if host == "" {
		host, _, _ = conn.TrustName(t)
	}
	return strings.TrimSuffix(strings.TrimPrefix(host, "["), "]")
}

func sshDestination(t conn.Target) string {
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
	args := []string{"-F", "/dev/null", "-o", "BatchMode=yes", "-S", strings.ReplaceAll(path, "%", "%%")}
	if action != "" {
		return append(args, "-O", action)
	}
	return args
}

func controlEnvironment() []string {
	return []string{"PATH=/usr/bin:/bin", "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never"}
}
