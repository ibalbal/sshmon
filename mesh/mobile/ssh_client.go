package mobile

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

type TransportMode string

const (
	TransportDirect     TransportMode = "direct"
	TransportJump       TransportMode = "jump"
	TransportMeshSubnet TransportMode = "mesh_subnet"
	TransportMeshPeer   TransportMode = "mesh_peer"
)

var (
	ErrInvalidConfig      = errors.New("SSH 连接参数无效")
	ErrAuthFailed         = errors.New("SSH 认证失败，请检查用户名、密码或私钥")
	ErrPassphraseRequired = errors.New("SSH 私钥受口令保护，请输入私钥口令")
)

type SSHAuthConfig struct {
	Method        string `json:"method"` // "automatic", "password", "privateKey"
	Username      string `json:"username"`
	Password      string `json:"password,omitempty"`
	PrivateKeyPEM string `json:"privateKeyPem,omitempty"`
	Passphrase    string `json:"passphrase,omitempty"`
}

type SSHJumpEndpoint struct {
	ID   string        `json:"id"`
	Host string        `json:"host"`
	Port int           `json:"port"`
	Auth SSHAuthConfig `json:"auth"`
}

type SSHConnectConfig struct {
	Identifier     string           `json:"identifier"`
	Host           string           `json:"host"`
	Port           int              `json:"port"`
	TimeoutSeconds int              `json:"timeoutSeconds"`
	Transport      TransportMode    `json:"transport"`
	Auth           SSHAuthConfig    `json:"auth"`
	Jump           *SSHJumpEndpoint `json:"jump,omitempty"`
	PeerNodeID     string           `json:"peerNodeId,omitempty"`
}

// SubnetDialerFunc opens a fail-closed TCP stream through a Mesh connector node (SUBNET_TCP).
type SubnetDialerFunc func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error)

// tcpDialHook allows unit tests to route outbound TCP dials over in-memory net.Pipe() inside restricted sandboxes.
var tcpDialHook func(ctx context.Context, addr string, timeout time.Duration) (net.Conn, error)

func dialTCP(ctx context.Context, addr string, timeout time.Duration) (net.Conn, error) {
	if tcpDialHook != nil {
		return tcpDialHook(ctx, addr, timeout)
	}
	dialer := net.Dialer{Timeout: timeout}
	return dialer.DialContext(ctx, "tcp", addr)
}

type SSHClientSession struct {
	client     *ssh.Client
	rawConn    net.Conn
	jumpClient *ssh.Client
	jumpConn   net.Conn

	closeOnce sync.Once
	stopKeep  chan struct{}
}

func buildAuthMethods(auth SSHAuthConfig) ([]ssh.AuthMethod, error) {
	method := strings.TrimSpace(auth.Method)
	if method == "" {
		method = "automatic"
	}

	var out []ssh.AuthMethod
	parseKey := func() (ssh.Signer, error) {
		pemBytes := []byte(strings.TrimSpace(auth.PrivateKeyPEM))
		if len(pemBytes) == 0 {
			return nil, errors.New("missing private key PEM")
		}
		if auth.Passphrase != "" {
			signer, err := ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(auth.Passphrase))
			if err != nil {
				// Fall back to unencrypted parse if key wasn't actually encrypted
				if plain, perr := ssh.ParsePrivateKey(pemBytes); perr == nil {
					return plain, nil
				}
				return nil, fmt.Errorf("解析私钥或口令失败: %w", err)
			}
			return signer, nil
		}
		signer, err := ssh.ParsePrivateKey(pemBytes)
		if err != nil {
			var pmErr *ssh.PassphraseMissingError
			if errors.As(err, &pmErr) {
				return nil, ErrPassphraseRequired
			}
			return nil, fmt.Errorf("解析私钥失败: %w", err)
		}
		return signer, nil
	}

	addPasswordMethods := func(pw string) {
		out = append(out, ssh.Password(pw))
		out = append(out, ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
			if len(questions) == 0 {
				return nil, nil
			}
			answers := make([]string, len(questions))
			for i := range questions {
				answers[i] = pw
			}
			return answers, nil
		}))
	}

	switch method {
	case "privateKey":
		signer, err := parseKey()
		if err != nil {
			return nil, err
		}
		out = append(out, ssh.PublicKeys(signer))

	case "password":
		if auth.Password == "" {
			return nil, fmt.Errorf("%w: 缺少 SSH 登录密码", ErrAuthFailed)
		}
		addPasswordMethods(auth.Password)

	default: // "automatic"
		if strings.TrimSpace(auth.PrivateKeyPEM) != "" {
			signer, err := parseKey()
			if err != nil {
				return nil, err
			}
			out = append(out, ssh.PublicKeys(signer))
		}
		if auth.Password != "" {
			addPasswordMethods(auth.Password)
		}
	}

	if len(out) == 0 {
		return nil, fmt.Errorf("%w: 未提供密码或私钥", ErrAuthFailed)
	}
	return out, nil
}

