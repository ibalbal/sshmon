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
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type TransportMode string

const (
	TransportDirect      TransportMode = "direct"
	TransportJump        TransportMode = "jump"
	TransportMeshSubnet  TransportMode = "mesh_subnet"
	TransportMeshPeer    TransportMode = "mesh_peer"
	TransportMeshHostSSH TransportMode = "mesh_host_ssh"
)

var (
	ErrInvalidConfig      = errors.New("SSH 连接参数无效")
	ErrAuthFailed         = errors.New("SSH 认证失败，请检查用户名、密码或私钥")
	ErrPassphraseRequired = errors.New("SSH 私钥受口令保护，请输入私钥口令")
)

type SSHAuthConfig struct {
	Method         string                    `json:"method"` // "automatic", "password", "privateKey", "agent"
	Username       string                    `json:"username"`
	Password       string                    `json:"password,omitempty"`
	PrivateKeyPEM  string                    `json:"privateKeyPem,omitempty"`
	Passphrase     string                    `json:"passphrase,omitempty"`
	CertificatePEM string                    `json:"certificatePem,omitempty"`
	IdentityAgent  string                    `json:"identityAgent,omitempty"`
	ExternalKeys   []sshcore.ExternalKeySpec `json:"externalKeys,omitempty"`
}

type SSHJumpEndpoint struct {
	ID   string        `json:"id"`
	Host string        `json:"host"`
	Port int           `json:"port"`
	Auth SSHAuthConfig `json:"auth"`
}

type SSHConnectConfig struct {
	Identifier            string            `json:"identifier"`
	Host                  string            `json:"host"`
	Port                  int               `json:"port"`
	TimeoutSeconds        int               `json:"timeoutSeconds"`
	Transport             TransportMode     `json:"transport"`
	Auth                  SSHAuthConfig     `json:"auth"`
	Jump                  *SSHJumpEndpoint  `json:"jump,omitempty"`
	JumpChain             []SSHJumpEndpoint `json:"jumpChain,omitempty"`
	PeerNodeID            string            `json:"peerNodeId,omitempty"`
	MeshControlSocket     string            `json:"meshControlSocket,omitempty"`
	PoolLane              string            `json:"poolLane,omitempty"`
	PreferredLocale       string            `json:"preferredLocale,omitempty"`
	PersistentSessionMode string            `json:"persistentSessionMode,omitempty"`
	PersistentSessionName string            `json:"persistentSessionName,omitempty"`
	PromptSessionID       string            `json:"promptSessionId,omitempty"`
}

// SubnetDialerFunc opens a fail-closed TCP stream through a Mesh connector node (SUBNET_TCP).
type SubnetDialerFunc func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error)

// HostSSHDialerFunc opens a fail-closed HOST_SSH stream directly to a Mesh peer's local loopback SSHD.
type HostSSHDialerFunc func(ctx context.Context, peerNodeID string) (net.Conn, error)

// tcpDialHook allows unit tests to route outbound TCP dials over in-memory net.Pipe() inside restricted sandboxes.
var tcpDialHook func(ctx context.Context, addr string, timeout time.Duration) (net.Conn, error)

func dialTCP(ctx context.Context, addr string, timeout time.Duration) (net.Conn, error) {
	return dialTCPForLane(ctx, addr, timeout, sshcore.PoolLaneInteractive)
}

func dialTCPForLane(ctx context.Context, addr string, timeout time.Duration, poolLane string) (net.Conn, error) {
	if tcpDialHook != nil {
		return tcpDialHook(ctx, addr, timeout)
	}
	dialer := net.Dialer{
		Timeout:   timeout,
		KeepAlive: 15 * time.Second,
	}
	interactive := sshcore.NormalizePoolLane(poolLane) == sshcore.PoolLaneInteractive
	if interactive {
		dialer.Control = sshcore.InteractiveTCPSocketControl
	}
	conn, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return nil, err
	}
	if interactive {
		sshcore.ApplyInteractiveTCPSocketOptions(conn)
	}
	return conn, nil
}

