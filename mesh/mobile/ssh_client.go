package mobile

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"runtime"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

var (
	ErrInvalidConfig      = errors.New("SSH 连接参数无效")
	ErrAuthFailed         = errors.New("SSH 认证失败，请检查用户名、密码或私钥")
	ErrPassphraseRequired = errors.New("SSH 私钥受口令保护，请输入私钥口令")
	ErrHostTrustFailed    = sshcore.ErrHostTrustRejected
	ErrHostKeyChanged     = sshcore.ErrHostKeyChanged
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
	Transport             string            `json:"transport,omitempty"`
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

// mobileNetDialer builds the shared connection dialer for the in-process
// (iOS / MAS) core. tcpDialHook lets unit tests route TCP over net.Pipe.
func mobileNetDialer(cfg conn.NetDialerConfig) *conn.NetDialer {
	if hook := tcpDialHook; hook != nil {
		cfg.TCP = func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := hook(ctx, addr, 0)
			return c, bypass.Bound{}, err
		}
	}
	return conn.NewNetDialer(cfg)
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

// normalizeJumpChain promotes legacy single-hop Jump into JumpChain and clears Jump (P1-00 §7 #3).
func normalizeJumpChain(req sshcore.ConnectionRequest) sshcore.ConnectionRequest {
	if len(req.JumpChain) == 0 && req.Jump != nil {
		req.JumpChain = []sshcore.JumpConfig{*req.Jump}
	} else if len(req.JumpChain) > 0 {
		req.JumpChain = append([]sshcore.JumpConfig(nil), req.JumpChain...)
	}
	req.Jump = nil
	return req
}

func normalizeSSHConnectConfig(cfg SSHConnectConfig) SSHConnectConfig {
	if len(cfg.JumpChain) == 0 && cfg.Jump != nil {
		cfg.JumpChain = []SSHJumpEndpoint{*cfg.Jump}
	} else if len(cfg.JumpChain) > 0 {
		cfg.JumpChain = append([]SSHJumpEndpoint(nil), cfg.JumpChain...)
	}
	cfg.Jump = nil
	return cfg
}

func mobilePlanner(eng *MeshMobileEngine) *conn.RoutePlanner {
	cfg := conn.PlannerConfig{
		Caps: conn.PlatformCaps{
			OpenSSH:   false,
			BypassTUN: runtime.GOOS != "ios",
		},
		SSHConfig: nil, // iOS / MAS never invoke `ssh -G`
	}
	if eng != nil {
		cfg.SelfNodeID = eng.selfNodeID
		if eng.hasDaemon() {
			cfg.PeerLookup = eng.lookupPeerRouteState
		}
		cfg.Preferences = eng.connPreferences
	}
	return conn.NewPlanner(cfg)
}

func parseTransportIntent(rawTransport, peerID, existingPeerRoute string) (svc proto.PeerService, requireJump bool, err error) {
	t := strings.ToLower(strings.TrimSpace(rawTransport))
	peerID = strings.TrimSpace(peerID)
	switch t {
	case "", "direct":
		if peerID != "" {
			if sshcore.IsHostSSHRoute(existingPeerRoute) {
				return proto.PeerServiceHostSSH, false, nil
			}
			return proto.PeerServiceSubnet, false, nil
		}
		return "", false, nil
	case "jump":
		if peerID != "" {
			if sshcore.IsHostSSHRoute(existingPeerRoute) {
				return proto.PeerServiceHostSSH, true, nil
			}
			return proto.PeerServiceSubnet, true, nil
		}
		return "", true, nil
	case "mesh_subnet":
		if peerID == "" {
			return "", false, fmt.Errorf("%w: 缺少组网出口节点 ID", ErrInvalidConfig)
		}
		return proto.PeerServiceSubnet, false, nil
	case "mesh_host_ssh":
		if peerID == "" {
			return "", false, fmt.Errorf("%w: 缺少目标组网节点 ID", ErrInvalidConfig)
		}
		return proto.PeerServiceHostSSH, false, nil
	case "mesh_peer":
		if peerID == "" {
			return "", false, fmt.Errorf("%w: 缺少目标组网节点 ID", ErrInvalidConfig)
		}
		return proto.PeerServicePeer, false, nil
	default:
		return "", false, fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, rawTransport)
	}
}