func normalizePort(port int) int {
	if port <= 0 || port > 65535 {
		return 22
	}
	return port
}

func normalizeTimeout(sec int) time.Duration {
	if sec < 5 {
		return 15 * time.Second
	}
	if sec > 300 {
		return 300 * time.Second
	}
	return time.Duration(sec) * time.Second
}

func handshakeSSH(ctx context.Context, rawConn net.Conn, addr string, username string, authMethods []ssh.AuthMethod, hkCallback ssh.HostKeyCallback, timeout time.Duration) (*ssh.Client, error) {
	sshCfg := &ssh.ClientConfig{
		User:            strings.TrimSpace(username),
		Auth:            authMethods,
		HostKeyCallback: hkCallback,
		Timeout:         timeout,
	}

	type result struct {
		client *ssh.Client
		err    error
	}
	ch := make(chan result, 1)
	if dl, ok := ctx.Deadline(); ok {
		_ = rawConn.SetDeadline(dl)
	} else {
		_ = rawConn.SetDeadline(time.Now().Add(timeout))
	}

	go func() {
		cc, chans, reqs, err := ssh.NewClientConn(rawConn, addr, sshCfg)
		if err != nil {
			ch <- result{err: err}
			return
		}
		_ = rawConn.SetDeadline(time.Time{})
		ch <- result{client: ssh.NewClient(cc, chans, reqs)}
	}()

	select {
	case <-ctx.Done():
		_ = rawConn.Close()
		return nil, ctx.Err()
	case res := <-ch:
		if res.err != nil {
			_ = rawConn.Close()
			if errors.Is(res.err, ErrHostTrustFailed) || errors.Is(res.err, ErrHostKeyChanged) {
				return nil, res.err
			}
			if strings.Contains(res.err.Error(), "unable to authenticate") {
				return nil, fmt.Errorf("%w: %v", ErrAuthFailed, res.err)
			}
			return nil, res.err
		}
		return res.client, nil
	}
}