type SSHClientSession struct {
	pooled    *sshcore.PooledClient
	ownedPool *sshcore.Pool
	client    *ssh.Client

	closeOnce sync.Once
	closedCh  chan struct{}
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

func resolveTransportMode(cfg SSHConnectConfig) TransportMode {
	if cfg.Transport != "" {
		return cfg.Transport
	}
	if strings.TrimSpace(cfg.PeerNodeID) != "" {
		return TransportMeshSubnet
	}
	if len(cfg.JumpChain) > 0 || cfg.Jump != nil {
		return TransportJump
	}
	return TransportDirect
}

func convertJumpEndpoint(ep SSHJumpEndpoint) (sshcore.JumpConfig, error) {
	jHost := strings.TrimSpace(ep.Host)
	jUser := strings.TrimSpace(ep.Auth.Username)
	if jHost == "" || jUser == "" {
		return sshcore.JumpConfig{}, fmt.Errorf("%w: 跳板机地址与用户名不能为空", ErrInvalidConfig)
	}
	return sshcore.JumpConfig{
		ID:             strings.TrimSpace(ep.ID),
		Host:           jHost,
		Port:           normalizePort(ep.Port),
		Username:       jUser,
		AuthMethod:     strings.TrimSpace(ep.Auth.Method),
		Password:       ep.Auth.Password,
		PrivateKeyPEM:  ep.Auth.PrivateKeyPEM,
		Passphrase:     ep.Auth.Passphrase,
		CertificatePEM: ep.Auth.CertificatePEM,
		IdentityAgent:  ep.Auth.IdentityAgent,
		ExternalKeys:   ep.Auth.ExternalKeys,
	}, nil
}

func toSSHCoreRequest(cfg SSHConnectConfig) (sshcore.ConnectionRequest, TransportMode, error) {
	transport := resolveTransportMode(cfg)
	host := strings.TrimSpace(cfg.Host)
	user := strings.TrimSpace(cfg.Auth.Username)
	hasJump := len(cfg.JumpChain) > 0 || cfg.Jump != nil
	if transport == TransportMeshHostSSH && !hasJump {
		peerID := strings.TrimSpace(cfg.PeerNodeID)
		if peerID == "" {
			return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 缺少目标组网节点 ID", ErrInvalidConfig)
		}
		if host != "" && strings.HasPrefix(host, "-") {
			return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 服务器地址无效", ErrInvalidConfig)
		}
		if host == "" {
			host = sshcore.HostSSHScopeKey(peerID)
		}
	} else if host == "" || strings.HasPrefix(host, "-") {
		return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 服务器地址无效", ErrInvalidConfig)
	}
	if user == "" || strings.HasPrefix(user, "-") {
		return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: SSH 用户名不能为空", ErrInvalidConfig)
	}

	req := sshcore.ConnectionRequest{
		ServerID:              strings.TrimSpace(cfg.Identifier),
		Host:                  host,
		Port:                  normalizePort(cfg.Port),
		Username:              user,
		AuthMethod:            strings.TrimSpace(cfg.Auth.Method),
		Password:              cfg.Auth.Password,
		PrivateKeyPEM:         cfg.Auth.PrivateKeyPEM,
		Passphrase:            cfg.Auth.Passphrase,
		CertificatePEM:        cfg.Auth.CertificatePEM,
		IdentityAgent:         cfg.Auth.IdentityAgent,
		ExternalKeys:          cfg.Auth.ExternalKeys,
		TimeoutSeconds:        cfg.TimeoutSeconds,
		MeshControlSocket:     strings.TrimSpace(cfg.MeshControlSocket),
		PoolLane:              strings.TrimSpace(cfg.PoolLane),
		PreferredLocale:       strings.TrimSpace(cfg.PreferredLocale),
		PersistentSessionMode: strings.TrimSpace(cfg.PersistentSessionMode),
		PersistentSessionName: strings.TrimSpace(cfg.PersistentSessionName),
	}

	if len(cfg.JumpChain) > 0 {
		chain := make([]sshcore.JumpConfig, 0, len(cfg.JumpChain))
		for _, ep := range cfg.JumpChain {
			converted, err := convertJumpEndpoint(ep)
			if err != nil {
				return sshcore.ConnectionRequest{}, "", err
			}
			chain = append(chain, converted)
		}
		req.JumpChain = chain
		last := chain[len(chain)-1]
		req.Jump = &last
	} else if cfg.Jump != nil {
		converted, err := convertJumpEndpoint(*cfg.Jump)
		if err != nil {
			return sshcore.ConnectionRequest{}, "", err
		}
		req.Jump = &converted
		req.JumpChain = []sshcore.JumpConfig{converted}
	}

	switch transport {
	case TransportDirect:
		if peerID := strings.TrimSpace(cfg.PeerNodeID); peerID != "" {
			req.PeerNodeID = peerID
			req.PeerRoute = sshcore.PeerRouteSubnetTCP
		}
	case TransportJump:
		if len(req.JumpChain) == 0 && req.Jump == nil {
			return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 未提供跳板机配置", ErrInvalidConfig)
		}
		if peerID := strings.TrimSpace(cfg.PeerNodeID); peerID != "" {
			req.PeerNodeID = peerID
			req.PeerRoute = sshcore.PeerRouteSubnetTCP
		}
	case TransportMeshSubnet:
		peerID := strings.TrimSpace(cfg.PeerNodeID)
		if peerID == "" {
			return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 缺少组网出口节点 ID", ErrInvalidConfig)
		}
		req.PeerNodeID = peerID
		req.PeerRoute = sshcore.PeerRouteSubnetTCP
	case TransportMeshHostSSH:
		peerID := strings.TrimSpace(cfg.PeerNodeID)
		if peerID == "" {
			return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 缺少目标组网节点 ID", ErrInvalidConfig)
		}
		req.PeerNodeID = peerID
		req.PeerRoute = sshcore.PeerRouteHostSSH
	default:
		return sshcore.ConnectionRequest{}, "", fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, transport)
	}

	if _, err := sshcore.EffectiveJumpChain(req); err != nil {
		return sshcore.ConnectionRequest{}, "", mapSSHCoreError(err)
	}
	return req, transport, nil
}