func convertJumpEndpoint(ep SSHJumpEndpoint, allowEmptyHost bool) (sshcore.JumpConfig, error) {
	jHost := strings.TrimSpace(ep.Host)
	jUser := strings.TrimSpace(ep.Auth.Username)
	if (!allowEmptyHost && jHost == "") || strings.HasPrefix(jHost, "-") || jUser == "" || strings.HasPrefix(jUser, "-") {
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

func sshConnectConfigToTarget(cfg SSHConnectConfig) (conn.Target, error) {
	cfg = normalizeSSHConnectConfig(cfg)
	peerID := strings.TrimSpace(cfg.PeerNodeID)
	svc, requireJump, err := parseTransportIntent(cfg.Transport, peerID, "")
	if err != nil {
		return conn.Target{}, err
	}
	if requireJump && len(cfg.JumpChain) == 0 {
		return conn.Target{}, fmt.Errorf("%w: 未提供跳板机配置", ErrInvalidConfig)
	}
	var chain []sshcore.JumpConfig
	if len(cfg.JumpChain) > 0 {
		chain = make([]sshcore.JumpConfig, 0, len(cfg.JumpChain))
		for i, ep := range cfg.JumpChain {
			allowEmptyHost := i == 0 && peerID != "" && svc == proto.PeerServiceHostSSH
			converted, cerr := convertJumpEndpoint(ep, allowEmptyHost)
			if cerr != nil {
				return conn.Target{}, cerr
			}
			chain = append(chain, converted)
		}
	}
	return conn.Target{
		ServerID:              strings.TrimSpace(cfg.Identifier),
		Host:                  strings.TrimSpace(cfg.Host),
		Port:                  normalizePort(cfg.Port),
		Username:              strings.TrimSpace(cfg.Auth.Username),
		AuthMethod:            strings.TrimSpace(cfg.Auth.Method),
		Password:              cfg.Auth.Password,
		PrivateKeyPEM:         cfg.Auth.PrivateKeyPEM,
		Passphrase:            cfg.Auth.Passphrase,
		CertificatePEM:        cfg.Auth.CertificatePEM,
		IdentityAgent:         cfg.Auth.IdentityAgent,
		ExternalKeys:          cfg.Auth.ExternalKeys,
		TimeoutSeconds:        cfg.TimeoutSeconds,
		BypassOverride:        proto.BypassInherit,
		PeerNodeID:            peerID,
		PeerService:           svc,
		JumpChain:             chain,
		PreferredLocale:       strings.TrimSpace(cfg.PreferredLocale),
		PersistentSessionMode: strings.TrimSpace(cfg.PersistentSessionMode),
		PersistentSessionName: strings.TrimSpace(cfg.PersistentSessionName),
	}, nil
}

func targetFromConnectionRequest(req sshcore.ConnectionRequest, rawTransport string) (conn.Target, error) {
	req = normalizeJumpChain(req)
	peerID := strings.TrimSpace(req.PeerNodeID)
	svc, requireJump, err := parseTransportIntent(rawTransport, peerID, req.PeerRoute)
	if err != nil {
		return conn.Target{}, err
	}
	if requireJump && len(req.JumpChain) == 0 {
		return conn.Target{}, fmt.Errorf("%w: 未提供跳板机配置", ErrInvalidConfig)
	}
	return conn.Target{
		ServerID:              strings.TrimSpace(req.ServerID),
		Host:                  strings.TrimSpace(req.Host),
		Port:                  normalizePort(req.Port),
		Username:              strings.TrimSpace(req.Username),
		AuthMethod:            strings.TrimSpace(req.AuthMethod),
		Password:              req.Password,
		PrivateKeyPath:        req.PrivateKeyPath,
		IdentityFiles:         req.IdentityFiles,
		PrivateKeyPEM:         req.PrivateKeyPEM,
		Passphrase:            req.Passphrase,
		CertificatePath:       req.CertificatePath,
		CertificatePEM:        req.CertificatePEM,
		IdentityAgent:         req.IdentityAgent,
		ExternalKeys:          req.ExternalKeys,
		TimeoutSeconds:        req.TimeoutSeconds,
		BypassOverride:        proto.BypassInherit,
		PeerNodeID:            peerID,
		PeerService:           svc,
		JumpChain:             req.JumpChain,
		PreferredLocale:       strings.TrimSpace(req.PreferredLocale),
		PersistentSessionMode: strings.TrimSpace(req.PersistentSessionMode),
		PersistentSessionName: strings.TrimSpace(req.PersistentSessionName),
	}, nil
}

func planToConnectionRequest(plan conn.RoutePlan, poolLane, knownHostsPath string) (sshcore.ConnectionRequest, error) {
	if len(plan.Candidates) == 0 {
		return sshcore.ConnectionRequest{}, fmt.Errorf("%w: route plan has no candidates", conn.ErrRouteUnavailable)
	}
	req := normalizeJumpChain(plan.Target.ToConnectionRequest(plan.Candidates[0]))
	req.PoolLane = strings.TrimSpace(poolLane)
	req.KnownHostsPath = strings.TrimSpace(knownHostsPath)
	return req, nil
}

func planSSHConnectConfig(
	ctx context.Context,
	planner *conn.RoutePlanner,
	cfg SSHConnectConfig,
	kind conn.StreamKind,
) (conn.RoutePlan, sshcore.ConnectionRequest, error) {
	if planner == nil {
		return conn.RoutePlan{}, sshcore.ConnectionRequest{}, fmt.Errorf("%w: route planner is required", ErrInvalidConfig)
	}
	target, err := sshConnectConfigToTarget(cfg)
	if err != nil {
		return conn.RoutePlan{}, sshcore.ConnectionRequest{}, err
	}
	plan, err := planner.PlanFor(ctx, target, kind)
	if err != nil {
		return plan, sshcore.ConnectionRequest{}, mapSSHCoreError(err)
	}
	if len(plan.Candidates) == 0 {
		return plan, sshcore.ConnectionRequest{}, fmt.Errorf("%w: route plan has no candidates", conn.ErrRouteUnavailable)
	}
	step := plan.Candidates[0]
	if step.Kind == proto.RouteLocal || step.Engine == proto.EngineNetd {
		return plan, normalizeJumpChain(plan.Target.ToConnectionRequest(step)), nil
	}
	req, err := planToConnectionRequest(plan, cfg.PoolLane, "")
	if err != nil {
		return plan, sshcore.ConnectionRequest{}, err
	}
	if _, err := sshcore.EffectiveJumpChain(req); err != nil {
		return plan, sshcore.ConnectionRequest{}, mapSSHCoreError(err)
	}
	return plan, req, nil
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
	if errors.Is(err, sshcore.ErrInvalidRequest) || errors.Is(err, conn.ErrInvalidTarget) {
		return fmt.Errorf("%w: %w", ErrInvalidConfig, err)
	}
	if errors.Is(err, sshcore.ErrHostKeyUnknown) {
		return fmt.Errorf("%w: %w", ErrHostTrustFailed, err)
	}
	if errors.Is(err, sshcore.ErrAuthFailed) {
		return fmt.Errorf("%w: %w", ErrAuthFailed, err)
	}
	return err
}

// ConnectSSH establishes an authenticated SSH connection via Direct TCP, Jump Host, or Mesh SUBNET_TCP
// backed by mesh/conn (Planner, NetDialer, FileTrustStore, Broker) and sshcore.
func ConnectSSH(
	ctx context.Context,
	cfg SSHConnectConfig,
	trustStore *conn.FileTrustStore,
	broker *conn.Broker,
	subnetDialer SubnetDialerFunc,
) (*SSHClientSession, error) {
	return ConnectSSHWithPool(ctx, nil, cfg, trustStore, broker, cfg.PromptSessionID, subnetDialer)
}

// ConnectSSHWithPool acquires a multiplexed SSH connection from pool (when non-nil) so iOS
// collector and terminal tabs share one transport and support interactive prompts via conn.Broker.
func ConnectSSHWithPool(
	ctx context.Context,
	pool *sshcore.Pool,
	cfg SSHConnectConfig,
	trustStore *conn.FileTrustStore,
	broker *conn.Broker,
	promptSessionID string,
	subnetDialer SubnetDialerFunc,
) (*SSHClientSession, error) {
	return ConnectSSHWithPoolDialers(ctx, pool, cfg, trustStore, broker, promptSessionID, subnetDialer, nil)
}

// ConnectSSHWithPoolDialers supports Direct TCP, Jump Host, Mesh SUBNET_TCP, and Mesh HOST_SSH.
func ConnectSSHWithPoolDialers(
	ctx context.Context,
	pool *sshcore.Pool,
	cfg SSHConnectConfig,
	trustStore *conn.FileTrustStore,
	broker *conn.Broker,
	promptSessionID string,
	subnetDialer SubnetDialerFunc,
	hostSSHDialer HostSSHDialerFunc,
) (*SSHClientSession, error) {
	planner := GlobalBridge.planner(GlobalBridge.getEngineOrNil())
	plan, req, err := planSSHConnectConfig(ctx, planner, cfg, conn.StreamKindPTY)
	if err != nil {
		return nil, err
	}
	if len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineSSHCore {
		return nil, fmt.Errorf("%w: 不支持的传输模式 %q", ErrInvalidConfig, cfg.Transport)
	}
	sid := strings.TrimSpace(promptSessionID)
	return connectSSHWithPlan(ctx, pool, cfg, plan, req, trustStore, broker, sid, sid != "", subnetDialer, hostSSHDialer)
}

func connectSSHWithPlan(
	ctx context.Context,
	pool *sshcore.Pool,
	cfg SSHConnectConfig,
	plan conn.RoutePlan,
	req sshcore.ConnectionRequest,
	trustStore *conn.FileTrustStore,
	broker *conn.Broker,
	promptSessionID string,
	allowAuthPrompts bool,
	subnetDialer SubnetDialerFunc,
	hostSSHDialer HostSSHDialerFunc,
) (*SSHClientSession, error) {
	req = normalizeJumpChain(req)
	if strings.TrimSpace(req.PeerNodeID) != "" && strings.TrimSpace(cfg.MeshControlSocket) == "" {
		if sshcore.IsHostSSHRoute(req.PeerRoute) {
			if hostSSHDialer == nil {
				return nil, errors.New("组网引擎未就绪，无法建立 HOST_SSH 隧道")
			}
		} else if subnetDialer == nil {
			return nil, errors.New("组网引擎未就绪，无法建立 SUBNET_TCP 隧道")
		}
	}

	if trustStore == nil {
		var terr error
		trustStore, terr = conn.NewFileTrustStore("", conn.WithUserKnownHostsPath(""))
		if terr != nil {
			return nil, terr
		}
	}
	timeout := normalizeTimeout(cfg.TimeoutSeconds)

	dialCfg := conn.NetDialerConfig{ControlSocket: strings.TrimSpace(cfg.MeshControlSocket), Timeout: timeout}
	if subnetDialer != nil {
		dialCfg.MeshSubnet = func(dctx context.Context, peerNodeID, targetAddr string) (net.Conn, error) {
			return subnetDialer(dctx, peerNodeID, targetAddr)
		}
	}
	if hostSSHDialer != nil {
		dialCfg.MeshHostSSH = func(dctx context.Context, peerNodeID string) (net.Conn, error) {
			return hostSSHDialer(dctx, peerNodeID)
		}
	}

	sid := strings.TrimSpace(promptSessionID)
	var (
		promptBroker conn.PromptBroker
		promptAsker  sshcore.PromptAsker
		interactive  bool
	)
	if broker != nil {
		promptBroker = broker
		interactive = true
		if allowAuthPrompts && sid != "" {
			promptAsker = broker
		}
	}
	opts := sshcore.DialOptions{
		Transport:       mobileNetDialer(dialCfg).Transport(),
		HostKeyCallback: trustStore.HostKeyCallback(plan.Target, promptBroker, sid, interactive),
		Broker:          promptAsker,
		PromptSessionID: sid,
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