// ConnectSSH establishes an authenticated SSH connection via Direct TCP, Jump Host, or Mesh SUBNET_TCP.
func ConnectSSH(
	ctx context.Context,
	cfg SSHConnectConfig,
	trustStore *HostKeyTrustStore,
	prompt HostKeyPromptFunc,
	subnetDialer SubnetDialerFunc,
) (*SSHClientSession, error) {
	host := strings.TrimSpace(cfg.Host)
	user := strings.TrimSpace(cfg.Auth.Username)
	if host == "" || strings.HasPrefix(host, "-") {
		return nil, fmt.Errorf("%w: 服务器地址无效", ErrInvalidConfig)
	}
	if user == "" || strings.HasPrefix(user, "-") {
		return nil, fmt.Errorf("%w: SSH 用户名不能为空", ErrInvalidConfig)
	}

	port := normalizePort(cfg.Port)
	timeout := normalizeTimeout(cfg.TimeoutSeconds)
	targetAddr := net.JoinHostPort(host, fmt.Sprintf("%d", port))

	targetAuth, err := buildAuthMethods(cfg.Auth)
	if err != nil {
		return nil, err
	}

	if trustStore == nil {
		trustStore, _ = NewHostKeyTrustStore("")
	}

	transport := cfg.Transport
	if transport == "" {
		if cfg.Jump != nil {
			transport = TransportJump
		} else if strings.TrimSpace(cfg.PeerNodeID) != "" {
			transport = TransportMeshSubnet
		} else {
			transport = TransportDirect
		}
	}

	dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
	defer cancelDial()

	var (
		rawConn    net.Conn
		jumpConn   net.Conn
		jumpClient *ssh.Client
		scopeKey   string
	)

	switch transport {
	case TransportDirect:
		rawConn, err = dialTCP(dialCtx, targetAddr, timeout)
		if err != nil {
			return nil, fmt.Errorf("连接 %s 失败: %w", targetAddr, err)
		}
		scopeKey = MakeScopeKey(TransportDirect, "", host, port)

	case TransportJump:
		if cfg.Jump == nil {
			return nil, fmt.Errorf("%w: 未提供跳板机配置", ErrInvalidConfig)
		}
		jHost := strings.TrimSpace(cfg.Jump.Host)
		jUser := strings.TrimSpace(cfg.Jump.Auth.Username)
		if jHost == "" || jUser == "" {
			return nil, fmt.Errorf("%w: 跳板机地址与用户名不能为空", ErrInvalidConfig)
		}
		jPort := normalizePort(cfg.Jump.Port)
		jAddr := net.JoinHostPort(jHost, fmt.Sprintf("%d", jPort))
		jAuth, jerr := buildAuthMethods(cfg.Jump.Auth)
		if jerr != nil {
			return nil, fmt.Errorf("跳板认证配置错误: %w", jerr)
		}

		jumpConn, err = dialTCP(dialCtx, jAddr, timeout)
		if err != nil {
			return nil, fmt.Errorf("连接跳板机 %s 失败: %w", jAddr, err)
		}
		jScope := MakeScopeKey(TransportDirect, "", jHost, jPort)
		jCallback := trustStore.Callback(jScope, jAddr, true, prompt)
		jumpClient, err = handshakeSSH(dialCtx, jumpConn, jAddr, jUser, jAuth, jCallback, timeout)
		if err != nil {
			return nil, fmt.Errorf("跳板机 SSH 握手失败: %w", err)
		}

		// Fail-closed tunnel through jumpClient (never falls back to local network!)
		rawConn, err = jumpClient.DialContext(dialCtx, "tcp", targetAddr)
		if err != nil {
			_ = jumpClient.Close()
			return nil, fmt.Errorf("经跳板机转发至 %s 失败: %w", targetAddr, err)
		}
		jumpID := strings.TrimSpace(cfg.Jump.ID)
		if jumpID == "" {
			jumpID = jAddr
		}
		scopeKey = MakeScopeKey(TransportJump, jumpID, host, port)

	case TransportMeshSubnet:
		peerID := strings.TrimSpace(cfg.PeerNodeID)
		if peerID == "" {
			return nil, fmt.Errorf("%w: 缺少组网出口节点 ID", ErrInvalidConfig)
		}
		if subnetDialer == nil {
			return nil, errors.New("组网引擎未就绪，无法建立 SUBNET_TCP 隧道")
		}
		// Fail-closed tunnel through Mesh connector peer
		rawConn, err = subnetDialer(dialCtx, peerID, targetAddr)
		if err != nil {
			return nil, fmt.Errorf("经组网节点 %s 连接内网 %s 失败: %w", peerID, targetAddr, err)
		}
		scopeKey = MakeScopeKey(TransportMeshSubnet, peerID, host, port)

	default:
		return nil, fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, transport)
	}

	targetCallback := trustStore.Callback(scopeKey, targetAddr, false, prompt)
	// Note: when prompt blocks waiting for user host-key confirmation, avoid timing out the outer handshake prematurely.
	hsCtx, cancelHS := context.WithTimeout(ctx, 3*time.Minute)
	defer cancelHS()
	client, err := handshakeSSH(hsCtx, rawConn, targetAddr, user, targetAuth, targetCallback, timeout)
	if err != nil {
		if jumpClient != nil {
			_ = jumpClient.Close()
		}
		return nil, err
	}

	sess := &SSHClientSession{
		client:     client,
		rawConn:    rawConn,
		jumpClient: jumpClient,
		jumpConn:   jumpConn,
		stopKeep:   make(chan struct{}),
	}
	go sess.keepaliveLoop()
	return sess, nil
}