func mapSSHCoreError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, ErrHostTrustFailed) || errors.Is(err, ErrHostKeyChanged) ||
		errors.Is(err, ErrInvalidConfig) || errors.Is(err, ErrPassphraseRequired) || errors.Is(err, ErrAuthFailed) {
		return err
	}
	if errors.Is(err, sshcore.ErrPassphraseRequired) {
		return ErrPassphraseRequired
	}
	if errors.Is(err, sshcore.ErrInvalidRequest) {
		return fmt.Errorf("%w: %v", ErrInvalidConfig, err)
	}
	if errors.Is(err, sshcore.ErrHostKeyChanged) {
		return fmt.Errorf("%w: %v", ErrHostKeyChanged, err)
	}
	if errors.Is(err, sshcore.ErrHostKeyUnknown) || errors.Is(err, sshcore.ErrHostTrustRejected) {
		return fmt.Errorf("%w: %v", ErrHostTrustFailed, err)
	}
	if errors.Is(err, sshcore.ErrAuthFailed) {
		return fmt.Errorf("%w: %v", ErrAuthFailed, err)
	}
	return err
}

// ConnectSSH establishes an authenticated SSH connection via Direct TCP, Jump Host, or Mesh SUBNET_TCP
// backed by the shared pure-Go sshcore engine.
func ConnectSSH(
	ctx context.Context,
	cfg SSHConnectConfig,
	trustStore *HostKeyTrustStore,
	prompt HostKeyPromptFunc,
	subnetDialer SubnetDialerFunc,
) (*SSHClientSession, error) {
	return ConnectSSHWithPool(ctx, nil, cfg, trustStore, prompt, nil, cfg.PromptSessionID, subnetDialer)
}

// ConnectSSHWithPool acquires a multiplexed SSH connection from pool (when non-nil) so iOS
// collector and terminal tabs share one transport and support 2FA keyboard-interactive prompts.
func ConnectSSHWithPool(
	ctx context.Context,
	pool *sshcore.Pool,
	cfg SSHConnectConfig,
	trustStore *HostKeyTrustStore,
	prompt HostKeyPromptFunc,
	broker *sshcore.PromptBroker,
	promptSessionID string,
	subnetDialer SubnetDialerFunc,
) (*SSHClientSession, error) {
	return ConnectSSHWithPoolDialers(ctx, pool, cfg, trustStore, prompt, broker, promptSessionID, subnetDialer, nil)
}

// ConnectSSHWithPoolDialers supports Direct TCP, Jump Host, Mesh SUBNET_TCP, and Mesh HOST_SSH.
func ConnectSSHWithPoolDialers(
	ctx context.Context,
	pool *sshcore.Pool,
	cfg SSHConnectConfig,
	trustStore *HostKeyTrustStore,
	prompt HostKeyPromptFunc,
	broker *sshcore.PromptBroker,
	promptSessionID string,
	subnetDialer SubnetDialerFunc,
	hostSSHDialer HostSSHDialerFunc,
) (*SSHClientSession, error) {
	req, transport, err := toSSHCoreRequest(cfg)
	if err != nil {
		return nil, err
	}
	if (transport == TransportMeshSubnet || (transport == TransportJump && strings.TrimSpace(req.PeerNodeID) != "")) && subnetDialer == nil && strings.TrimSpace(req.MeshControlSocket) == "" {
		return nil, errors.New("组网引擎未就绪，无法建立 SUBNET_TCP 隧道")
	}
	if transport == TransportMeshHostSSH && hostSSHDialer == nil && strings.TrimSpace(req.MeshControlSocket) == "" {
		return nil, errors.New("组网引擎未就绪，无法建立 HOST_SSH 隧道")
	}

	if trustStore == nil {
		trustStore, _ = NewHostKeyTrustStore("")
	}
	timeout := normalizeTimeout(cfg.TimeoutSeconds)

	var jumpViaID string
	if cfg.Jump != nil {
		jumpViaID = strings.TrimSpace(cfg.Jump.ID)
		if jumpViaID == "" {
			jumpViaID = net.JoinHostPort(strings.TrimSpace(cfg.Jump.Host), fmt.Sprintf("%d", normalizePort(cfg.Jump.Port)))
		}
	}

	opts := sshcore.DialOptions{
		DirectDial: func(dctx context.Context, addr string) (net.Conn, error) {
			return dialTCPForLane(dctx, addr, timeout, req.PoolLane)
		},
		CustomHostKeyCallback: func(_ context.Context, isJump bool, host string, port int, hostname string, remote net.Addr, key ssh.PublicKey, _ *sshcore.PromptBroker, _ string) error {
			targetAddr := net.JoinHostPort(strings.TrimSpace(host), fmt.Sprintf("%d", normalizePort(port)))
			var scopeKey string
			if isJump {
				scopeKey = MakeScopeKey(TransportDirect, "", host, port)
			} else {
				switch transport {
				case TransportJump:
					scopeKey = MakeScopeKey(TransportJump, jumpViaID, host, port)
				case TransportMeshSubnet:
					scopeKey = MakeScopeKey(TransportMeshSubnet, strings.TrimSpace(cfg.PeerNodeID), host, port)
				case TransportMeshHostSSH:
					scopeKey = MakeScopeKey(TransportMeshHostSSH, strings.TrimSpace(cfg.PeerNodeID), host, port)
					targetAddr = scopeKey
				default:
					scopeKey = MakeScopeKey(TransportDirect, "", host, port)
				}
			}
			cb := trustStore.Callback(scopeKey, targetAddr, isJump, prompt)
			return cb(hostname, remote, key)
		},
	}
	if subnetDialer != nil {
		opts.MeshSubnetDial = func(dctx context.Context, peerNodeID, targetAddr string) (net.Conn, error) {
			return subnetDialer(dctx, peerNodeID, targetAddr)
		}
	}
	if hostSSHDialer != nil {
		opts.MeshHostSSHDial = func(dctx context.Context, peerNodeID string) (net.Conn, error) {
			return hostSSHDialer(dctx, peerNodeID)
		}
	}
	if broker != nil && strings.TrimSpace(promptSessionID) != "" {
		opts.Broker = broker
		opts.PromptSessionID = strings.TrimSpace(promptSessionID)
	}

	var ownedPool *sshcore.Pool
	activePool := pool
	if activePool == nil {
		ownedPool = sshcore.NewPool()
		ownedPool.SetIdleTTL(0)
		activePool = ownedPool
	}

	pooled, err := activePool.Acquire(ctx, req, opts)
	if err != nil {
		if ownedPool != nil {
			ownedPool.Close()
		}
		return nil, mapSSHCoreError(err)
	}

	return &SSHClientSession{
		pooled:    pooled,
		ownedPool: ownedPool,
		client:    pooled.Client(),
		closedCh:  make(chan struct{}),
	}, nil
}