func (s *SSHClientSession) keepaliveLoop() {
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	missed := 0
	for {
		select {
		case <-s.stopKeep:
			return
		case <-ticker.C:
			done := make(chan error, 1)
			go func() {
				_, _, err := s.client.SendRequest("keepalive@openssh.com", true, nil)
				done <- err
			}()
			select {
			case err := <-done:
				if err != nil {
					_ = s.Close()
					return
				}
				missed = 0
			case <-time.After(8 * time.Second):
				missed++
				if missed >= 2 {
					_ = s.Close()
					return
				}
			case <-s.stopKeep:
				return
			}
		}
	}
}

func (s *SSHClientSession) Close() error {
	var firstErr error
	s.closeOnce.Do(func() {
		close(s.stopKeep)
		if s.client != nil {
			if err := s.client.Close(); err != nil {
				firstErr = err
			}
		}
		if s.rawConn != nil {
			_ = s.rawConn.Close()
		}
		if s.jumpClient != nil {
			_ = s.jumpClient.Close()
		}
		if s.jumpConn != nil {
			_ = s.jumpConn.Close()
		}
	})
	return firstErr
}

// RunCommand executes a shell script via `LC_ALL=C sh -s` with script piped over stdin.
func (s *SSHClientSession) RunCommand(ctx context.Context, script string) (string, string, int, error) {
	sess, err := s.client.NewSession()
	if err != nil {
		return "", "", -1, err
	}
	defer sess.Close()

	var stdout, stderr bytes.Buffer
	sess.Stdin = strings.NewReader(script)
	sess.Stdout = &stdout
	sess.Stderr = &stderr

	done := make(chan error, 1)
	go func() {
		done <- sess.Run("LC_ALL=C sh -s")
	}()

	select {
	case <-ctx.Done():
		_ = sess.Close()
		return stdout.String(), stderr.String(), -1, ctx.Err()
	case err := <-done:
		exitCode := 0
		if err != nil {
			var ee *ssh.ExitError
			if errors.As(err, &ee) {
				exitCode = ee.ExitStatus()
			} else {
				exitCode = 1
			}
		}
		return stdout.String(), stderr.String(), exitCode, err
	}
}

// StreamCollector runs basicScript (and optional slowScript on a second multiplexed SSH channel)
// and emits every SM2 line via onLine until ctx is cancelled or the primary stream ends.
func (s *SSHClientSession) StreamCollector(ctx context.Context, basicScript, slowScript string, onLine func(line string)) error {
	if strings.TrimSpace(basicScript) == "" {
		return errors.New("basic collector script is empty")
	}
	var emitMu sync.Mutex
	emit := func(line string) {
		if onLine == nil {
			return
		}
		emitMu.Lock()
		onLine(line)
		emitMu.Unlock()
	}

	runChannel := func(chCtx context.Context, script string) error {
		sess, err := s.client.NewSession()
		if err != nil {
			return err
		}
		defer sess.Close()

		stdout, err := sess.StdoutPipe()
		if err != nil {
			return err
		}
		stdin, err := sess.StdinPipe()
		if err != nil {
			return err
		}
		if err := sess.Start("LC_ALL=C sh -s"); err != nil {
			return err
		}
		go func() {
			_, _ = io.WriteString(stdin, script)
			_ = stdin.Close()
		}()

		watchDone := make(chan struct{})
		defer close(watchDone)
		go func() {
			select {
			case <-chCtx.Done():
				_ = sess.Close()
			case <-watchDone:
			}
		}()

		if err := readBoundedLines(stdout, 2*1024*1024, func(line string) {
			if strings.HasPrefix(line, "SM2\t") {
				emit(line)
			}
		}); err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		return sess.Wait()
	}

	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()

	if strings.TrimSpace(slowScript) != "" {
		go func() {
			_ = runChannel(runCtx, slowScript)
		}()
	}

	return runChannel(runCtx, basicScript)
}