func (s *SSHClientSession) Client() *ssh.Client {
	if s == nil {
		return nil
	}
	return s.client
}

// MeshLinkType returns the exact underlying Mesh LinkType ("direct" or "relay") if this SSH
// session runs over a Mesh HOST_SSH or SUBNET_TCP stream, or "" for direct/jump TCP.
func (s *SSHClientSession) MeshLinkType() proto.LinkType {
	if s == nil || s.pooled == nil {
		return ""
	}
	return proto.LinkType(s.pooled.MeshLinkType())
}

func (s *SSHClientSession) Close() error {
	s.closeOnce.Do(func() {
		close(s.closedCh)
		if s.pooled != nil {
			s.pooled.Release()
		}
		if s.ownedPool != nil {
			s.ownedPool.Close()
		}
	})
	return nil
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

type boundedByteBuffer struct {
	mu  sync.Mutex
	max int
	buf bytes.Buffer
}

func newBoundedByteBuffer(maxBytes int) *boundedByteBuffer {
	return &boundedByteBuffer{max: maxBytes}
}

func (b *boundedByteBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	rem := b.max - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			_, _ = b.buf.Write(p[:rem])
		} else {
			_, _ = b.buf.Write(p)
		}
	}
	return len(p), nil
}

func (b *boundedByteBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return strings.TrimSpace(b.buf.String())
}

func startCollectorSession(client *ssh.Client, script string) (*ssh.Session, io.Reader, *boundedByteBuffer, error) {
	sess, err := client.NewSession()
	if err != nil {
		return nil, nil, nil, err
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		return nil, nil, nil, err
	}
	stderrPipe, err := sess.StderrPipe()
	if err != nil {
		_ = sess.Close()
		return nil, nil, nil, err
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		return nil, nil, nil, err
	}
	if err := sess.Start("LC_ALL=C sh -s"); err != nil {
		_ = sess.Close()
		return nil, nil, nil, err
	}

	errBuf := newBoundedByteBuffer(8 * 1024)
	go func() {
		_, _ = io.Copy(errBuf, stderrPipe)
	}()
	go func() {
		_, _ = io.WriteString(stdin, script)
		if !strings.HasSuffix(script, "\n") {
			_, _ = io.WriteString(stdin, "\n")
		}
		_ = stdin.Close()
	}()
	return sess, stdout, errBuf, nil
}

// StreamCollector runs basicScript (and optional slowScript on a second multiplexed SSH channel)
// and emits every SM2 line via onLine until ctx is cancelled or the primary stream ends.
func (s *SSHClientSession) StreamCollector(ctx context.Context, basicScript, slowScript string, onLine func(line string)) error {
	return s.StreamCollectorWithDetail(ctx, basicScript, slowScript, strings.TrimSpace(slowScript) != "", nil, onLine)
}

// StreamCollectorWithDetail runs basicScript continuously and dynamically starts or hibernates
// slowScript on a second multiplexed SSH session on the same pooled *ssh.Client whenever detailCh toggles.
func (s *SSHClientSession) StreamCollectorWithDetail(
	ctx context.Context,
	basicScript, slowScript string,
	detailInitiallyActive bool,
	detailCh <-chan bool,
	onLine func(line string),
) error {
	basicScript = strings.TrimSpace(basicScript)
	if basicScript == "" {
		return errors.New("basic collector script is empty")
	}
	slowScript = strings.TrimSpace(slowScript)

	var emitMu sync.Mutex
	emit := func(line string) {
		if onLine == nil {
			return
		}
		emitMu.Lock()
		onLine(line)
		emitMu.Unlock()
	}

	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()

	basicSess, basicOut, basicErrBuf, err := startCollectorSession(s.client, basicScript)
	if err != nil {
		return err
	}
	defer basicSess.Close()

	var (
		slowMu   sync.Mutex
		slowSess *ssh.Session
		slowGen  uint64
		stopped  bool
	)

	stopSlow := func() {
		slowMu.Lock()
		sess := slowSess
		slowSess = nil
		slowGen++
		slowMu.Unlock()
		if sess != nil {
			_ = sess.Close()
		}
	}

	startSlow := func() {
		if slowScript == "" {
			return
		}
		slowMu.Lock()
		if stopped || slowSess != nil {
			slowMu.Unlock()
			return
		}
		slowGen++
		gen := slowGen
		slowMu.Unlock()

		sess, slowOut, _, serr := startCollectorSession(s.client, slowScript)
		if serr != nil {
			return
		}
		slowMu.Lock()
		if stopped || slowGen != gen {
			slowMu.Unlock()
			_ = sess.Close()
			return
		}
		slowSess = sess
		slowMu.Unlock()

		go func() {
			defer func() {
				_ = sess.Close()
				slowMu.Lock()
				if slowSess == sess {
					slowSess = nil
				}
				slowMu.Unlock()
			}()
			_ = readBoundedLines(slowOut, 2*1024*1024, func(line string) {
				if strings.HasPrefix(line, "SM2\t") {
					emit(line)
				}
			})
			_ = sess.Wait()
		}()
	}

	defer func() {
		slowMu.Lock()
		stopped = true
		slowMu.Unlock()
		stopSlow()
	}()

	watchDone := make(chan struct{})
	defer close(watchDone)
	go func() {
		select {
		case <-runCtx.Done():
			_ = basicSess.Close()
			stopSlow()
		case <-s.closedCh:
			_ = basicSess.Close()
			stopSlow()
		case <-watchDone:
		}
	}()

	if detailInitiallyActive && slowScript != "" {
		startSlow()
	}

	if detailCh != nil {
		go func() {
			for {
				select {
				case active, ok := <-detailCh:
					if !ok {
						return
					}
					if active {
						go startSlow()
					} else {
						stopSlow()
					}
				case <-runCtx.Done():
					return
				case <-s.closedCh:
					return
				case <-watchDone:
					return
				}
			}
		}()
	}

	readErr := readBoundedLines(basicOut, 2*1024*1024, func(line string) {
		if strings.HasPrefix(line, "SM2\t") {
			emit(line)
		}
	})
	if readErr != nil && !errors.Is(readErr, io.EOF) {
		return readErr
	}
	waitErr := basicSess.Wait()
	if waitErr != nil && runCtx.Err() == nil {
		if errText := basicErrBuf.String(); errText != "" {
			return fmt.Errorf("%v: %s", waitErr, errText)
		}
	}
	return waitErr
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

	var reqMeta sshcore.ConnectionRequest
	if s.pooled != nil {
		reqMeta = s.pooled.LastRequest()
	}
	if err := sshcore.StartInteractiveSession(ctx, s.pooled, sess, reqMeta); err != nil {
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
	ts.SetLinkType(s.MeshLinkType())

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
		case <-s.closedCh:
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

// ProbeServerCWD performs an out-of-band working directory probe on an active pooled SSH connection.
func ProbeServerCWD(ctx context.Context, pool *sshcore.Pool, serverID string) (string, error) {
	return sshcore.ProbeInteractiveCWD(ctx, pool, serverID)
}

// ProbeSSHCWD probes the active interactive working directory for serverID on BridgeManager's SSH pool.
func (m *BridgeManager) ProbeSSHCWD(ctx context.Context, serverID string) (string, error) {
	return sshcore.ProbeInteractiveCWD(ctx, m.sshPool(), serverID)
}