func readBoundedLines(r io.Reader, maxLineBytes int, onLine func(string)) error {
	br := bufio.NewReaderSize(r, 32*1024)
	var buf []byte
	for {
		frag, err := br.ReadSlice('\n')
		buf = append(buf, frag...)
		if len(buf) > maxLineBytes {
			return errors.New("collector frame exceeded maximum line size")
		}
		if err == nil {
			line := strings.TrimRight(string(buf), "\r\n")
			buf = buf[:0]
			if line != "" {
				onLine(line)
			}
			continue
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if len(buf) > 0 {
			line := strings.TrimRight(string(buf), "\r\n")
			if line != "" {
				onLine(line)
			}
		}
		return err
	}
}

// OpenPTY starts an interactive login shell with xterm-256color PTY and live WindowChange support.
func (s *SSHClientSession) OpenPTY(ctx context.Context, cols, rows int, term string) (*TerminalSession, error) {
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}
	term = sanitizeTermName(term)

	sess, err := s.client.NewSession()
	if err != nil {
		return nil, fmt.Errorf("创建 SSH 终端会话失败: %w", err)
	}

	modes := ssh.TerminalModes{
		ssh.ECHO:          1,
		ssh.TTY_OP_ISPEED: 115200,
		ssh.TTY_OP_OSPEED: 115200,
	}
	if err := sess.RequestPty(term, rows, cols, modes); err != nil {
		_ = sess.Close()
		return nil, fmt.Errorf("请求远端 PTY 失败: %w", err)
	}

	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		return nil, err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		return nil, err
	}
	stderr, err := sess.StderrPipe()
	if err != nil {
		_ = sess.Close()
		return nil, err
	}

	if err := sess.Shell(); err != nil {
		_ = sess.Close()
		return nil, fmt.Errorf("启动远端 Shell 失败: %w", err)
	}

	var writeMu sync.Mutex
	var resizeMu sync.Mutex

	ts := NewTerminalSession(
		func(p []byte) (int, error) {
			writeMu.Lock()
			defer writeMu.Unlock()
			return stdin.Write(p)
		},
		func(c, r int) error {
			resizeMu.Lock()
			defer resizeMu.Unlock()
			return sess.WindowChange(r, c)
		},
		func() error {
			_ = stdin.Close()
			return sess.Close()
		},
	)

	var readerWG sync.WaitGroup
	pipeOut := func(rd io.Reader) {
		defer readerWG.Done()
		buf := make([]byte, 16*1024)
		for {
			n, rerr := rd.Read(buf)
			if n > 0 {
				if perr := ts.PushOutput(buf[:n]); perr != nil {
					return
				}
			}
			if rerr != nil {
				return
			}
		}
	}
	readerWG.Add(2)
	go pipeOut(stdout)
	go pipeOut(stderr)

	go func() {
		select {
		case <-ctx.Done():
			_ = ts.Close()
		case <-s.stopKeep:
			_ = ts.Close()
		}
	}()

	go func() {
		readerWG.Wait()
		werr := sess.Wait()
		exitCode := 0
		if werr != nil {
			var ee *ssh.ExitError
			if errors.As(werr, &ee) {
				exitCode = ee.ExitStatus()
				werr = nil
			} else {
				exitCode = 1
			}
		}
		ts.Finish(exitCode, werr)
	}()

	return ts, nil
}

func sanitizeTermName(t string) string {
	t = strings.TrimSpace(t)
	if t == "" || len(t) > 64 {
		return "xterm-256color"
	}
	for i := 0; i < len(t); i++ {
		ch := t[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.') {
			return "xterm-256color"
		}
	}
	return t
}
